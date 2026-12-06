import '../auth/fence_facts.dart';
import 'historical_upload_evidence.dart';
import 'package:sqflite/sqflite.dart';
import '../v3/normal_backlog.dart';
import '../v3/normal_observation.dart';
import 'share_full_sync_job.dart';
import 'share_upload_service.dart';

/// Local-only snapshot. No latest-run totals, HTTP, enqueue or bootstrap.
Future<ShareUploadProgress> readShareJobProgress({
  required DatabaseExecutor db,
  required ShareUploadScope scope,
  required Map<String, Object?> job,
}) async {
  final key = shareFullSyncKey(scope);
  final counts = (await db.rawQuery(
    '''SELECT COUNT(*) total,COALESCE(SUM(j.event_id IS NOT NULL),0) verified
    FROM meta cp LEFT JOIN source_journal j ON json_valid(cp.value)
      AND j.event_id=json_extract(CASE WHEN json_valid(cp.value) THEN cp.value ELSE '{}' END,'\$.journal_event_id')
      AND j.source_revision=json_extract(CASE WHEN json_valid(cp.value) THEN cp.value ELSE '{}' END,'\$.journal_revision')
      AND j.source_report_id=substr(cp.key,?) AND $normalJournalScope AND j.personal_save_state='saved'
    WHERE cp.key GLOB ?''',
    [
      '$key:collected:'.length + 1,
      ...normalJournalArgs(scope),
      '$key:collected:*',
    ],
  )).single;
  final n = counts['verified'] as int;
  final unknownCheckpoints = (counts['total'] as int) - n;
  final historicalUnknown = await unconfirmedHistoricalSources(db, scope);
  final historicalAndCheckpointUnknown = unknownCheckpoints + historicalUnknown;
  // Unknown checkpoint evidence stays visible and cannot create a success.
  // The share card reads server-processing evidence with the full active
  // connection context (connection_id, writer_epoch, policy_version). Use the
  // same context here, but only when it is this job's own scope; otherwise the
  // evidence stays absent and K is shown as waiting to send.
  final contextRows = await FenceFacts.contextRows(db);
  final active = contextRows.isEmpty ? null : contextRows.first;
  final contributor = normalContributor(scope.ownerId);
  final sameScope =
      active != null &&
      active['state'] == 'active' &&
      active['dataset_key'] == scope.datasetKey &&
      active['contributor_fingerprint'] == contributor &&
      active['consent_grant_id'] == scope.consentGrantId;
  final backlog = await readNormalUploadBacklog(
    db: db,
    namespace: scope.projectNamespace,
    local: scope.localDatasetId,
    context: sameScope
        ? Map<String, Object?>.from(active)
        : {
            'dataset_key': scope.datasetKey,
            'contributor_fingerprint': contributor,
            'consent_grant_id': scope.consentGrantId,
          },
    owner: scope.ownerId,
    collectedJobKey: key,
  );
  if (backlog.owed > n + historicalAndCheckpointUnknown) {
    throw const FormatException('share_progress_scope_conflict');
  }
  final k = backlog.owed - backlog.completed - backlog.cannotSend;
  if (backlog.owed > n) {
    throw const FormatException('share_progress_checkpoint_conflict');
  }
  final cannotSend = backlog.cannotSend;
  final unknown = historicalAndCheckpointUnknown + backlog.unconfirmed;
  final collected = job['collection_complete'] as bool;
  final ShareUploadPhase phase;
  if (unknown > 0) {
    phase = ShareUploadPhase.blocked;
  } else if (job['paused'] == true) {
    phase = ShareUploadPhase.paused;
  } else if (collected) {
    // A non-send obligation blocks completion instead of staying forever in
    // `confirming` with zero pending reports.
    phase = k == 0
        ? (cannotSend == 0 ? ShareUploadPhase.complete : ShareUploadPhase.blocked)
        : ShareUploadPhase.confirming;
  } else if (cannotSend > 0 && k == 0) {
    phase = ShareUploadPhase.blocked;
  } else {
    phase = ShareUploadPhase.values.byName(job['phase'] as String);
  }
  final wait = job['wait_reason'];
  return ShareUploadProgress(
    scope: scope,
    phase: phase,
    checkedReports: n,
    completedReports: backlog.completed,
    publishedReports: backlog.published,
    pendingReports: k,
    unconfirmedReports: unknown,
    serverProcessingReports: backlog.serverProcessing,
    cannotSendReports: cannotSend,
    collectionComplete: collected,
    updatedAt: DateTime.parse(job['updated_at'] as String),
    nextRetryAt: job['next_retry_ms'] is int
        ? DateTime.fromMillisecondsSinceEpoch(
            job['next_retry_ms'] as int,
            isUtc: true,
          )
        : null,
    waitReason: unknownCheckpoints > 0
        ? ShareUploadWaitReason.storageUnavailable
        : historicalUnknown + backlog.unconfirmed > 0
        ? ShareUploadWaitReason.historicalEvidenceUnconfirmed
        : wait is String
        ? ShareUploadWaitReason.values.byName(wait)
        : null,
  );
}
