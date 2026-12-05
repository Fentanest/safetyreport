import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqflite/sqflite.dart';

import '../auth/fence_facts.dart';
import '../capture/canonical_json.dart';
import '../ownership/admission.dart'
    show ownershipUploadKey, AccountUploadControl;
import '../ownership/common_status.dart' show OwnershipSnapshot;
import '../upload/share_upload_service.dart';
import '../upload/upload_policy.dart' show isReceiptUuid;
import 'canonical.dart';
import 'metadata.dart';
import 'ownership_pending.dart';
import 'persistence.dart';
import 'source_queue.dart' show v3NormalQueueScope, v3SourceIdentity;
import 'wire.dart';
import 'report_state.dart';
import 'normal_personal_commit.dart';
import '../../services/local_db_service.dart';

String normalObligationScope(ShareUploadScope scope) => v3Hash({
  'namespace': scope.projectNamespace,
  'owner': scope.ownerId,
  'dataset': scope.datasetKey,
  'local': scope.localDatasetId,
  'grant': scope.consentGrantId,
});
String normalContributor(String owner) => sha256
    .convert(utf8.encode('sr-community-account|v1|$owner'))
    .toString()
    .substring(0, 32);

const normalJournalScope = '''j.project_namespace=? AND j.local_dataset_id=?
  AND j.dataset_key=? AND j.contributor_fingerprint=? AND j.consent_grant_id=?''';
List<Object?> normalJournalArgs(ShareUploadScope scope) => [
  scope.projectNamespace,
  scope.localDatasetId,
  scope.datasetKey,
  normalContributor(scope.ownerId),
  scope.consentGrantId,
];

const _bindingKeys = ['connection_id', 'consent_grant_id', 'writer_epoch'];

bool sameNormalBinding(Map evidence, Map current) => _bindingKeys.every(
  (key) => current[key] != null && evidence[key] == current[key],
);

String? unlinkedNormalQueueScope(
  ShareUploadScope scope,
  NormalObservation observation,
) {
  if (observation.alternateWireSupplementSha == null) return null;
  try {
    return v3NormalQueueScope(
      namespace: scope.projectNamespace,
      owner: scope.ownerId,
      local: scope.localDatasetId,
      context: {...observation.binding, 'dataset_key': scope.datasetKey},
    );
  } on ArgumentError {
    return null;
  }
}

String normalCaptureLinkKey(String queueScope, String journalId) =>
    'capture_link:$queueScope:$journalId';

class UnlinkedNormalKeys {
  UnlinkedNormalKeys(String queueScope, String itemId, String eventId)
    : intent = 'intent_item:${v3Hash(queueScope)}:$itemId',
      settlement = 'settlement:${v3Hash(queueScope)}:$itemId',
      handoff = 'handoff:$eventId:${v3Hash(queueScope)}:$itemId';

  final String intent, settlement, handoff;
  Iterable<String> get all => [intent, settlement, handoff];
}

/// The closed queue item already links the saved journal observation to the
/// original V3 event. Do not edit its frozen tracking, witness or receipt.
Future<bool> _matchesUnlinkedSettlement(
  V3State state,
  ShareUploadScope scope,
  NormalObservation observation,
  Map witness,
  String id,
  String kind, {
  required Map trackingBinding,
  required Object? revision,
}) async {
  final queueScope = unlinkedNormalQueueScope(scope, observation);
  if (queueScope == null ||
      witness['journal_event_id'] != null ||
      witness['journal_revision'] != null ||
      witness['source_report_id'] != observation.sourceId ||
      witness['source_revision'] != revision ||
      witness['raw_sha256'] != observation.rawSha ||
      witness['supplement_sha256'] != observation.wireSupplementSha ||
      !sameNormalBinding(trackingBinding, observation.binding)) {
    return false;
  }
  final binding = witness['binding'];
  if (binding is! Map ||
      !sameNormalBinding(binding, observation.binding) ||
      witness['created_at_ms'] is! int) {
    return false;
  }
  final capture = await state.read(
    normalCaptureLinkKey(queueScope, observation.eventId),
  );
  final item = capture?['queue_item_id'];
  if (item is! String ||
      capture?['scope'] != normalObligationScope(scope) ||
      capture?['client_observation_sha256'] !=
          observation.clientObservationSha ||
      normalCaptureLinkObservationFields(observation).entries.any(
        (field) => v3Hash(capture?[field.key]) != v3Hash(field.value),
      )) {
    return false;
  }
  final identity = v3SourceIdentity(
    sourceId: observation.sourceId,
    state: 'ready',
    rawSha256: observation.rawSha,
    supplementSha256: observation.wireSupplementSha,
  );
  final keys = UnlinkedNormalKeys(queueScope, item, id);
  final intent = await state.read(keys.intent);
  final settled = await state.read(keys.settlement);
  bool matches(Map? row) =>
      row?['scope'] == queueScope &&
      row?['item_id'] == item &&
      row?['event_id'] == id &&
      row?['source_id'] == observation.sourceId &&
      row?['state'] == 'ready' &&
      row?['identity'] == identity;
  return matches(intent) &&
      intent?['source_revision'] == revision &&
      matches(settled) &&
      settled?['kind'] == kind &&
      settled?['reference'] == 'tracking:$id' &&
      v3Hash(await state.read(keys.handoff)) == v3Hash(settled);
}

const fineEstimateResendTrigger = 'fine_estimate_resend';

/// Hashes and original observation facts only; raw JSON remains in personal DB.
class NormalObservation {
  const NormalObservation._({
    required this.sourceId,
    required this.eventId,
    required this.revision,
    required this.rawSha,
    required this.supplementSha,
    required this.alternateWireSupplementSha,
    required this.capturedAt,
    required this.trigger,
    required this.binding,
    required this.rawMetadata,
    required this.clientObservationSha,
  });
  final String sourceId, eventId, rawSha, supplementSha, capturedAt, trigger;

  /// Journal lineage uses [supplementSha]. V3 sends the same object with the
  /// wire codec's control character escapes.
  final String? alternateWireSupplementSha;
  String get wireSupplementSha => alternateWireSupplementSha ?? supplementSha;
  final int revision;
  // The normal wire omits the comparison observation except on explicit
  // estimate resends, where it is part of what must actually be stored.
  final String? clientObservationSha;
  final Map<String, Object?> binding;

  // The legacy ACK projection contains hashes only. Full observations retain
  // their own fetch time and source for exact personal-save recovery.
  final ({String fetchedAt, String source})? rawMetadata;
  bool get isCompact => rawMetadata == null;

  static final _sha256 = RegExp(r'^[0-9a-f]{64}$');

  @visibleForTesting
  static void Function()? debugOnAlternateWireHash;

  /// Memoizes [_computeAlternateWireHash] for one process. The key is the
  /// digest of the exact supplement text plus the row's stored supplement
  /// digest, so any byte or digest change recomputes. This is a pure function
  /// cache, not stored evidence: a hit is the same calculation for the same
  /// input, never permission to skip the comparison with the server.
  static final _wireHashCache = <(String, String), String?>{};
  static const _wireHashCacheLimit = 16384;

  @visibleForTesting
  static int? debugWireHashCacheLimitOverride;

  @visibleForTesting
  static bool debugDisableWireHashCache = false;

  @visibleForTesting
  static int debugWireHashCacheHits = 0, debugWireHashCacheMisses = 0;

  @visibleForTesting
  static int get debugWireHashCacheSize => _wireHashCache.length;

  @visibleForTesting
  static void debugResetAlternateWireHashCache() {
    _wireHashCache.clear();
    debugWireHashCacheLimitOverride = null;
    debugDisableWireHashCache = false;
    debugWireHashCacheHits = 0;
    debugWireHashCacheMisses = 0;
  }

  static NormalObservation? tryRead(Map<String, Object?> row) =>
      _tryRead(row, _alternateWireHash);

  /// A status page can share a hash only for exactly the same stored bytes
  /// and journal digest. Discard the lookup with the page.
  static List<NormalObservation?> readStatusPage(
    List<Map<String, Object?>> rows,
  ) {
    final hashes = <(String, String), String?>{};
    String? alternateHash(String encoded, String journalSha) =>
        hashes.putIfAbsent(
          (encoded, journalSha),
          () => _alternateWireHash(encoded, journalSha),
        );
    return [
      for (final row in rows) _tryRead(row, alternateHash),
    ];
  }

  static NormalObservation? _tryRead(
    Map<String, Object?> row,
    String? Function(String, String) alternateHash,
  ) {
    final sourceId = row['source_report_id'], eventId = row['event_id'];
    final revision = row['source_revision'], trigger = row['capture_trigger'];
    final capturedAt = row['captured_at'];
    final rawSha = row['raw_sha256'], supplementSha = row['supplement_sha256'];
    if (sourceId is! String ||
        eventId is! String ||
        revision is! int ||
        capturedAt is! String ||
        trigger is! String ||
        rawSha is! String ||
        supplementSha is! String) {
      return null;
    }
    final binding = {for (final key in _bindingKeys) key: row[key]};
    final marker = row['raw_compact_type'];
    final fetchedAt = row['raw_fetched_at'], rawSource = row['raw_source'];
    final ({String fetchedAt, String source})? rawMetadata;
    if (marker == 'true') {
      if (fetchedAt != null ||
          rawSource != null ||
          !_sha256.hasMatch(rawSha) ||
          !_sha256.hasMatch(supplementSha) ||
          binding['connection_id'] is! String ||
          binding['consent_grant_id'] is! String ||
          binding['writer_epoch'] is! int ||
          (binding['writer_epoch'] as int) < 1) {
        return null;
      }
      rawMetadata = null;
    } else if ((marker == null || marker == 'false') &&
        fetchedAt is String &&
        rawSource is String &&
        DateTime.tryParse(capturedAt) != null) {
      rawMetadata = (fetchedAt: fetchedAt, source: rawSource);
    } else {
      return null;
    }
    final supplement = row['supplement_json'];
    return NormalObservation._(
      sourceId: sourceId,
      eventId: eventId,
      revision: revision,
      rawSha: rawSha,
      supplementSha: supplementSha,
      alternateWireSupplementSha: supplement is String
          ? alternateHash(supplement, supplementSha)
          : null,
      capturedAt: capturedAt,
      trigger: trigger,
      binding: binding,
      rawMetadata: rawMetadata,
      clientObservationSha: trigger == fineEstimateResendTrigger
          ? row['payload_sha256'] as String?
          : null,
    );
  }

  static final _wireControls = RegExp(r'[\x00-\x1f]');
  // The reference codec still validates any possible UTF-16 surrogate or
  // integer near its 53-bit limit. Digits in strings may also match.
  static final _needsWireValidation = RegExp(
    r'\\u[dD][89a-fA-F]|[\uD800-\uDFFF]|[0-9]{16}',
  );

  static String? _alternateWireHash(String encoded, String journalSha) {
    if (debugDisableWireHashCache) {
      debugWireHashCacheMisses++;
      debugOnAlternateWireHash?.call();
      return _computeAlternateWireHash(encoded, journalSha);
    }
    final key = (sha256.convert(utf8.encode(encoded)).toString(), journalSha);
    if (_wireHashCache.containsKey(key)) {
      debugWireHashCacheHits++;
      final value = _wireHashCache.remove(key);
      _wireHashCache[key] = value;
      return value;
    }
    debugWireHashCacheMisses++;
    debugOnAlternateWireHash?.call();
    final value = _computeAlternateWireHash(encoded, journalSha);
    _wireHashCache[key] = value;
    final limit = debugWireHashCacheLimitOverride ?? _wireHashCacheLimit;
    while (_wireHashCache.length > limit) {
      _wireHashCache.remove(_wireHashCache.keys.first);
    }
    return value;
  }

  static String? _computeAlternateWireHash(String encoded, String journalSha) {
    try {
      final supplement = jsonDecode(encoded);
      if (supplement is! Map<String, dynamic>) return null;
      final capture = canonicalJson(supplement);
      if (sha256.convert(utf8.encode(capture)).toString() != journalSha ||
          capture.contains('\x00')) {
        return null;
      }
      // For the checked capture subset, key order and quoting already match
      // V3. Only literal control characters in the capture form need escaping.
      final wire = _needsWireValidation.hasMatch(encoded)
          ? canonicalV3(supplement)
          : capture.replaceAllMapped(
              _wireControls,
              (match) => switch (match[0]!.codeUnitAt(0)) {
                8 => r'\b',
                9 => r'\t',
                10 => r'\n',
                12 => r'\f',
                13 => r'\r',
                final code => '\\u${code.toRadixString(16).padLeft(4, '0')}',
              },
            );
      final wireSha = sha256.convert(utf8.encode(wire)).toString();
      return wireSha == journalSha ? null : wireSha;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }
}

/// Original immutable observation fields written by the normal capture link.
/// Shared with readonly history inspection; this contains no send permission.
Map<String, Object?> normalCaptureLinkObservationFields(
  NormalObservation observation,
) => {
  'journal_event_id': observation.eventId,
  'journal_revision': observation.revision,
  'source_id': observation.sourceId,
  'raw_sha256': observation.rawSha,
  'supplement_sha256': observation.supplementSha,
  'original_binding': observation.binding,
  'captured_at': observation.capturedAt,
  'capture_trigger': observation.trigger,
};

// JSON projections are scalars. A malformed payload can be held without
// failing the query for every other observation in the page.
const _journalRaw =
    "(CASE WHEN json_valid(j.raw_event_json) THEN j.raw_event_json END)";
const _journalRawSha = "json_extract($_journalRaw,'\$.raw.sha256')";
const _journalSupplementSha = "json_extract($_journalRaw,'\$.supplement_sha256')";
const _journalSupplement = "json_extract($_journalRaw,'\$.supplement')";
// A JSON-encoded supplement only needs transcoding if it contains an escaped
// control character. False positives (a literal backslash) keep their digest.
const normalJournalMayNeedWireHash =
    "($_journalSupplement GLOB '*'||char(92)||'[btnfru]*')";
const normalJournalContainsControls =
    '''CASE WHEN $normalJournalMayNeedWireHash THEN EXISTS(
      SELECT 1 FROM json_tree($_journalSupplement)
      WHERE type='text' AND atom GLOB '*['||char(1)||'-'||char(31)||']*'
    ) ELSE 0 END''';

Future<String?> normalOwnershipHoldForObservation(
  V3State state,
  ShareUploadScope scope,
  NormalObservation observation,
) async {
  final head = await state.read('head:${observation.sourceId}');
  final event = head?['event'];
  final id = event is Map ? event['event_id'] : null;
  if (event is! Map ||
      id is! String ||
      !_matchesClientObservation(observation, event)) {
    return null;
  }
  final marker = await state.read('$v3OwnershipUnconfirmed$id');
  if (marker?['account_id'] != scope.ownerId ||
      marker?['dataset_key'] != scope.datasetKey ||
      marker?['consent_grant_id'] != scope.consentGrantId ||
      marker?['source_id'] != observation.sourceId ||
      marker?['journal_event_id'] != observation.eventId ||
      marker?['journal_revision'] != observation.revision ||
      marker?['raw_sha256'] != observation.rawSha ||
      marker?['supplement_sha256'] != observation.wireSupplementSha) {
    return null;
  }
  return await v3HeldOriginal(state, id, includeAwaiting: true) == null
      ? null
      : id;
}

/// Correlate an exact observation with its original receipt-less result.
/// The current head is only an index. Callers changing a queue or capture
/// link still need validatedV3ServerSuperseded and the original full ACK.
Future<String?> normalSupersededEventForObservation(
  V3State state,
  ShareUploadScope scope,
  NormalObservation observation, {
  String? originalEventId,
}) async {
  final head = originalEventId == null
      ? await state.read('head:${observation.sourceId}')
      : null;
  final headEvent = head?['event'];
  final id =
      originalEventId ?? (headEvent is Map ? headEvent['event_id'] : null);
  if (id is! String) return null;
  if (originalEventId == null &&
      (headEvent is! Map ||
          headEvent['source_report_id'] != observation.sourceId ||
          (headEvent['raw'] as Map?)?['sha256'] != observation.rawSha ||
          headEvent['supplement_sha256'] != observation.wireSupplementSha ||
          headEvent['source_revision'] != head?['revision'] ||
          (await state.read('rev:${observation.sourceId}'))?['max'] !=
              head?['revision'])) {
    return null;
  }
  final tracking = await state.read('tracking:$id');
  final binding = tracking?['binding'];
  if (!v3ServerSupersededTrackingCandidate(tracking) ||
      tracking?['event_id'] != id ||
      tracking?['account_id'] != scope.ownerId ||
      tracking?['dataset_key'] != scope.datasetKey ||
      tracking?['purpose'] != 'upload' ||
      tracking?['head_namespace'] != '' ||
      binding is! Map ||
      binding['consent_grant_id'] != scope.consentGrantId) {
    return null;
  }
  final witness = await state.read('observation:$id');
  final original = tracking?['event'];
  if (witness == null ||
      original is! Map ||
      original['event_id'] != id ||
      original['source_report_id'] != observation.sourceId ||
      original['source_revision'] != witness['source_revision'] ||
      originalEventId == null &&
          original['source_revision'] != head?['revision'] ||
      (original['raw'] as Map?)?['sha256'] != observation.rawSha ||
      original['supplement_sha256'] != observation.wireSupplementSha ||
      !_matchesClientObservation(observation, original) ||
      witness['raw_sha256'] != observation.rawSha ||
      witness['supplement_sha256'] != observation.wireSupplementSha) {
    return null;
  }
  if ((witness['journal_event_id'] != observation.eventId ||
          witness['journal_revision'] != observation.revision) &&
      !await _matchesUnlinkedSettlement(
        state,
        scope,
        observation,
        witness,
        id,
        'serverSuperseded',
        trackingBinding: binding,
        revision: original['source_revision'],
      )) {
    return null;
  }
  return id;
}

const _observationMetadata = '''j.event_id,j.source_report_id,j.source_revision,
  j.captured_at,j.capture_trigger,j.payload_sha256,j.connection_id,j.consent_grant_id,j.writer_epoch''';

String _observationScalars(String raw) =>
    '''$_observationMetadata,
    json_type($raw,'\$.compact') raw_compact_type,
    json_extract($raw,'\$.raw.sha256') raw_sha256,
    json_extract($raw,'\$.raw.fetched_at') raw_fetched_at,
    json_extract($raw,'\$.raw.source') raw_source,
    json_extract($raw,'\$.supplement_sha256') supplement_sha256''';

final normalObservationColumns = '''${_observationScalars(_journalRaw)},
    CASE WHEN $normalJournalMayNeedWireHash THEN $_journalSupplement END supplement_json''';

/// Read the saved, unblocked and scoped observations of a status page.
/// Materialize their JSONB once so path projections can reuse the parse.
/// A coarse escape check on the full row avoids parsing rows with no escapes;
/// only the supplement subtree may need the alternate wire form. An escape in
/// the raw body alone must not fetch or hash the supplement.
Future<List<Map<String, Object?>>> readNormalObservationsById(
  DatabaseExecutor db,
  ShareUploadScope scope,
  List<Object?> eventIds,
) async {
  if (eventIds.isEmpty) return const [];
  final slots = List.filled(eventIds.length, '?').join(',');
  return db.rawQuery(
    '''WITH validated AS MATERIALIZED (
      SELECT $_observationMetadata,
        CASE WHEN json_valid(j.raw_event_json) THEN jsonb(j.raw_event_json) END AS valid_raw,
        CASE WHEN CAST(j.raw_event_json AS TEXT) GLOB '*'||char(92)||'[btnfru]*'
          THEN $normalJournalMayNeedWireHash
          ELSE 0 END AS may_need_wire_hash
      FROM source_journal j WHERE j.event_id IN ($slots)
        AND $normalJournalScope AND j.personal_save_state='saved' AND j.blocked_reason IS NULL
    )
    SELECT ${_observationScalars('j.valid_raw')},
      CASE WHEN j.may_need_wire_hash THEN json_extract(j.valid_raw,'\$.supplement')
      END supplement_json FROM validated j''',
    [...eventIds, ...normalJournalArgs(scope)],
  );
}

Future<Map<String, Object?>?> readNormalJournalRow(
  DatabaseExecutor db,
  ShareUploadScope scope,
  String source,
) async {
  final rows = await db.rawQuery(
    '''SELECT $normalObservationColumns,j.personal_save_state,j.blocked_reason,j.ack_status
    FROM source_journal j WHERE $normalJournalScope AND j.source_report_id=?
    ORDER BY j.source_revision DESC LIMIT 1''',
    [...normalJournalArgs(scope), source],
  );
  if (rows.isEmpty) return null;
  final row = rows.single;
  return row['personal_save_state'] == 'saved' && row['blocked_reason'] == null
      ? row
      : null;
}

Future<NormalObservation?> readNormalObservation(
  DatabaseExecutor db,
  ShareUploadScope scope,
  String source,
) async {
  final row = await readNormalJournalRow(db, scope, source);
  return row == null ? null : NormalObservation.tryRead(row);
}

/// Do not search old equal-content ACKs. A->B->A is a new observation even if
/// the intermediate B never obtained an ACK. Failed personal saves are not B.
Future<bool> normalLineageChanged(
  DatabaseExecutor db,
  V3State state,
  ShareUploadScope scope,
  NormalObservation observation,
  String originEvent,
) async {
  final origin = await state.read('observation:$originEvent');
  final revision = origin?['journal_revision'],
      journal = origin?['journal_event_id'];
  if (revision is! int || journal is! String) return true;
  return !await matchesNormalJournalLineage(
    db,
    scope,
    observation,
    journal,
    revision: revision,
  );
}

Future<bool> matchesNormalJournalLineage(
  DatabaseExecutor db,
  ShareUploadScope scope,
  NormalObservation observation,
  String eventId, {
  int? revision,
  bool requireSavedOrigin = false,
  Map<String, Object?>? requiredBinding,
}) async {
  final origin = await db.rawQuery(
    '''SELECT j.source_revision FROM source_journal j WHERE $normalJournalScope
    AND j.event_id=? AND j.source_report_id=? AND j.source_revision<=?
    AND (? IS NULL OR j.source_revision=?)
    ${requiredBinding == null ? '' : 'AND j.connection_id=? AND j.writer_epoch=?'}
    ${requireSavedOrigin ? "AND j.personal_save_state='saved' AND j.blocked_reason IS NULL AND $_journalRawSha=? AND $_journalSupplementSha=?" : ''}''',
    [
      ...normalJournalArgs(scope),
      eventId,
      observation.sourceId,
      observation.revision,
      revision,
      revision,
      if (requiredBinding != null) ...[
        requiredBinding['connection_id'],
        requiredBinding['writer_epoch'],
      ],
      if (requireSavedOrigin) ...[
        observation.rawSha,
        observation.supplementSha,
      ],
    ],
  );
  if (origin.isEmpty) return false;
  final rows = await db.rawQuery(
    '''SELECT 1 FROM source_journal j WHERE
    $normalJournalScope AND j.source_report_id=? AND j.source_revision>?
    AND j.source_revision<=? AND j.personal_save_state<>'failed'
    AND ($_journalRawSha IS NOT ? OR $_journalSupplementSha IS NOT ?
    ${requiredBinding == null ? '' : 'OR j.connection_id IS NOT ? OR j.writer_epoch IS NOT ?'}) LIMIT 1''',
    [
      ...normalJournalArgs(scope),
      observation.sourceId,
      origin.single['source_revision'],
      observation.revision,
      observation.rawSha,
      observation.supplementSha,
      if (requiredBinding != null) ...[
        requiredBinding['connection_id'],
        requiredBinding['writer_epoch'],
      ],
    ],
  );
  return rows.isEmpty;
}

/// Returns a POINTER to original evidence, not a new success/ACK/settlement.
/// Each call revalidates the origin, receipt, latest head and journal lineage.
Future<Map<String, Object?>?> normalCompletionReference({
  required DatabaseExecutor db,
  required V3State state,
  required ShareUploadScope scope,
  required NormalObservation observation,
  bool reuploadRequired = false,
  bool excluded = false,
  Map<String, Object?>? requiredBinding,
  int? minimumJournalRevision,
  DatabaseExecutor? personal,
  Map<String, Object?>? adoptionBinding,
}) async => (await _normalStorageStatus(
  state: state,
  scope: scope,
  observation: observation,
  reuploadRequired: reuploadRequired,
  excluded: excluded,
  requiredBinding: requiredBinding,
  minimumJournalRevision: minimumJournalRevision,
  adoptionBinding: adoptionBinding,
  matchesPersonal: () async =>
      (await readNormalJournalRow(
            db,
            scope,
            observation.sourceId,
          ))?['event_id'] ==
          observation.eventId &&
      await normalRecoveryOwnershipAllows(db, scope, observation) &&
      await matchesPersonalObservation(
        personal ?? await LocalDbService.db,
        observation,
        journal: db,
        scope: scope,
      ),
  savedLineage: (eventId, revision) => matchesNormalJournalLineage(
    db,
    scope,
    observation,
    eventId,
    revision: revision,
    requireSavedOrigin: true,
    requiredBinding: requiredBinding,
  ),
))?.reference;

/// Status panels use batched journal facts. No send or write uses this
/// snapshot. The receipt and the original evidence are still validated in
/// the same reader as a writer uses for a live completion reference.
final class NormalStatusLineages {
  NormalStatusLineages._(this._origins, this._scope);
  final Map<String, (String, int)> _origins;
  final ShareUploadScope _scope;
  late final String _obligation = normalObligationScope(_scope);

  static Future<NormalStatusLineages> read(
    DatabaseExecutor db,
    ShareUploadScope scope, {
    // The observations come from readNormalObservationsById, which checks
    // save state, block state, scope and reads the hashes from the same row.
    required Iterable<
      ({
        NormalObservation observation,
        Map<String, Object?>? witness,
        bool allowHistorical,
      })
    >
    savedCurrentCandidates,
  }) async {
    final origins = <String, (String, int)>{};
    final wanted = <List<Object>>[];
    for (final (:observation, :witness, :allowHistorical) in savedCurrentCandidates) {
      final id = witness?['journal_event_id'];
      final revision = witness?['journal_revision'];
      if (id is! String || revision is! int) continue;
      if (id == observation.eventId && revision == observation.revision) {
        origins[observation.sourceId] = (id, revision);
      } else if (allowHistorical && revision < observation.revision) {
        wanted.add([
          observation.sourceId,
          observation.revision,
          observation.rawSha,
          observation.supplementSha,
          id,
          revision,
        ]);
      }
    }
    if (wanted.isEmpty) return NormalStatusLineages._(origins, scope);
    final rows = await db.rawQuery(
      '''WITH wanted AS (
        SELECT json_extract(value,'\$[0]') source,
          json_extract(value,'\$[1]') latest,
          json_extract(value,'\$[2]') raw_sha,
          json_extract(value,'\$[3]') supplement_sha,
          json_extract(value,'\$[4]') origin, json_extract(value,'\$[5]') revision
        FROM json_each(?)
      )
      SELECT w.source, w.origin, w.revision
      FROM wanted w CROSS JOIN source_journal j
      WHERE j.event_id=w.origin AND $normalJournalScope AND j.source_report_id=w.source
        AND j.source_revision=w.revision AND j.source_revision<=w.latest
        AND j.personal_save_state='saved' AND j.blocked_reason IS NULL
        AND $_journalRawSha=w.raw_sha AND $_journalSupplementSha=w.supplement_sha
        AND NOT EXISTS (
          SELECT 1 FROM source_journal j WHERE $normalJournalScope
            AND j.source_report_id=w.source AND j.source_revision>w.revision
            AND j.source_revision<=w.latest AND j.personal_save_state<>'failed'
            AND ($_journalRawSha IS NOT w.raw_sha OR
                 $_journalSupplementSha IS NOT w.supplement_sha)
        )''',
      [
        jsonEncode(wanted),
        ...normalJournalArgs(scope),
        ...normalJournalArgs(scope),
      ],
    );
    return NormalStatusLineages._({
      ...origins,
      for (final row in rows)
        row['source'] as String: (
          row['origin'] as String,
          row['revision'] as int,
        ),
    }, scope);
  }

  Future<NormalStorageStatus?> storageStatus(
    V3State state,
    NormalObservation observation,
    Map<String, Object?> context, {
    required Future<bool> Function() matchesPersonal,
    required bool hasAdoption,
  }) => _normalStorageStatus(
    state: state,
    scope: _scope,
    observation: observation,
    obligation: _obligation,
    processingBinding: context,
    checkAdoption: hasAdoption,
    matchesPersonal: matchesPersonal,
    savedLineage: (id, revision) async =>
        _origins[observation.sourceId] == (id, revision),
  );
}

typedef NormalStorageStatus = ({
  Map<String, Object?>? reference,
  bool serverProcessing,
});

Future<NormalStorageStatus?> _normalStorageStatus({
  required V3State state,
  required ShareUploadScope scope,
  required NormalObservation observation,
  required Future<bool> Function(String eventId, int revision) savedLineage,
  bool reuploadRequired = false,
  bool excluded = false,
  Map<String, Object?>? requiredBinding,
  int? minimumJournalRevision,
  String? obligation,
  Map<String, Object?>? processingBinding,
  Map<String, Object?>? adoptionBinding,
  required Future<bool> Function() matchesPersonal,
  bool checkAdoption = true,
}) async {
  if (reuploadRequired || excluded) return null;
  final head = await state.read('head:${observation.sourceId}');
  final event = head?['event'];
  if (event is! Map ||
      event['event_id'] is! String ||
      event['raw'] is! Map ||
      event['source_report_id'] != observation.sourceId ||
      (event['raw'] as Map)['sha256'] != observation.rawSha ||
      event['supplement_sha256'] != observation.wireSupplementSha ||
      !_matchesClientObservation(observation, event) ||
      event['source_revision'] != head?['revision']) {
    return null;
  }
  final id = event['event_id'] as String;
  final revision = (await state.read('rev:${observation.sourceId}'))?['max'];
  // Another lane may have observed newer content. An older normal head is
  // never the current source merely because today's bytes happen to match it.
  if (revision is! int || revision != event['source_revision']) return null;
  final tracking = await state.read('tracking:$id');
  if (checkAdoption && v3ServerSupersededTrackingCandidate(tracking)) {
    final adoptionKey = normalAdoptionKey(obligation ?? normalObligationScope(scope), observation.eventId);
    final adopted = await readNormalAdoption(
      state,
      adoptionKey,
      observation,
      headId: id,
      headRevision: revision,
      originalTracking: tracking,
      requiredBinding:
          requiredBinding ??
          adoptionBinding ??
          (processingBinding?['connection_id'] == null
              ? observation.binding
              : processingBinding!),
      savedLineage: savedLineage,
      matchesPersonal: matchesPersonal,
    );
    if (adopted != null &&
        (minimumJournalRevision == null ||
            observation.revision >= minimumJournalRevision)) {
      final receipt = adopted['receipt'] as Map;
      if (receipt['state'] == 'parse_pending') {
        return (reference: null, serverProcessing: true);
      }
      return (
        reference: {
          'scope': obligation ?? normalObligationScope(scope),
          'source_id': observation.sourceId,
          'journal_event_id': observation.eventId,
          'journal_revision': observation.revision,
          'raw_sha256': observation.rawSha,
          'supplement_sha256': observation.supplementSha,
          'origin_event_id': receipt['event_id'],
          'origin_key': 'tracking:$id',
          'receipt_key': adoptionKey,
          'receipt_id': receipt['receipt_id'],
          'source_revision': (receipt['content'] as Map)['content_revision'],
          'original_binding': adopted['binding'],
        },
        serverProcessing: false,
      );
    }
  }
  if (await v3IsInactive(state, id) ||
      await state.read('repair:$id') != null ||
      await state.read('blocked:$id') != null) {
    return null;
  }
  final witness = await state.read('observation:$id');
  final unlinked =
      witness != null &&
      witness['journal_event_id'] == null &&
      witness['journal_revision'] == null;
  if (unlinked && observation.alternateWireSupplementSha == null) return null;
  final journalId = unlinked
      ? observation.eventId
      : witness?['journal_event_id'];
  final journalRevision = unlinked
      ? observation.revision
      : witness?['journal_revision'];
  if (journalId is! String ||
      journalRevision is! int ||
      (minimumJournalRevision != null &&
          journalRevision < minimumJournalRevision) ||
      !await savedLineage(journalId, journalRevision)) {
    return null;
  }
  Map<String, Object?>? receipt;
  String originKey, receiptKey;
  Map<String, Object?> binding;
  String? requestId, digest;
  final sourceKey = v3SourceKey(observation.sourceId);
  if (tracking != null) {
    if (tracking['purpose'] != 'upload' ||
        tracking['account_id'] != scope.ownerId ||
        tracking['dataset_key'] != scope.datasetKey ||
        tracking['binding'] is! Map ||
        tracking['event'] is! Map) {
      return null;
    }
    binding = (tracking['binding'] as Map).cast<String, Object?>();
    if (unlinked &&
        (tracking['head_namespace'] != '' ||
            !await _matchesUnlinkedSettlement(
              state,
              scope,
              observation,
              witness,
              id,
              'delivered',
              trackingBinding: binding,
              revision: event['source_revision'],
            ))) {
      return null;
    }
    final original = tracking['event'] as Map;
    if (original['event_id'] != id ||
        original['source_report_id'] != observation.sourceId ||
        (original['raw'] as Map?)?['sha256'] != observation.rawSha ||
        original['supplement_sha256'] != observation.wireSupplementSha ||
        !_matchesClientObservation(observation, original) ||
        original['source_revision'] != event['source_revision']) {
      return null;
    }
    originKey = 'tracking:$id';
    receiptKey = 'receipt:$id';
    receipt = await state.read(receiptKey);
    requestId = tracking['request_id'] as String?;
    digest = tracking['request_digest'] as String?;
    final ack = tracking['ack'];
    if (ack is! Map ||
        ack['protocol'] != 3 ||
        ack['request_id'] != requestId ||
        ack['request_digest'] != digest ||
        ack['results'] is! List ||
        (ack['results'] as List).length != 1) {
      return null;
    }
    if (unlinked) {
      final persisted = await state.read('ack:$id');
      if (persisted?['results'] is! List ||
          v3Hash(compactV3Ack(persisted!)) != v3Hash(ack)) {
        return null;
      }
    }
    final row = (ack['results'] as List).single;
    if (row is! Map ||
        row['event_id'] != id ||
        row['durable'] != true ||
        row['attested'] != true ||
        ![
          'stored',
          'duplicate',
          'attestation_promoted',
        ].contains(row['status']) ||
        row['content'] is! Map ||
        (row['content'] as Map)['content_revision'] !=
            event['source_revision'] ||
        (row['content'] as Map)['raw_sha256'] != observation.rawSha ||
        (row['content'] as Map)['supplement_sha256'] !=
            observation.wireSupplementSha ||
        (row['content'] as Map)['source_report_key'] != sourceKey) {
      return null;
    }
    if (processingBinding != null &&
        requestId != null &&
        digest != null &&
        sameNormalBinding(binding, processingBinding) &&
        sameNormalBinding(observation.binding, processingBinding) &&
        isReceiptUuid(row['receipt_id']) &&
        (receipt == null ||
            (const {'received', 'parse_pending'}.contains(receipt['state']) &&
                receipt['receipt_id'] == row['receipt_id'] &&
                _matchesNormalReceipt(receipt, id, sourceKey, revision, observation)))) {
      return (reference: null, serverProcessing: true);
    }
    if (row['receipt_id'] != receipt?['receipt_id']) return null;
  } else {
    if (unlinked) return null;
    // C may have no ACK/tracking. The actual discovered receipt and immutable
    // original batch together are its origin evidence, never a synthetic ACK.
    final recovered = await state.read('binding_recovery:$id');
    final batch =
        await state.read('batch:$id') ?? await v3HeldOriginal(state, id);
    if (recovered == null ||
        batch == null ||
        recovered['receipt'] is! Map ||
        batch['account_id'] != scope.ownerId ||
        batch['dataset_key'] != scope.datasetKey ||
        batch['purpose'] != 'upload' ||
        recovered['request_digest'] != v3HashForRequest(batch) ||
        recovered['request_id'] != batch['request_id']) {
      return null;
    }
    if (observation.clientObservationSha != null) {
      final events = batch['events'];
      if (events is! List ||
          events
                  .whereType<Map>()
                  .where(
                    (e) =>
                        e['event_id'] == id &&
                        _matchesClientObservation(observation, e),
                  )
                  .length !=
              1) {
        return null;
      }
    }
    binding = compactV3Binding(batch);
    receipt = validatedRecoveredReceipt(batch, recovered, id);
    if (receipt == null) return null;
    originKey = 'batch:$id';
    receiptKey = 'binding_recovery:$id';
    requestId = batch['request_id'] as String?;
    digest = recovered['request_digest'] as String?;
  }
  if ((requiredBinding != null &&
          !sameNormalBinding(binding, requiredBinding)) ||
      binding['consent_grant_id'] != scope.consentGrantId ||
      requestId == null ||
      digest == null ||
      !['published', 'not_public'].contains(receipt?['state']) ||
      !_matchesNormalReceipt(receipt, id, sourceKey, revision, observation)) {
    return null;
  }
  return (reference: {
    'scope': obligation ?? normalObligationScope(scope),
    'source_id': observation.sourceId,
    'journal_event_id': observation.eventId,
    'journal_revision': observation.revision,
    'raw_sha256': observation.rawSha,
    'supplement_sha256': observation.supplementSha,
    'origin_event_id': id,
    'origin_key': originKey,
    'receipt_key': receiptKey,
    'receipt_id': receipt!['receipt_id'],
    'request_id': requestId,
    'request_digest': digest,
    'source_revision': event['source_revision'],
    'original_binding': binding,
  }, serverProcessing: false);
}

bool _matchesNormalReceipt(
  Map<String, Object?>? receipt,
  String eventId,
  String sourceKey,
  int sourceRevision,
  NormalObservation observation,
) {
  final content = receipt?['content'];
  return receipt?['_validated'] == true &&
      receipt?['attested'] == true &&
      receipt?['event_id'] == eventId &&
      receipt?['receipt_id'] is String &&
      content is Map &&
      content['source_report_key'] == sourceKey &&
      content['raw_sha256'] == observation.rawSha &&
      content['supplement_sha256'] == observation.wireSupplementSha &&
      content['content_revision'] == sourceRevision;
}

bool _matchesClientObservation(NormalObservation observation, Map event) =>
    observation.clientObservationSha == null ||
    event['client_observation_sha256'] == observation.clientObservationSha;

Future<bool> validateNormalCompletionReference({
  required DatabaseExecutor db,
  required V3State state,
  required ShareUploadScope scope,
  required NormalObservation observation,
  required Map<String, Object?> reference,
  bool reuploadRequired = false,
  bool excluded = false,
  Map<String, Object?>? requiredBinding,
  int? minimumJournalRevision,
  DatabaseExecutor? personal,
  Map<String, Object?>? adoptionBinding,
}) async {
  final live = await normalCompletionReference(
    db: db,
    state: state,
    scope: scope,
    observation: observation,
    reuploadRequired: reuploadRequired,
    excluded: excluded,
    requiredBinding: requiredBinding,
    minimumJournalRevision: minimumJournalRevision,
    personal: personal,
    adoptionBinding: adoptionBinding,
  );
  return live != null && jsonEncode(live) == jsonEncode(reference);
}

String normalAdoptionKey(String obligation, String journalId) =>
    'superseded_adopted:$obligation:$journalId';

bool normalAdoptedCompletion(Map<String, Object?>? reference) =>
    reference?['receipt_key'] is String &&
    (reference!['receipt_key'] as String).startsWith('superseded_adopted:');

bool receiptMatchesNormalObservation(
  Map receipt,
  NormalObservation observation,
) {
  final content = receipt['content'];
  return validReportStateReceipt(receipt) &&
      receipt['client_observation_sha256'] ==
          observation.clientObservationSha &&
      content is Map &&
      content['source_report_key'] == v3SourceKey(observation.sourceId) &&
      content['raw_sha256'] == observation.rawSha &&
      content['supplement_sha256'] == observation.wireSupplementSha;
}

Future<Map<String, Object?>?> readNormalAdoption(
  V3State state,
  String adoptionKey,
  NormalObservation observation, {
  required String headId,
  required int headRevision,
  Map<String, Object?>? originalTracking,
  required Map<String, Object?> requiredBinding,
  required Future<bool> Function(String, int) savedLineage,
  required Future<bool> Function() matchesPersonal,
}) async {
  final pointer = await state.read(adoptionKey);
  final receipt = pointer?['receipt'];
  final binding = pointer?['binding'];
  if (pointer?['head_id'] != headId ||
      pointer?['head_revision'] != headRevision ||
      pointer?['source_id'] != observation.sourceId ||
      pointer?['journal_revision'] != observation.revision ||
      binding is! Map ||
      !sameNormalBinding(binding, requiredBinding) ||
      !sameNormalBinding(observation.binding, binding) ||
      receipt is! Map ||
      receipt['event_id'] == headId ||
      !receiptMatchesNormalObservation(receipt, observation)) {
    return null;
  }
  final adoptedId = receipt['event_id'] as String;
  if (!v3ServerSupersededTrackingCandidate(
        originalTracking ?? await state.read('tracking:$headId'),
      ) ||
      await state.read('repair:$headId') != null ||
      await state.read('blocked:$headId') != null ||
      await state.read('superseded:$headId') != null ||
      await v3IsInactive(state, adoptedId) ||
      await state.read('blocked:$adoptedId') != null ||
      await state.read('repair:$adoptedId') != null ||
      !await savedLineage(observation.eventId, observation.revision) ||
      !await matchesPersonal()) {
    return null;
  }
  return pointer;
}

/// Read the applied ownership evidence in the same database snapshot as the
/// journal. Also used inside the recovery write transaction, after probing.
Future<bool> normalRecoveryOwnershipAllows(
  DatabaseExecutor db,
  ShareUploadScope scope,
  NormalObservation observation,
) async {
  final context = (await FenceFacts.activeContextRows(db)).firstOrNull;
  if (context == null ||
      context['dataset_key'] != scope.datasetKey ||
      context['contributor_fingerprint'] != normalContributor(scope.ownerId) ||
      !sameNormalBinding(observation.binding, context)) {
    return false;
  }
  final incarnation = await db.query(
    'meta',
    columns: ['value'],
    where: 'key=?',
    whereArgs: ['db_incarnation'],
  );
  final dbId = incarnation.firstOrNull?['value'];
  if (dbId is! String || dbId.isEmpty) return true;
  final key = ownershipUploadKey(dbId, scope.ownerId);
  final rows = await db.query(
    'meta',
    columns: ['key', 'value'],
    where: 'key IN (?,?)',
    whereArgs: [key, '$key:snapshot'],
  );
  final values = {for (final row in rows) row['key']: row['value']};
  try {
    final control = values[key];
    if (control != null &&
        (control is! String ||
            AccountUploadControl.parse(jsonDecode(control)).blocked)) {
      return false;
    }
    final stored = values['$key:snapshot'];
    if (stored == null) return true;
    if (stored is! String) return false;
    final snapshot = OwnershipSnapshot.fromStored(jsonDecode(stored), null);
    final sourceKey = v3SourceKey(observation.sourceId);
    return !snapshot.excludedKeys.contains(sourceKey) &&
        !snapshot.reuploads.any((r) => r.ref.sourceReportKey == sourceKey);
  } on FormatException {
    return false;
  }
}
