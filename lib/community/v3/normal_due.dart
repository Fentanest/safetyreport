import '../capture/rebuild_helpers.dart' show rebuildPublicationGate;

import 'package:sqflite/sqflite.dart';

import '../upload/share_upload_service.dart';
import '../../services/local_db_service.dart';
import 'capture_retry_policy.dart';
import 'normal_personal_commit.dart';
import 'normal_observation.dart';
import 'persistence.dart';
import 'source_queue.dart';
import 'ownership_pending.dart';

/// Older releases delivered the wire event without a journal witness. A link
/// is a closed-link candidate until the nine-fold evidence check records
/// `unlinked_evidence_checked`, independent of any control character in the
/// stored supplement. The write path revalidates the journal and settlement.
const normalClosedHashCandidates =
    '''
FROM source_journal j
JOIN v3_client_state l ON l.scope=? AND l.key=?||j.event_id
JOIN v3_source_queue q ON q.scope=? AND q.item_id=
  json_extract(CASE WHEN json_valid(l.value) THEN l.value END,'\$.queue_item_id')
LEFT JOIN v3_client_state h ON h.scope=l.scope AND h.key='head:'||j.source_report_id
LEFT JOIN v3_client_state w ON w.scope=l.scope AND w.key='observation:'||
  json_extract(CASE WHEN json_valid(h.value) THEN h.value END,'\$.event.event_id')
LEFT JOIN v3_client_state r ON r.scope=l.scope AND r.key=?||j.event_id
WHERE $normalJournalScope
AND j.personal_save_state='saved' AND j.blocked_reason IS NULL
AND q.source_id=j.source_report_id AND q.source_state='ready' AND q.delivery='delivered'
AND json_extract(CASE WHEN json_valid(l.value) THEN l.value END,'\$.unlinked_evidence_checked') IS NULL
AND json_extract(CASE WHEN json_valid(l.value) THEN l.value END,'\$.completion_key') IS NULL
AND json_extract(CASE WHEN json_valid(w.value) THEN w.value END,'\$.journal_event_id') IS NULL
AND json_extract(CASE WHEN json_valid(w.value) THEN w.value END,'\$.journal_revision') IS NULL
AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE
  newer.project_namespace=j.project_namespace AND newer.local_dataset_id=j.local_dataset_id
  AND newer.dataset_key=j.dataset_key AND newer.contributor_fingerprint=j.contributor_fingerprint
  AND newer.consent_grant_id=j.consent_grant_id AND newer.source_report_id=j.source_report_id
  AND newer.source_revision>j.source_revision)
''';

List<Object?> normalClosedHashArgs(
  String stateScope,
  String queueScope,
  ShareUploadScope scope,
) => [
  stateScope,
  'capture_link:$queueScope:',
  queueScope,
  'capture_retry:${normalObligationScope(scope)}:',
  ...normalJournalArgs(scope),
];

/// Local durable wake, including a crash before queue/head publication. Reads
/// only compact SQL aggregates; it neither loads raw bodies nor creates work.
Future<DateTime?> normalJournalNextDue({
  required DatabaseExecutor db,
  required ShareUploadScope scope,
  required Map<String, Object?> context,
  required DateTime now,
  bool recaptureBlocked = false,
}) async {
  final tables = (await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('v3_client_state','v3_source_queue','rebuild_jobs')",
  )).map((r) => r['name']).toSet();
  var effectiveRecaptureBlocked = recaptureBlocked;
  if (tables.contains('rebuild_jobs')) {
    try {
      final active = await db.rawQuery(
        "SELECT 1 FROM rebuild_jobs WHERE state NOT IN "
        "('completed','completed_with_gaps','abandoned') LIMIT 1",
      );
      if (active.isNotEmpty) effectiveRecaptureBlocked = true;
    } catch (_) {
      // An unreadable rebuild table cannot prove the rebuild is clear.
      effectiveRecaptureBlocked = true;
    }
  }
  final stateScope = v3StateScope(
    owner: scope.ownerId,
    dataset: scope.datasetKey,
    local: scope.localDatasetId,
  );
  final queueScope = v3NormalQueueScope(
    namespace: scope.projectNamespace,
    owner: scope.ownerId,
    local: scope.localDatasetId,
    context: context,
  );
  final hasState = tables.contains('v3_client_state');
  final hasQueue = tables.contains('v3_source_queue');
  // Permanent capture_retry reasons never wake the upload scheduler again.
  // Untried recapturable rows (including compact) are due now unless a
  // rebuild blocks recapture; blocked rows must never return a zero due.
  // An unverified `ineligible_current_status` row is only a guess from an
  // older build: it stays due until the current status is checked again.
  final unverified = hasState ? unverifiedIneligibleSql : '0';
  final permanentReasons = sqlStringList(permanentCaptureRetryReasons);
  final recapturableReasons = sqlStringList(recapturableCaptureRetryReasons);
  final blockedFlag = effectiveRecaptureBlocked ? 1 : 0;
  final blockedDue =
      now.millisecondsSinceEpoch + const Duration(minutes: 15).inMilliseconds;
  final dueExpression = hasState
      ? '''CASE WHEN json_valid(r.value) THEN
          CASE WHEN COALESCE(json_extract(r.value,'\$.reason'),'') IN ($recapturableReasons)
              OR $unverified THEN
            CASE
              WHEN (COALESCE(json_extract(r.value,'\$.recapture_attempts'),0)=0 OR $unverified) AND ?=0 THEN 0
              WHEN ?=1 THEN MAX(COALESCE(json_extract(r.value,'\$.next_retry_ms'),0), ?)
              ELSE COALESCE(json_extract(r.value,'\$.next_retry_ms'),0)
            END
          ELSE COALESCE(json_extract(r.value,'\$.next_retry_ms'),0)
          END
        ELSE 0 END'''
      : '0';
  // A capture link only hides a row when it is a settled completion or still
  // has a pending queue item. A delivered-but-unlinked link (the fold's closed
  // unlinked rows) must stay visible so its recapture can supersede it. Normal
  // completed rows have no retry reason, so the second branch never matches.
  final openLink = hasState
      ? '''AND (
        l.key IS NULL
        OR (
          json_valid(r.value)
          AND (json_extract(r.value,'\$.reason') IN ($recapturableReasons) OR $unverified)
          AND json_extract(CASE WHEN json_valid(l.value) THEN l.value END,'\$.completion_key') IS NULL
          ${hasQueue ? "AND NOT EXISTS(SELECT 1 FROM v3_source_queue ql WHERE ql.scope=? AND ql.item_id=json_extract(CASE WHEN json_valid(l.value) THEN l.value END,'\$.queue_item_id') AND ql.delivery='pending')" : ''}
        )
      )'''
      : '';
  final journal = await db.rawQuery(
    '''SELECT MIN($dueExpression) due
    FROM source_journal j ${hasState ? 'LEFT JOIN v3_client_state r ON r.scope=? AND r.key=?||j.event_id' : ''}
    ${hasState ? 'LEFT JOIN v3_client_state l ON l.scope=? AND l.key=?||j.event_id' : ''}
    WHERE $normalJournalScope AND (j.personal_save_state='saved' OR (j.personal_save_state='pending' AND j.capture_trigger IN ($recoverablePendingTriggersSql)))
      AND j.blocked_reason IS NULL AND j.raw_event_json IS NOT NULL
      AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE newer.project_namespace=j.project_namespace
        AND newer.local_dataset_id=j.local_dataset_id AND newer.dataset_key=j.dataset_key
        AND newer.contributor_fingerprint=j.contributor_fingerprint AND newer.consent_grant_id=j.consent_grant_id
        AND newer.source_report_id=j.source_report_id AND newer.source_revision>j.source_revision)
      $openLink
      ${hasState ? '''AND (
        COALESCE(json_valid(r.value),0) = 0
        OR COALESCE(json_extract(r.value,'\$.reason'),'') NOT IN ($permanentReasons)
        OR $unverified
      )''' : ''}''',
    [
      if (hasState) ...[blockedFlag, blockedFlag, blockedDue],
      if (hasState) ...[
        stateScope,
        'capture_retry:${normalObligationScope(scope)}:',
      ],
      if (hasState) ...[stateScope, 'capture_link:$queueScope:'],
      ...normalJournalArgs(scope),
      if (hasState && hasQueue) queueScope,
    ],
  );
  int? ms = journal.single['due'] as int?;
  if (tables.contains('v3_source_queue')) {
    final queued = await db.rawQuery(
      "SELECT MIN(COALESCE(q.next_retry_ms,0)) due FROM v3_source_queue q WHERE q.scope=? AND q.delivery='pending'"
      "${hasState ? v3OwnershipQueueFilter('q') : ''}",
      [
        queueScope,
        if (hasState) ...v3OwnershipQueueArgs(stateScope, queueScope),
      ],
    );
    final candidate = queued.single['due'] as int?;
    if (candidate != null && (ms == null || candidate < ms)) ms = candidate;
    if (hasState && (ms == null || ms > now.millisecondsSinceEpoch)) {
      final old =
          (await db.rawQuery(
                "SELECT MIN(COALESCE(json_extract(r.value,'\$.next_retry_ms'),0)) due "
                '$normalClosedHashCandidates',
                normalClosedHashArgs(stateScope, queueScope, scope),
              )).single['due']
              as int?;
      if (old != null && (ms == null || old < ms)) ms = old;
    }
  }
  final pendingMerge = await db.rawQuery(
    '''SELECT 1 FROM report_latest_staging s
    JOIN source_journal j ON j.event_id=s.event_id WHERE ${rebuildPublicationGate('s')} AND $normalJournalScope
    AND j.personal_save_state='saved' AND j.blocked_reason IS NULL AND j.raw_event_json IS NOT NULL
    AND NOT EXISTS(SELECT 1 FROM report_latest l JOIN source_journal current ON current.event_id=l.event_id
      WHERE l.local_dataset_id=j.local_dataset_id AND l.source_report_id=j.source_report_id AND current.source_revision>=j.source_revision)
    AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE newer.local_dataset_id=j.local_dataset_id AND newer.source_report_id=j.source_report_id AND newer.source_revision>j.source_revision) LIMIT 1''',
    normalJournalArgs(scope),
  );
  if (hasState && (ms == null || ms > now.millisecondsSinceEpoch)) {
    final recovery = await normalSupersededWork(db, scope, context, stateScope);
    final state = SqlV3State.readOnly(db, stateScope);
    for (final row in recovery) {
      final id = row['adoption_head_id'];
      if (id is String) {
        final sourceId = row['source_report_id'] as String;
        final latest = await readNormalObservation(db, scope, sourceId);
        final revision = row['adoption_head_revision'];
        if (latest == null ||
            latest.eventId != row['event_id'] ||
            revision is! int ||
            (await state.read('rev:$sourceId'))?['max'] != revision ||
            await readNormalAdoption(
                  state,
                  normalAdoptionKey(
                    normalObligationScope(scope),
                    latest.eventId,
                  ),
                  latest,
                  headId: id,
                  headRevision: revision,
                  requiredBinding: context,
                  savedLineage: (id, rev) => matchesNormalJournalLineage(
                    db,
                    scope,
                    latest,
                    id,
                    revision: rev,
                    requireSavedOrigin: true,
                    requiredBinding: context,
                  ),
                  matchesPersonal: () async =>
                      await normalRecoveryOwnershipAllows(db, scope, latest) &&
                      await matchesPersonalObservation(
                        await LocalDbService.db,
                        latest,
                        journal: db,
                        scope: scope,
                      ),
                ) ==
                null) {
          continue;
        }
      }
      final due = row['due'] as int;
      if (ms == null || due < ms) ms = due;
      break;
    }
  }
  if (pendingMerge.isNotEmpty) ms = now.millisecondsSinceEpoch;
  if (ms == null) return null;
  if (hasState) {
    final retry = (await SqlV3State.readOnly(
      db,
      stateScope,
    ).read('retry'))?['after_ms'];
    if (retry is int && retry > ms) ms = retry;
  }
  if (ms < now.millisecondsSinceEpoch) ms = now.millisecondsSinceEpoch;
  return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
}

/// Look up only the latest saved journal for heads with a recoverable ACK.
Future<List<Map<String, Object?>>> normalSupersededWork(
  DatabaseExecutor db,
  ShareUploadScope scope,
  Map<String, Object?> context,
  String stateScope, {
  int? dueBy,
}) async {
  final obligation = normalObligationScope(scope);
  return db.rawQuery(
    '''WITH closed AS MATERIALIZED (
      SELECT scope,substr(t.key,10) wire_id,
        json_extract(t.value,'\$.event.source_report_id') source_id
      FROM v3_client_state t
      WHERE t.scope=? AND t.key>='tracking:' AND t.key<'tracking;'
        AND json_valid(t.value) AND (
          json_extract(t.value,'\$.disposition')='serverSuperseded' OR (
            json_extract(t.value,'\$.ack.results[0].status')='superseded'
            AND json_extract(t.value,'\$.ack.results[0].receipt_id') IS NULL))
      UNION ALL
      SELECT q.scope,substr(q.key,13),json_extract(q.value,'\$.source_report_id')
      FROM v3_client_state q
      WHERE q.scope=? AND q.key>='quarantined:' AND q.key<'quarantined;'
        AND json_valid(q.value) AND json_extract(q.value,'\$.reason')='ack_batch_mismatch'
        AND NOT EXISTS (SELECT 1 FROM v3_client_state t
          WHERE t.scope=q.scope AND t.key='tracking:'||substr(q.key,13))
    ), recovery AS (
      SELECT j.source_report_id,j.event_id,
        CASE WHEN a.key IS NOT NULL THEN c.wire_id END adoption_head_id,
        CASE WHEN a.key IS NOT NULL THEN json_extract(h.value,'\$.revision') END adoption_head_revision,
        COALESCE(json_extract(w.value,'\$.ms'),0) last_wait,
        MAX(COALESCE(json_extract(w.value,'\$.ms'),0),
            COALESCE(json_extract(r.value,'\$.ms'),0),
            COALESCE(json_extract(d.value,'\$.ms'),0),
            COALESCE(json_extract(retry.value,'\$.after_ms'),0)) AS due
      FROM closed c
      CROSS JOIN v3_client_state h ON h.scope=c.scope AND h.key='head:'||c.source_id
      JOIN source_journal j ON j.source_report_id=c.source_id
      LEFT JOIN v3_client_state a ON a.scope=h.scope AND a.key=?||j.event_id
      LEFT JOIN v3_client_state w ON w.scope=h.scope AND w.key=?||j.event_id
      LEFT JOIN v3_client_state r ON r.scope=h.scope AND r.key=?
      LEFT JOIN v3_client_state retry ON retry.scope=h.scope AND retry.key='retry'
      LEFT JOIN v3_client_state d ON d.scope=h.scope AND d.key='receipt_due:'||
        json_extract(a.value,'\$.receipt.event_id')
      WHERE json_valid(h.value) AND json_extract(h.value,'\$.event.event_id')=c.wire_id
        AND ($normalJournalScope) AND j.connection_id=? AND j.writer_epoch=?
        AND j.personal_save_state='saved' AND j.blocked_reason IS NULL
        AND j.raw_event_json IS NOT NULL
        AND json_extract(h.value,'\$.event.expected_state_token') IS NULL
        AND (a.key IS NULL OR json_extract(a.value,'\$.receipt.state')='parse_pending')
        AND NOT EXISTS(SELECT 1 FROM source_journal newer
          WHERE newer.project_namespace=j.project_namespace
          AND newer.local_dataset_id=j.local_dataset_id AND newer.dataset_key=j.dataset_key
          AND newer.contributor_fingerprint=j.contributor_fingerprint
          AND newer.consent_grant_id=j.consent_grant_id
          AND newer.source_report_id=j.source_report_id AND newer.source_revision>j.source_revision)
    )
    SELECT source_report_id,event_id,due,adoption_head_id,adoption_head_revision FROM recovery
    ${dueBy == null ? '' : 'WHERE due<=?'} ORDER BY due,last_wait,event_id LIMIT 20''',
    [
      stateScope,
      stateScope,
      'superseded_adopted:$obligation:',
      'superseded_probe_wait:$obligation:',
      'superseded_probe_wait:$obligation:route',
      ...normalJournalArgs(scope),
      context['connection_id'],
      context['writer_epoch'],
      ?dueBy,
    ],
  );
}
