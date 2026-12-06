/// Public boundary for the sharing flow. This file performs no I/O, supplies no
/// default implementation, and grants no authority to upload.
///
/// The implementation must recheck SharingStatusService and the current server
/// consent/binding before production, execution and resumption. A caller's
/// scope is an expected identity, never proof of consent or ownership.
library;

/// Stable identity of one consent's full-collection job. Connection, writer
/// epoch and authentication session are resolved by the implementation; their
/// refresh must not create another full-collection job for this grant.
class ShareUploadScope {
  ShareUploadScope({
    required this.projectNamespace,
    required this.ownerId,
    required this.datasetKey,
    required this.localDatasetId,
    required this.consentGrantId,
  }) {
    if ([
      projectNamespace,
      ownerId,
      datasetKey,
      localDatasetId,
      consentGrantId,
    ].any((value) => value.isEmpty || value.trim() != value)) {
      // Do not include an identity value in an error that may be logged.
      throw ArgumentError('share_upload_scope_invalid');
    }
  }

  final String projectNamespace;

  /// Shared-service account identity, not the Kakao member number in phone DB.
  final String ownerId;
  final String datasetKey;
  final String localDatasetId;
  final String consentGrantId;

  @override
  bool operator ==(Object other) =>
      other is ShareUploadScope &&
      projectNamespace == other.projectNamespace &&
      ownerId == other.ownerId &&
      datasetKey == other.datasetKey &&
      localDatasetId == other.localDatasetId &&
      consentGrantId == other.consentGrantId;

  @override
  int get hashCode => Object.hash(
    projectNamespace,
    ownerId,
    datasetKey,
    localDatasetId,
    consentGrantId,
  );
}

enum ShareUploadStartReason {
  /// Final consent and expected dataset are known. Creates one job if absent.
  consentGranted,

  /// The existing-consent recovery notice was explicitly confirmed. Creates the
  /// missing original job, without deleting consent or requesting it again.
  existingConsentRecoveryConfirmed,

  /// A stored user confirmation and its exact active writer were verified.
  recoverConfirmedStart,

  /// D200: valid existing consent, this update's raw-JSON migration once.
  /// Uses the same durable namespace/owner/dataset/local/grant job key; app
  /// resume or a later build does not create another job for the same scope.
  existingConsentAfterUpdate,

  /// Explicit user continuation, including a job paused by the user.
  resume,

  /// Foreground/worker recovery: only an existing, unfinished, unpaused job.
  /// Does not create a job merely because an existing user updated the app.
  recoverPending,
}

enum ShareUploadPhase {
  queued,
  collecting,
  paused,
  waiting,
  confirming,
  complete,
  blocked,
}

/// Flow owns the user-facing wording. These are states, not server messages.
enum ShareUploadWaitReason {
  sharingNotSelected,
  connectionRequired,
  authenticationRequired,
  consentRequired,
  scopeChanged,
  otherSyncRunning,
  officialRateLimited,
  networkUnavailable,
  storageUnavailable,

  /// 멈췄다는 사실만 알고 원인을 원천 값에서 특정하지 못했다. 저장소·네트워크·
  /// 로그인 가운데 하나로 추정해 채우지 않는다.
  causeUnknown,

  /// 서버가 필요한 최소 앱 버전을 올렸다. 앱을 업데이트해야 풀린다.
  updateRequired,
  historicalEvidenceUnconfirmed,
  userPaused,
}

/// Durable, source-based snapshot for this job, not the latest HTTP run totals.
/// A failed/unknown read must throw; it must not return zero counters.
class ShareUploadProgress {
  ShareUploadProgress({
    required this.scope,
    required this.phase,
    required this.checkedReports,
    required this.completedReports,
    required this.pendingReports,
    required this.collectionComplete,
    this.publishedReports = 0,
    required DateTime updatedAt,
    this.waitReason,
    this.unconfirmedReports = 0,
    this.serverProcessingReports = 0,
    this.cannotSendReports = 0,
    DateTime? nextRetryAt,
  }) : updatedAt = updatedAt.toUtc(),
       nextRetryAt = nextRetryAt?.toUtc() {
    if (unconfirmedReports < 0 ||
        serverProcessingReports < 0 ||
        cannotSendReports < 0 ||
        serverProcessingReports > pendingReports ||
        checkedReports < 0 ||
        completedReports < 0 ||
        pendingReports < 0 ||
        completedReports + pendingReports + cannotSendReports > checkedReports ||
        (phase == ShareUploadPhase.complete &&
            (!collectionComplete ||
                pendingReports != 0 ||
                unconfirmedReports != 0 ||
                cannotSendReports != 0))) {
      throw ArgumentError('share_upload_progress_invalid');
    }
  }

  final ShareUploadScope scope;
  final ShareUploadPhase phase;

  /// N: distinct reports whose personal save was confirmed for this job.
  final int checkedReports;

  /// M: latest shared observations with matching scope/content and a validated,
  /// attested terminal receipt (published or not_public). An ACK alone is not M.
  /// A still-valid receipt for the same grant/latest observation may be referenced
  /// across a connection change, preserving its original binding and revision.
  /// Never search old equal hashes past a newer observation (A -> B -> A).
  final int completedReports;

  /// 완료 보고 중 서버가 지도에 공개(published)로 확정한 건수. 나머지는 백업 전용.
  final int publishedReports;

  /// K: distinct owed sources without that receipt, including unsent, receipt
  /// waiting and action-required sources. Those groups are not added twice.
  /// Reports ineligible for sharing can belong to N without belonging to M/K.
  final int pendingReports;

  /// Persisted checkpoint/source evidence could not be attributed or verified.
  /// Kept outside N/M/K: it blocks completion without inventing a saved report.
  final int unconfirmedReports;

  /// Part of K whose upload the server already accepted and is still
  /// processing (same scope receipt evidence as the share card). 0 when unknown.
  final int serverProcessingReports;

  /// Reports that can no longer be sent (D540). They are not part of K, are
  /// never reported as waiting to send, and are shown as needing a check.
  final int cannotSendReports;

  /// Collection can finish while K remains. It must not imply job completion.
  final bool collectionComplete;
  final ShareUploadWaitReason? waitReason;
  final DateTime? nextRetryAt;

  /// Last durable progress update; a read must not invent a new progress time.
  final DateTime updatedAt;
  bool get isComplete => phase == ShareUploadPhase.complete;
}

abstract interface class ShareUploadService {
  /// Persist the job/continuation before accepting execution, then return its
  /// snapshot without waiting for the full collection (which can take hours).
  ///
  /// A missing job needs a confirmed start or the approved update migration.
  /// resume/recoverPending return null when no job exists; a completed job is
  /// returned unchanged. recoverPending leaves a user-paused job paused.
  /// Single SyncOperationAdmission and scope fences remain implementation duties.
  Future<ShareUploadProgress?> startOrResume(
    ShareUploadScope scope, {
    required ShareUploadStartReason reason,
  });

  /// Read-only, local only: no HTTP, queue production, worker scheduling or
  /// native bootstrap. Null means no job, not a failed/unknown progress read.
  Future<ShareUploadProgress?> readProgress(ShareUploadScope scope);

  /// Pause this job's collection only. Do not stop an unrelated sync, revoke
  /// consent, delete shared data, or erase an upload/retry obligation. Ordinary
  /// delivery of already saved observations may continue while collection rests.
  Future<ShareUploadProgress?> pause(ShareUploadScope scope);
}
