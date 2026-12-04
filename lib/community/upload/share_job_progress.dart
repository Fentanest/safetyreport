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
  final backlog = await readNormalUploadBacklog(
    db: db,
    namespace: scope.projectNamespace,
    local: scope.localDatasetId,
    context: {
      'dataset_key': scope.datasetKey,
      'contributor_fingerprint': normalContributor(scope.ownerId),
      'consent_grant_id': scope.consentGrantId,
    },
    owner: scope.ownerId,
    collectedJobKey: key,
  );
  if (backlog.owed > n + historicalAndCheckpointUnknown) {
    throw const FormatException('share_progress_scope_conflict');
  }
  final k = backlog.owed - backlog.completed;
  if (backlog.owed > n) {
    throw const FormatException('share_progress_checkpoint_conflict');
  }
  final unknown = historicalAndCheckpointUnknown + backlog.unconfirmed;
  final collected = job['collection_complete'] as bool;
  final phase = unknown > 0
      ? ShareUploadPhase.blocked
      : job['paused'] == true
      ? ShareUploadPhase.paused
      : collected
      ? (k == 0 ? ShareUploadPhase.complete : ShareUploadPhase.confirming)
      : ShareUploadPhase.values.byName(job['phase'] as String);
  final wait = job['wait_reason'];
  return ShareUploadProgress(
    scope: scope,
    phase: phase,
    checkedReports: n,
    completedReports: backlog.completed,
    pendingReports: k,
    unconfirmedReports: unknown,
    serverProcessingReports: backlog.serverProcessing,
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
