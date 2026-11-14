import '../../services/local_db_service.dart';
import '../../services/sync_operation_admission.dart';
import '../community_store.dart';
import '../sharing/sharing_status.dart';
import '../upload/share_upload_service.dart';
import '../v3/normal_observation.dart';
import '../v3/normal_personal_commit.dart';
import 'community_capture.dart';
import 'raw_capture_source.dart';

/// Per-response LOCAL provenance. None means private save only, not sharing
/// success. A known scope must be read BEFORE the government request starts.
class LocalCaptureDraft {
  const LocalCaptureDraft.none({this.sharingStopReason})
    : scope = null,
      store = null;
  const LocalCaptureDraft._(this.scope, this.store) : sharingStopReason = null;
  final UploadScope? scope;
  final CommunityStore? store;
  final String? sharingStopReason;
  bool get hasKnownGrant => scope != null;

  static Future<LocalCaptureDraft> beforeFetch({
    required SharingStatusService? sharing,
    required CommunityStore? store,
    required String projectNamespace,
  }) async {
    // Personal-only callers do not implicitly opt into data sharing. Shared
    // job/pump constructors require their assembled service separately.
    if (sharing == null) return const LocalCaptureDraft.none();
    if (!await sharing.mayQueryServer()) return const LocalCaptureDraft.none();
    final origin = await sharing.readLocalCaptureOrigin(
      currentLocalDatasetId: store == null
          ? null
          : await store.localDatasetId(),
    );
    if (origin.kind == LocalCaptureOriginKind.none) {
      return const LocalCaptureDraft.none();
    }
    if (origin.kind == LocalCaptureOriginKind.unavailable || store == null) {
      throw CaptureStoreUnavailable('local_capture_origin_unavailable');
    }
    try {
      final scope = await UploadScope.localDraft(
        projectNamespace: projectNamespace,
        store: store,
        sharing: sharing,
        origin: origin,
      );
      return LocalCaptureDraft._(scope, store);
    } on LocalDraftRevoked catch (error) {
      return LocalCaptureDraft.none(sharingStopReason: error.reason);
    } on UploadScopeChanged {
      throw CaptureStoreUnavailable('local_capture_scope_unavailable');
    }
  }

  Future<void> requirePersonalScope() async {
    if (scope != null &&
        await store!.localDatasetId() != scope!.localDatasetId) {
      throw const UploadScopeChanged();
    }
  }

  /// Recover a preceding same-source cut BEFORE its raw can be overwritten.
  /// Same exact validator as the detached normal bridge; no fresh server call.
  Future<void> recoverPrior(String id) async {
    final fixed = scope, s = store;
    if (fixed == null || s == null) return;
    final origin = fixed.localOrigin!;
    final jobScope = ShareUploadScope(
      projectNamespace: fixed.projectNamespace,
      ownerId: origin.ownerId!,
      datasetKey: origin.datasetKey!,
      localDatasetId: fixed.localDatasetId,
      consentGrantId: origin.consentGrantId!,
    );
    final rows = await s.db.rawQuery(
      '''SELECT $normalObservationColumns FROM source_journal j
      WHERE $normalJournalScope AND j.source_report_id=? AND j.personal_save_state='pending'
      AND j.capture_trigger IN ('realtime','rebuild','sync') AND j.blocked_reason IS NULL AND j.raw_event_json IS NOT NULL
      AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE newer.local_dataset_id=j.local_dataset_id
        AND newer.source_report_id=j.source_report_id AND newer.source_revision>j.source_revision)
      ORDER BY j.source_revision DESC LIMIT 1''',
      [...normalJournalArgs(jobScope), id],
    );
    if (rows.isEmpty) return;
    final observation = NormalObservation.fromRow(rows.single);
    final loaded = await loadStoredRawSnapshot(id);
    if (loaded.state != RawSnapshotState.ready ||
        loaded.snapshot == null ||
        (loaded.snapshot!['raw'] as Map)['sha256'] != observation.rawSha ||
        loaded.snapshot!['supplement_sha256'] != observation.supplementSha) {
      return;
    }
    final personal = await LocalDbService.db;
    await s.transaction((tx) async {
      await SyncOperationAdmission.checkOwnership(executor: tx);
      await fixed.validate(s, tx);
      if (!await matchesPersonalObservation(
        personal,
        observation,
        localDatasetId: fixed.localDatasetId,
        exactSave: true,
      )) {
        return;
      }
      await tx.rawUpdate(
        "UPDATE source_journal SET personal_save_state='saved' WHERE event_id=? AND source_revision=? AND personal_save_state='pending'",
        [observation.eventId, observation.revision],
      );
      await fixed.validate(s, tx);
    });
  }
}
