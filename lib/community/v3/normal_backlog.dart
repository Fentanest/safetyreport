import '../../services/local_db_service.dart';
import 'capture_retry_policy.dart';
import 'normal_personal_commit.dart';
import 'source_queue.dart' show v3NormalQueueScope;
import 'wire.dart' show v3SourceKey;

import 'package:sqflite/sqflite.dart';

import '../upload/share_upload_service.dart';
import 'normal_observation.dart';
import 'ownership_pending.dart';
import 'persistence.dart';

// Both the metadata query and its body projection are bounded to one page.
const _pageSize = 256;

/// Queue states whose stored raw can no longer be sent. These mirror the
/// final states in `source_queue.dart` (`v3FinalSourceStates`) plus the drained
/// close state, so a linked row with no sendable bytes is a `cannotSend`
/// obligation instead of a permanent "waiting to send" count.
const _terminalQueueStates = {
  'missing',
  'corrupt',
  'unsupported',
  'raw_too_large',
  'unavailable_exhausted',
};

bool _permanentRetry(Object? retry) =>
    retry is Map &&
    captureRetryClass(retry['reason']) == CaptureRetryClass.permanent;

bool _terminalQueueState(Object? state) =>
    state is String && _terminalQueueStates.contains(state);

class NormalUploadBacklog {
  const NormalUploadBacklog({
    required this.owed,
    required this.completed,
    required this.published,
    required this.blocked,
    required this.awaitingPersonalSave,
    this.oldest,
    this.unconfirmed = 0,
    this.serverProcessing = 0,
    this.cannotSend = 0,
  });
  final int owed, completed, published, blocked, awaitingPersonalSave;
  final int unconfirmed, serverProcessing, cannotSend;
  final String? oldest;
  int get pending =>
      owed -
      completed -
      blocked -
      unconfirmed -
      serverProcessing -
      cannotSend;
}

class NormalUploadBacklogCancelled implements Exception {
  const NormalUploadBacklogCancelled();

  static void check(bool Function()? isCancelled) {
    if (isCancelled?.call() == true) throw const NormalUploadBacklogCancelled();
  }
}

/// Durable source obligations, not counts from the most recent HTTP run. A
/// read error propagates. Inspect only the latest obligations and their
/// evidence, using bounded pages so the upload writer can enter between reads.
/// Without a current authenticated owner, completion cannot be inferred.
Future<NormalUploadBacklog> readNormalUploadBacklog({
  required DatabaseExecutor db,
  required String namespace,
  required String local,
  required Map<String, Object?> context,
  String? owner,
  String? collectedJobKey,
  bool Function()? isCancelled,
}) async {
  void checkCancelled() => NormalUploadBacklogCancelled.check(isCancelled);
  checkCancelled();
  final stateScope = owner == null
      ? null
      : v3StateScope(
          owner: owner,
          dataset: context['dataset_key'],
          local: local,
        );
  final hasState =
      stateScope != null &&
      (await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_client_state'",
      )).isNotEmpty;
  checkCancelled();
  final state = hasState ? SqlV3State.readOnly(db, stateScope) : null;
  final scope = owner == null
      ? null
      : ShareUploadScope(
          projectNamespace: namespace,
          ownerId: owner,
          datasetKey: context['dataset_key'] as String,
          localDatasetId: local,
          consentGrantId: context['consent_grant_id'] as String,
        );
  var after = '',
      owed = 0,
      completed = 0,
      published = 0,
      blocked = 0,
      awaiting = 0,
      unconfirmed = 0,
      serverProcessing = 0,
      cannotSend = 0;
  String? oldest;
  while (true) {
    checkCancelled();
    final rows = await db.rawQuery(
      '''SELECT j.event_id,j.source_report_id,j.source_revision,j.captured_at,
      j.personal_save_state,j.blocked_reason,j.capture_trigger,
      j.raw_event_json IS NOT NULL AS has_raw,
      CASE WHEN json_valid(j.raw_event_json)
        AND json_extract(j.raw_event_json,'\$.compact') = 1 THEN 1 ELSE 0 END AS is_compact
      FROM source_journal j WHERE j.project_namespace=? AND j.local_dataset_id=?
      AND j.dataset_key=? AND j.contributor_fingerprint=? AND j.consent_grant_id=?
      AND (? IS NULL OR EXISTS(SELECT 1 FROM meta cp JOIN source_journal witness
        ON json_valid(cp.value) AND witness.event_id=json_extract(CASE WHEN json_valid(cp.value) THEN cp.value ELSE '{}' END,'\$.journal_event_id')
        AND witness.source_revision=json_extract(CASE WHEN json_valid(cp.value) THEN cp.value ELSE '{}' END,'\$.journal_revision')
        AND witness.personal_save_state='saved' AND witness.source_report_id=j.source_report_id
        AND witness.project_namespace=j.project_namespace AND witness.local_dataset_id=j.local_dataset_id
        AND witness.dataset_key=j.dataset_key AND witness.contributor_fingerprint=j.contributor_fingerprint
        AND witness.consent_grant_id=j.consent_grant_id WHERE cp.key=?||j.source_report_id))
      AND j.source_report_id>? AND NOT EXISTS(SELECT 1 FROM source_journal newer
        WHERE newer.project_namespace=j.project_namespace AND newer.local_dataset_id=j.local_dataset_id
        AND newer.dataset_key=j.dataset_key AND newer.contributor_fingerprint=j.contributor_fingerprint
        AND newer.consent_grant_id=j.consent_grant_id AND newer.source_report_id=j.source_report_id
        AND newer.source_revision>j.source_revision)
      ORDER BY j.source_report_id COLLATE BINARY LIMIT $_pageSize''',
      [
        namespace,
        local,
        context['dataset_key'],
        context['contributor_fingerprint'],
        context['consent_grant_id'],
        collectedJobKey,
        collectedJobKey == null ? null : '$collectedJobKey:collected:',
        after,
      ],
    );
    checkCancelled();
    if (rows.isEmpty) break;
    after = rows.last['source_report_id'] as String;
    final evidence = state != null && scope != null
        ? await _readStatusPage(state, scope, rows, context, checkCancelled)
        : const <String, _Status>{};
    checkCancelled();
    for (final row in rows) {
      owed++;
      final saveState = row['personal_save_state'];
      if (saveState == 'failed') {
        cannotSend++;
        continue;
      }
      if (saveState != 'saved') {
        // Only a recoverable pending trigger still owes a link/replay pass.
        // Any other pending trigger has no path left and is a non-send.
        if (saveState == 'pending' &&
            recoverablePendingTriggers.contains(row['capture_trigger'])) {
          awaiting++;
        } else {
          cannotSend++;
        }
        continue;
      }
      if (row['blocked_reason'] != null) {
        blocked++;
        continue;
      }
      if (row['has_raw'] != 1) {
        // Without the raw event body the row cannot produce an upload.
        cannotSend++;
        continue;
      }
      final captured = row['captured_at'] as String;
      final status = evidence[row['source_report_id']];
      if (status == _Status.published || status == _Status.completed) {
        completed++;
        if (status == _Status.published) published++;
      } else if (status == _Status.serverProcessing) {
        serverProcessing++;
      } else if (status == _Status.cannotSend) {
        cannotSend++;
      } else {
        if (status == _Status.unconfirmed) unconfirmed++;
        // A non-send row must not set the "oldest waiting" time, or the panel
        // reports a permanently stopped obligation as a long stall.
        if (oldest == null || captured.compareTo(oldest) < 0) oldest = captured;
      }
    }
    if (rows.length < _pageSize) break;
    // Yield between independent pages so delivery can acquire the same DB.
    await Future<void>.delayed(Duration.zero);
  }
  return NormalUploadBacklog(
    owed: owed,
    completed: completed,
    published: published,
    blocked: blocked,
    awaitingPersonalSave: awaiting,
    unconfirmed: unconfirmed,
    serverProcessing: serverProcessing,
    cannotSend: cannotSend,
    oldest: oldest,
  );
}

enum _Status {
  completed,
  published,
  unconfirmed,
  pending,
  serverProcessing,
  cannotSend,
}

/// Only the keys of this page may participate in the status projection. A
/// missing key is absent; it cannot start a read of the live writer store.
class _StatusState extends SqlV3State {
  _StatusState(SqlV3State sql, this.rows)
    : super(sql.db, sql.scope, readOnly: true);

  final Map<String, Map<String, Object?>> rows;

  @override
  Future<Map<String, Object?>?> read(String key) async => rows[key];
}

String? _eventId(Map<String, Object?>? head) {
  final event = head?['event'];
  final id = event is Map ? event['event_id'] : null;
  return id is String ? id : null;
}

Future<Map<String, _Status>> _readStatusPage(
  SqlV3State sql,
  ShareUploadScope scope,
  List<Map<String, Object?>> rows,
  Map<String, Object?> context,
  void Function() checkCancelled,
) async {
  final obligation = normalObligationScope(scope);
  final retryPrefix = 'capture_retry:$obligation:';
  // The capture link is keyed by the queue scope of the current binding. Rows
  // from an older binding keep their retry witness and are still classified
  // from it, so the link is only an extra signal when the scope is valid.
  String? queueScope;
  try {
    queueScope = v3NormalQueueScope(
      namespace: scope.projectNamespace,
      owner: scope.ownerId,
      local: scope.localDatasetId,
      context: context,
    );
  } on ArgumentError {
    queueScope = null;
  }
  final candidates = {
    for (final row in rows)
      if (row['personal_save_state'] == 'saved' &&
          row['blocked_reason'] == null &&
          row['has_raw'] == 1)
        row['source_report_id'] as String: (
          row: row,
          event: row['event_id'] as String,
          pointer: _completionPointer(
            obligation,
            row['source_report_id'] as String,
          ),
        ),
  };
  final cache = await sql.readStatusRows(
    payloadKeys: {
      for (final MapEntry(key: source, value: candidate)
          in candidates.entries) ...[
        candidate.pointer,
        'head:$source',
        'rev:$source',
        // Prefetch the retry witness for every candidate, including rows that
        // still have neither a head nor a completion pointer. A permanent
        // retry is a non-send even when no observation was ever published.
        '$retryPrefix${candidate.event}',
        if (queueScope != null) 'capture_link:$queueScope:${candidate.event}',
      ],
    },
  );
  checkCancelled();
  final linkStates = await _readLinkQueueStates(
    sql,
    queueScope,
    candidates,
    cache,
  );
  checkCancelled();
  // A row without either a head or a completion pointer is pending unless its
  // retry witness (or link) proves it can never be sent. Keep its journal body
  // off this read path.
  final evidencedEvents = [
    for (final MapEntry(key: source, value: candidate) in candidates.entries)
      if (cache.containsKey(candidate.pointer) ||
          cache.containsKey('head:$source'))
        candidate.event,
  ];
  final details = await readNormalObservationsById(
    sql.db,
    scope,
    evidencedEvents,
  );
  checkCancelled();
  final observations = NormalObservation.readStatusPage(details);
  final entries = [
    for (var i = 0; i < details.length; i++)
      _StatusEntry(
        details[i],
        obligation,
        observations[i],
        candidates[details[i]['source_report_id']]?.pointer,
      ),
  ];
  final eventIds = <String>{};
  for (final entry in entries) {
    if (entry.observation == null) continue;
    final id = _eventId(cache['head:${entry.source}']);
    if (id != null) {
      entry.eventId = id;
      eventIds.add(id);
    }
  }
  cache.addAll(
    await sql.readStatusRows(
      payloadKeys: {
        for (final id in eventIds) ...[
          'observation:$id',
          'tracking:$id',
          'receipt:$id',
          'binding_recovery:$id',
          '$v3OwnershipUnconfirmed$id',
        ],
        for (final entry in entries)
          if (entry.eventId != null) entry.adoptionKey,
      },
      presenceKeys: {
        for (final id in eventIds) ...[
          'quarantined:$id',
          'superseded:$id',
          'repair:$id',
          'blocked:$id',
        ],
      },
    ),
  );
  checkCancelled();
  final adoptedIds = {
    for (final entry in entries)
      if (cache[entry.adoptionKey]?['receipt']
            case {'event_id': final String id})
          id,
  };
  if (adoptedIds.isNotEmpty) {
    cache.addAll(
      await sql.readStatusRows(
        payloadKeys: const {},
        presenceKeys: {
          for (final id in adoptedIds) ...[
            'blocked:$id',
            'repair:$id',
            'quarantined:$id',
            'superseded:$id',
          ],
        },
      ),
    );
    checkCancelled();
  }
  final unlinked = <String, ({String queueScope, String link})>{};
  for (final entry in entries) {
    final id = entry.eventId;
    final observation = entry.observation;
    if (id == null || observation == null) continue;
    final witness = cache['observation:$id'];
    if (witness == null ||
        witness['journal_event_id'] != null ||
        witness['journal_revision'] != null) {
      continue;
    }
    final queueScope = unlinkedNormalQueueScope(scope, observation);
    if (queueScope != null) {
      unlinked[entry.source] = (
        queueScope: queueScope,
        link: normalCaptureLinkKey(queueScope, observation.eventId),
      );
    }
  }
  if (unlinked.isNotEmpty) {
    cache.addAll(
      await sql.readStatusRows(
        payloadKeys: {for (final keys in unlinked.values) keys.link},
      ),
    );
    checkCancelled();
    cache.addAll(
      await sql.readStatusRows(
        payloadKeys: {
          for (final entry in entries)
            if (unlinked[entry.source] case final keys?)
              if (cache[keys.link]?['queue_item_id'] case String item) ...[
                'ack:${entry.eventId}',
                ...UnlinkedNormalKeys(
                  keys.queueScope,
                  item,
                  entry.eventId!,
                ).all,
              ],
        },
      ),
    );
  }
  checkCancelled();
  final lineages = await NormalStatusLineages.read(
    sql.db,
    scope,
    savedCurrentCandidates: [
      for (final entry in entries)
        if (entry.eventId case final id?)
          if (cache.containsKey('tracking:$id') ||
              cache.containsKey('receipt:$id') ||
              cache.containsKey('binding_recovery:$id') ||
              cache.containsKey(entry.adoptionKey))
            (
              observation: entry.observation!,
              // Before the first receipt arrives, require an ACK linked to
              // the exact current journal. This uses only the existing page.
              allowHistorical:
                  cache.containsKey('receipt:$id') ||
                  cache.containsKey('binding_recovery:$id'),
              // The status projection already proved the saved, scoped row.
              // The reader still validates the original item, settlement and ACK.
              witness: unlinked.containsKey(entry.source)
                  ? {
                      'journal_event_id': entry.observation!.eventId,
                      'journal_revision': entry.observation!.revision,
                    }
                  : cache['observation:$id'],
            ),
    ],
  );
  checkCancelled();
  final state = _StatusState(sql, cache);
  final fallback = <_StatusEntry>[];
  final result = <String, _Status>{};
  bool isCannotSend(_StatusEntry entry) {
    final eventId = entry.row['event_id'] as String;
    if (_permanentRetry(cache['$retryPrefix$eventId'])) return true;
    if (_terminalQueueState(linkStates[eventId])) return true;
    return _currentHeadQuarantined(cache, entry);
  }

  for (final entry in entries) {
    final id = entry.eventId;
    if (id != null &&
        (cache.containsKey('$v3OwnershipUnconfirmed$id') ||
            (!cache.containsKey('tracking:$id') &&
                cache.containsKey('binding_recovery:$id')))) {
      fallback.add(entry);
    } else {
      result[entry.source] = await entry.classify(
        state,
        scope,
        lineages,
        context,
        cannotSend: isCannotSend(entry),
      );
    }
  }
  // Only recovery and ownership can use the original request body. Fetch a
  // few at a time and discard them before the next batch (up to 3 MiB each).
  for (var start = 0; start < fallback.length; start += 8) {
    checkCancelled();
    final batch = fallback.skip(start).take(8);
    final keys = {
      for (final entry in batch) ...[
        'batch:${entry.eventId}',
        'renewal:${entry.eventId}',
      ],
    };
    cache.addAll(await sql.readStatusRows(payloadKeys: keys));
    checkCancelled();
    for (final entry in batch) {
      result[entry.source] = await entry.classify(
        state,
        scope,
        lineages,
        context,
        cannotSend: isCannotSend(entry),
      );
    }
    for (final key in keys) {
      cache.remove(key);
    }
  }
  // Candidates that never reached an observation still owe a retry or link
  // witness. Classify them without reading any journal body.
  final evidencedSources = {for (final entry in entries) entry.source};
  for (final MapEntry(key: source, value: candidate) in candidates.entries) {
    if (evidencedSources.contains(source)) continue;
    final permanent = _permanentRetry(
      cache['$retryPrefix${candidate.event}'],
    );
    final terminal = _terminalQueueState(linkStates[candidate.event]);
    result[source] = permanent || terminal
        ? _Status.cannotSend
        : _Status.pending;
  }
  return result;
}

/// Resolve the queue row behind each active capture link. Only a terminal
/// source state means the stored bytes can never be sent; a pending retry
/// row is still waiting for its next pass.
Future<Map<String, String>> _readLinkQueueStates(
  SqlV3State sql,
  String? queueScope,
  Map<
    String,
    ({Map<String, Object?> row, String event, String pointer})
  >
  candidates,
  Map<String, Map<String, Object?>> cache,
) async {
  if (queueScope == null) return const {};
  final eventByItem = <String, String>{};
  for (final candidate in candidates.values) {
    final link = cache['capture_link:$queueScope:${candidate.event}'];
    if (link?['queue_item_id'] case final String item) {
      eventByItem[item] = candidate.event;
    }
  }
  if (eventByItem.isEmpty) return const {};
  final placeholders = List.filled(eventByItem.length, '?').join(',');
  final rows = await sql.db.rawQuery(
    'SELECT item_id,source_state FROM v3_source_queue '
    'WHERE scope=? AND item_id IN ($placeholders)',
    [queueScope, ...eventByItem.keys],
  );
  return {
    for (final row in rows)
      if (eventByItem[row['item_id']] case final event?)
        if (row['source_state'] case final String state) event: state,
  };
}

/// A `quarantined:`/`blocked:` marker only stops the current observation. If
/// an old head was replaced by a newer revision with different content, the
/// row must stay pending.
bool _currentHeadQuarantined(
  Map<String, Map<String, Object?>> cache,
  _StatusEntry entry,
) {
  final headId = _eventId(cache['head:${entry.source}']);
  if (headId == null) return false;
  if (!cache.containsKey('quarantined:$headId') &&
      !cache.containsKey('blocked:$headId')) {
    return false;
  }
  final witness = cache['observation:$headId'];
  if (witness == null) return false;
  final journal = witness['journal_event_id'];
  final revision = witness['journal_revision'];
  if (journal != null || revision != null) {
    return journal == entry.row['event_id'] &&
        revision == entry.row['source_revision'];
  }
  // An unlinked head has no journal witness; compare its content identity.
  final observation = entry.observation;
  if (observation == null) return false;
  return witness['raw_sha256'] == observation.rawSha &&
      witness['supplement_sha256'] == observation.supplementSha;
}

String _completionPointer(String obligation, String source) =>
    'completion_ref:$obligation:${v3SourceKey(source)}';

class _StatusEntry {
  _StatusEntry(this.row, String obligation, this.observation, String? pointer)
    : source = row['source_report_id'] as String,
      adoptionKey = normalAdoptionKey(obligation, row['event_id'] as String),
      pointerKey =
          pointer ??
          _completionPointer(obligation, row['source_report_id'] as String);

  final Map<String, Object?> row;
  final String source, pointerKey, adoptionKey;
  final NormalObservation? observation;
  String? eventId;

  Future<_Status> classify(
    _StatusState state,
    ShareUploadScope scope,
    NormalStatusLineages lineages,
    Map<String, Object?> context, {
    bool cannotSend = false,
  }) async {
    final observation = this.observation;
    var serverProcessing = false;
    final hasAdoption = state.rows.containsKey(adoptionKey);
    if (observation != null && eventId != null) {
      final status = await lineages.storageStatus(
        state,
        observation,
        context,
        hasAdoption: hasAdoption,
        matchesPersonal: () async =>
            await normalRecoveryOwnershipAllows(state.db, scope, observation) &&
            await matchesPersonalObservation(
              await LocalDbService.db,
              observation,
              journal: state.db,
              scope: scope,
            ),
      );
      final reference = status?.reference;
      serverProcessing = status?.serverProcessing ?? false;
      if (reference != null) {
        final key = reference['receipt_key'] as String;
        final stored = state.rows[key];
        final receipt =
            key.startsWith('binding_recovery:') ||
                key.startsWith('superseded_adopted:')
            ? (stored?['receipt'])
            : stored;
        return receipt is Map && receipt['state'] == 'published'
            ? _Status.published
            : _Status.completed;
      }
    }
    if (serverProcessing && hasAdoption) return _Status.serverProcessing;
    final pointer = state.rows[pointerKey];
    if ((pointer != null &&
            pointer['journal_event_id'] == row['event_id'] &&
            pointer['journal_revision'] == row['source_revision'] &&
            pointer['raw_sha256'] == row['raw_sha256'] &&
            pointer['supplement_sha256'] == row['supplement_sha256']) ||
        (observation != null &&
            (await normalSupersededEventForObservation(
                      state,
                      scope,
                      observation,
                    ) !=
                    null ||
                await normalOwnershipHoldForObservation(
                      state,
                      scope,
                      observation,
                    ) !=
                    null))) {
      // Only evidence for the exact current observation makes it unconfirmed.
      return _Status.unconfirmed;
    }
    if (cannotSend) return _Status.cannotSend;
    return serverProcessing ? _Status.serverProcessing : _Status.pending;
  }
}
