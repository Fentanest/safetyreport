import '../../services/sync_engine.dart';
import '../../services/sync_operation_admission.dart';
import '../capture/local_capture_draft.dart';
import '../community_store.dart';
import '../sharing/first_share_confirmation.dart';
import '../sharing/sharing_status.dart';
import '../v3/persistence.dart' show V3WriteExecutor;
import 'persistent_share_upload_service.dart';
import 'share_full_sync_job.dart';
import 'share_job_progress.dart';
import 'share_upload_service.dart';

/// The ONE app construction point. Wiring supplies the actual common writers
/// and the existing controller's wake/timer. No success/no-op implementation,
/// static service holder, new crawler or platform scheduler is created here.
///
/// [jobWrite] is local job control (including a durable pause intent), never a
/// data-upload permit. [collectorWrite] must join the real personal collector's
/// short SQL transaction, check its original scope and perform no HTTP.
PersistentShareUploadService buildDefaultShareUploadService({
  required CommunityStore store,
  required SharingStatusService sharing,
  required String projectNamespace,
  required V3WriteExecutor jobWrite,
  required V3WriteExecutor collectorWrite,
  required Future<void> Function(ShareUploadScope, DateTime?)
  scheduleExistingWake,
  required void Function(Object, StackTrace) reportFailure,
  bool backgroundWorker = false,
  DateTime Function()? now,
}) {
  final jobs = ShareFullSyncJobs(
    db: store.db,
    write: jobWrite,
    now: now,
    verifyRecoveredStart: (scope, tx) =>
        FirstShareConfirmation.mayCreateJob(store, tx, scope),
  );
  Future<ShareUploadScope?> currentScope() async {
    final draft = await LocalCaptureDraft.beforeFetch(
      sharing: sharing,
      store: store,
      projectNamespace: projectNamespace,
    );
    final origin = draft.scope?.localOrigin;
    if (origin == null) return null;
    return ShareUploadScope(
      projectNamespace: projectNamespace,
      ownerId: origin.ownerId!,
      datasetKey: origin.datasetKey!,
      localDatasetId: origin.localDatasetId!,
      consentGrantId: origin.consentGrantId!,
    );
  }

  late final PersistentShareUploadService service;
  service = PersistentShareUploadService(
    jobs: jobs,
    sharing: sharing,
    currentScope: currentScope,
    progress: (scope, job) =>
        readShareJobProgress(db: store.db, scope: scope, job: job),
    scheduleExistingWake: scheduleExistingWake,
    reportFailure: reportFailure,
    collect: (attempt, shouldContinue) async {
      var missingRaw = false;
      Future<bool> step() async {
        if (!await shouldContinue()) return false;
        await collectorWrite((tx) async {
          await SyncOperationAdmission.checkOwnership(executor: tx);
          await jobs.heartbeatIn(tx, attempt);
        });
        return true;
      }

      final result = await SyncEngine.start(
        fullSync: true,
        preserveDataset: true,
        catchupKey: attempt.key,
        backgroundWorker: backgroundWorker,
        sharing: sharing,
        continueCollection: step,
        stopCollection: () => service.pausedLocally(attempt.scope),
        collectionSaved: (id, saved) async {
          if (!await shouldContinue()) throw const ShareJobStale();
          missingRaw = missingRaw || !saved.rawReady || saved.sharingPending;
          await collectorWrite((tx) async {
            await SyncOperationAdmission.checkOwnership(executor: tx);
            await jobs.checkedIn(tx, attempt, id);
          });
        },
      );
      final complete =
          !result.failed &&
          !result.cancelled &&
          !result.busy &&
          result.listComplete &&
          !missingRaw;
      return ShareCollectionOutcome(
        complete: complete,
        waitReason: result.busy
            ? ShareUploadWaitReason.otherSyncRunning
            : result.httpStatuses.contains(429)
            ? ShareUploadWaitReason.officialRateLimited
            : complete
            ? null
            : ShareUploadWaitReason.storageUnavailable,
        retryAfter: result.busy
            ? ShareFullSyncJobs.retryDelay
            : const Duration(minutes: 1),
      );
    },
  );
  return service;
}
