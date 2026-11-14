import 'auth/auth_commit_fence.dart' show AuthFenceWait;
import 'sharing/sharing_status.dart';
import 'upload/share_upload_service.dart';

/// One entry adapter to UPLOAD's D206 full-sync service. The service/factory owns
/// durable job identity and collection; this adapter has no crawler, timer,
/// outbox producer, old-job completion marker or manifest request of its own.
///
/// In particular no historical raw/journal row is relabelled to a new grant.
/// Re-consent delegates a new grant's full sync, which observes reports anew.
final class ConsentCatchup {
  const ConsentCatchup({required this.sharing, required this.uploads});
  final SharingStatusService sharing;
  final ShareUploadService uploads;

  Future<ShareUploadProgress?> startOrResume(
    ShareUploadScope expected, {
    required ShareUploadStartReason reason,
  }) async {
    if (!await sharing.isSharingActive()) {
      throw const AuthFenceWait('sharing_not_allowed');
    }
    // Expected scope is an identity, never permission: the actual service must
    // recheck its original local/server scope and owns the one durable job.
    return uploads.startOrResume(expected, reason: reason);
  }
}
