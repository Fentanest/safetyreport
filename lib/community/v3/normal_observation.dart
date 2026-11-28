import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';
import '../upload/share_upload_service.dart';
import 'metadata.dart';
import 'ownership_pending.dart';
import 'persistence.dart';
import 'wire.dart';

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

const fineEstimateResendTrigger = 'fine_estimate_resend';

/// Hashes and original observation facts only; raw JSON remains in personal DB.
class NormalObservation {
  const NormalObservation._({
    required this.sourceId,
    required this.eventId,
    required this.revision,
    required this.rawSha,
    required this.supplementSha,
    required this.capturedAt,
    required this.trigger,
    required this.binding,
    required this.rawMetadata,
    required this.clientObservationSha,
  });
  final String sourceId, eventId, rawSha, supplementSha, capturedAt, trigger;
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

  static NormalObservation? tryRead(Map<String, Object?> row) {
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
    return NormalObservation._(
      sourceId: sourceId,
      eventId: eventId,
      revision: revision,
      rawSha: rawSha,
      supplementSha: supplementSha,
      capturedAt: capturedAt,
      trigger: trigger,
      binding: binding,
      rawMetadata: rawMetadata,
      clientObservationSha: trigger == fineEstimateResendTrigger
          ? row['payload_sha256'] as String?
          : null,
    );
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
const _journalSupplementSha =
    "json_extract($_journalRaw,'\$.supplement_sha256')";

Future<String?> normalOwnershipHoldForObservation(
  V3State state,
  ShareUploadScope scope,
  NormalObservation observation,
) async {
  final head = await state.read('head:${observation.sourceId}');
  final event = head?['event'];
  final id = event is Map ? event['event_id'] : null;
  if (event is! Map || id is! String ||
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
      marker?['supplement_sha256'] != observation.supplementSha) {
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
          headEvent['supplement_sha256'] != observation.supplementSha ||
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
      original['supplement_sha256'] != observation.supplementSha ||
      !_matchesClientObservation(observation, original) ||
      witness['journal_event_id'] != observation.eventId ||
      witness['journal_revision'] != observation.revision ||
      witness['raw_sha256'] != observation.rawSha ||
      witness['supplement_sha256'] != observation.supplementSha) {
    return null;
  }
  return id;
}

const normalObservationColumns =
    '''j.event_id,j.source_report_id,j.source_revision,
  j.captured_at,j.capture_trigger,j.payload_sha256,j.connection_id,j.consent_grant_id,j.writer_epoch,
  json_type($_journalRaw,'\$.compact') raw_compact_type,
  $_journalRawSha raw_sha256,
  json_extract($_journalRaw,'\$.raw.fetched_at') raw_fetched_at,
  json_extract($_journalRaw,'\$.raw.source') raw_source,
  $_journalSupplementSha supplement_sha256''';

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
}) => _normalCompletionReference(
  db: db,
  state: state,
  scope: scope,
  observation: observation,
  reuploadRequired: reuploadRequired,
  excluded: excluded,
  requiredBinding: requiredBinding,
  minimumJournalRevision: minimumJournalRevision,
);

/// Compact journal evidence for one backlog chunk. The display read has no
/// write authority and shares the completion validator with the live path.
class NormalBacklogLineage {
  NormalBacklogLineage._(this._db, this._scope, this._bySource);

  final DatabaseExecutor _db;
  final ShareUploadScope _scope;
  final Map<String, Map<String, Map<String, Object?>>> _bySource;

  static Future<NormalBacklogLineage> read(
    DatabaseExecutor db,
    ShareUploadScope scope,
    List<String> sources,
  ) async {
    final slots = List.filled(sources.length, '?').join(',');
    final rows = await db.rawQuery(
      '''SELECT j.source_report_id,j.event_id,j.source_revision,
      j.personal_save_state,j.blocked_reason,$_journalRawSha raw_sha256,
      $_journalSupplementSha supplement_sha256,j.connection_id,j.writer_epoch
      FROM source_journal j WHERE $normalJournalScope
      AND j.source_report_id IN ($slots)''',
      [...normalJournalArgs(scope), ...sources],
    );
    final bySource = <String, Map<String, Map<String, Object?>>>{};
    for (final row in rows) {
      final source = row['source_report_id'] as String;
      (bySource[source] ??= {})[row['event_id'] as String] = row;
    }
    return NormalBacklogLineage._(db, scope, bySource);
  }

  Future<Map<String, Object?>?> completionReference(
    V3State state,
    NormalObservation observation,
  ) => _normalCompletionReference(
    db: _db,
    state: state,
    scope: _scope,
    observation: observation,
    backlogLineage: this,
  );

  bool _hasSavedOrigin(
    NormalObservation observation,
    String eventId,
    int revision,
  ) {
    final row = _bySource[observation.sourceId]?[eventId];
    return row != null &&
        row['source_revision'] == revision &&
        row['personal_save_state'] == 'saved' &&
        row['blocked_reason'] == null &&
        _sameHashes(row, observation);
  }

  bool _matches(
    NormalObservation observation,
    String eventId,
    int revision,
  ) {
    final rows = _bySource[observation.sourceId];
    if (rows == null ||
        rows[eventId]?['source_revision'] != revision ||
        revision > observation.revision) {
      return false;
    }
    return !rows.values.any((row) {
      final next = row['source_revision'] as int;
      return next > revision &&
          next <= observation.revision &&
          row['personal_save_state'] != 'failed' &&
          !_sameHashes(row, observation);
    });
  }

  static bool _sameHashes(
    Map<String, Object?> row,
    NormalObservation observation,
  ) =>
      row['raw_sha256'] == observation.rawSha &&
      row['supplement_sha256'] == observation.supplementSha;
}

Future<Map<String, Object?>?> _normalCompletionReference({
  required DatabaseExecutor db,
  required V3State state,
  required ShareUploadScope scope,
  required NormalObservation observation,
  bool reuploadRequired = false,
  bool excluded = false,
  Map<String, Object?>? requiredBinding,
  int? minimumJournalRevision,
  NormalBacklogLineage? backlogLineage,
}) async {
  if (reuploadRequired || excluded) return null;
  final head = await state.read('head:${observation.sourceId}');
  final event = head?['event'];
  if (event is! Map ||
      event['event_id'] is! String ||
      event['raw'] is! Map ||
      event['source_report_id'] != observation.sourceId ||
      (event['raw'] as Map)['sha256'] != observation.rawSha ||
      event['supplement_sha256'] != observation.supplementSha ||
      !_matchesClientObservation(observation, event) ||
      event['source_revision'] != head?['revision']) {
    return null;
  }
  final id = event['event_id'] as String;
  final revision = (await state.read('rev:${observation.sourceId}'))?['max'];
  // Another lane may have observed newer content. An older normal head is
  // never the current source merely because today's bytes happen to match it.
  if (revision is! int || revision != event['source_revision']) return null;
  if (await v3IsInactive(state, id) ||
      await state.read('repair:$id') != null ||
      await state.read('blocked:$id') != null ||
      (backlogLineage == null &&
          await normalLineageChanged(db, state, scope, observation, id))) {
    return null;
  }
  final witness = await state.read('observation:$id');
  final journalId = witness?['journal_event_id'];
  final journalRevision = witness?['journal_revision'];
  if (journalId is! String ||
      journalRevision is! int ||
      (backlogLineage != null &&
          !backlogLineage._matches(observation, journalId, journalRevision)) ||
      (minimumJournalRevision != null &&
          journalRevision < minimumJournalRevision) ||
      (requiredBinding != null &&
          !await matchesNormalJournalLineage(
            db,
            scope,
            observation,
            journalId,
            revision: journalRevision,
            requireSavedOrigin: true,
            requiredBinding: requiredBinding,
          ))) {
    return null;
  }
  // The old producer's namespace/owner/dataset/local/grant must be evidenced,
  // not filled in from today's status. Exact binding is allowed to be older.
  final hasSavedOrigin = backlogLineage != null
      ? backlogLineage._hasSavedOrigin(observation, journalId, journalRevision)
      : (await db.rawQuery(
          '''SELECT j.event_id FROM source_journal j WHERE
    $normalJournalScope AND j.event_id=? AND j.source_revision=?
    AND j.source_report_id=? AND j.personal_save_state='saved' AND j.blocked_reason IS NULL
    AND $_journalRawSha=?
    AND $_journalSupplementSha=?''',
          [
            ...normalJournalArgs(scope),
            journalId,
            journalRevision,
            observation.sourceId,
            observation.rawSha,
            observation.supplementSha,
          ],
        )).isNotEmpty;
  if (!hasSavedOrigin) return null;
  Map<String, Object?>? receipt;
  String originKey, receiptKey;
  Map<String, Object?> binding;
  String? requestId, digest;
  final tracking = await state.read('tracking:$id');
  if (tracking != null) {
    if (tracking['purpose'] != 'upload' ||
        tracking['account_id'] != scope.ownerId ||
        tracking['dataset_key'] != scope.datasetKey ||
        tracking['binding'] is! Map ||
        tracking['event'] is! Map) {
      return null;
    }
    binding = (tracking['binding'] as Map).cast<String, Object?>();
    final original = tracking['event'] as Map;
    if (original['event_id'] != id ||
        original['source_report_id'] != observation.sourceId ||
        (original['raw'] as Map?)?['sha256'] != observation.rawSha ||
        original['supplement_sha256'] != observation.supplementSha ||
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
    final row = (ack['results'] as List).single;
    if (row is! Map ||
        row['event_id'] != id ||
        row['durable'] != true ||
        row['attested'] != true ||
        row['receipt_id'] != receipt?['receipt_id'] ||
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
            observation.supplementSha ||
        (row['content'] as Map)['source_report_key'] !=
            v3SourceKey(observation.sourceId)) {
      return null;
    }
  } else {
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
  final content = receipt?['content'];
  if ((requiredBinding != null &&
          !sameNormalBinding(binding, requiredBinding)) ||
      binding['consent_grant_id'] != scope.consentGrantId ||
      requestId == null ||
      digest == null ||
      receipt?['_validated'] != true ||
      receipt?['attested'] != true ||
      !['published', 'not_public'].contains(receipt?['state']) ||
      receipt?['event_id'] != id ||
      receipt?['receipt_id'] is! String ||
      content is! Map ||
      content['source_report_key'] != v3SourceKey(observation.sourceId) ||
      content['raw_sha256'] != observation.rawSha ||
      content['supplement_sha256'] != observation.supplementSha ||
      content['content_revision'] != event['source_revision']) {
    return null;
  }
  return {
    'scope': normalObligationScope(scope),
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
  };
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
}) async {
  final live = await normalCompletionReference(
    db: db,
    state: state,
    scope: scope,
    observation: observation,
    reuploadRequired: reuploadRequired,
    excluded: excluded,
  );
  return live != null && jsonEncode(live) == jsonEncode(reference);
}
