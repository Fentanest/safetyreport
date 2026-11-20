import 'package:sqflite/sqflite.dart';
import '../upload/share_upload_service.dart';
import 'normal_observation.dart';
import 'persistence.dart';
import 'source_queue.dart';
import 'ownership_pending.dart';

/// Local durable wake, including a crash before queue/head publication. Reads
/// only compact SQL aggregates; it neither loads raw bodies nor creates work.
Future<DateTime?> normalJournalNextDue({
  required DatabaseExecutor db,
  required ShareUploadScope scope,
  required Map<String, Object?> context,
  required DateTime now,
}) async {
  final tables = (await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('v3_client_state','v3_source_queue')",
  )).map((r) => r['name']).toSet();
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
  final journal = await db.rawQuery(
    '''SELECT MIN(${hasState ? "COALESCE(json_extract(r.value,'\$.next_retry_ms'),0)" : '0'}) due
    FROM source_journal j ${hasState ? 'LEFT JOIN v3_client_state r ON r.scope=? AND r.key=?||j.event_id' : ''}
    WHERE $normalJournalScope AND (j.personal_save_state='saved' OR (j.personal_save_state='pending' AND j.capture_trigger IN ('realtime','rebuild','sync','reparse')))
      AND j.blocked_reason IS NULL AND j.raw_event_json IS NOT NULL
      AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE newer.project_namespace=j.project_namespace
        AND newer.local_dataset_id=j.local_dataset_id AND newer.dataset_key=j.dataset_key
        AND newer.contributor_fingerprint=j.contributor_fingerprint AND newer.consent_grant_id=j.consent_grant_id
        AND newer.source_report_id=j.source_report_id AND newer.source_revision>j.source_revision)
      ${hasState ? 'AND NOT EXISTS(SELECT 1 FROM v3_client_state l WHERE l.scope=? AND l.key=?||j.event_id)' : ''}''',
    [
      if (hasState) ...[
        stateScope,
        'capture_retry:${normalObligationScope(scope)}:',
      ],
      ...normalJournalArgs(scope),
      if (hasState) ...[stateScope, 'capture_link:$queueScope:'],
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
  }
  final pendingMerge = await db.rawQuery(
    '''SELECT 1 FROM report_latest_staging s JOIN rebuild_jobs job ON job.run_id=s.run_id
    JOIN source_journal j ON j.event_id=s.event_id WHERE job.state IN ('completed','completed_with_gaps') AND $normalJournalScope
    AND j.personal_save_state='saved' AND j.blocked_reason IS NULL AND j.raw_event_json IS NOT NULL
    AND NOT EXISTS(SELECT 1 FROM report_latest l JOIN source_journal current ON current.event_id=l.event_id
      WHERE l.local_dataset_id=j.local_dataset_id AND l.source_report_id=j.source_report_id AND current.source_revision>=j.source_revision)
    AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE newer.local_dataset_id=j.local_dataset_id AND newer.source_report_id=j.source_report_id AND newer.source_revision>j.source_revision) LIMIT 1''',
    normalJournalArgs(scope),
  );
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
