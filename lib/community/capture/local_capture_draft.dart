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
///
/// 공유 쪽이 "정해졌는가"를 구분한다(D235):
/// - [LocalCaptureDraft.none]: 연동 안 함이 원 결정으로 정해졌다(로컬 선택 기록 없음,
///   폰에 최종 동의 근거 없음, 철회). 공유 재시도 의도를 지워도 된다.
/// - [LocalCaptureDraft.undetermined]: 정해지지 않았다(호출자가 이유를 갖고 개인만 돌리기로
///   한 실행 — [PersonalOnlyCapture], 로컬 선택 기록 읽기 실패). 개인 저장은 하되 공유 재시도 의도를
///   남긴다. 연동 여부를 추정하지 않는다(D225).
/// 동의 근거(origin) 자체를 읽지 못하면 지금처럼 가져오기 전에 오류로 멈춘다.
/// 저장 범위 검사가 공유를 멈춘 이유가 원 결정(원 근거의 철회·교체)인가(D235).
/// 소유 보류(`ownership_blocked`)·남은 연결값 모순(`context_mismatch`)은 보류다.
bool revocationSettlesSharing(LocalDraftRevoked error) =>
    error.reason == 'sharing_changed';

class LocalCaptureDraft {
  const LocalCaptureDraft.none({this.sharingStopReason})
    : scope = null,
      store = null,
      sharingSettled = true;
  const LocalCaptureDraft.undetermined({this.sharingStopReason})
    : scope = null,
      store = null,
      sharingSettled = false;
  const LocalCaptureDraft._(this.scope, this.store)
    : sharingStopReason = null,
      sharingSettled = true;
  final UploadScope? scope;
  final CommunityStore? store;
  final String? sharingStopReason;

  /// 공유 쪽이 원 결정으로 정해졌는가(알려진 grant로 관측을 만들거나, 연동 안 함).
  final bool sharingSettled;
  bool get hasKnownGrant => scope != null;

  static Future<LocalCaptureDraft> beforeFetch({
    required LocalCaptureJudge sharing,
    required CommunityStore? store,
    required String projectNamespace,
  }) async {
    // 호출자가 이유를 갖고 개인만으로 정한 실행: 연동 여부를 정하지 않는다(재시도 의도 보존).
    if (sharing case PersonalOnlyCapture(:final reason)) {
      return LocalCaptureDraft.undetermined(sharingStopReason: reason.code);
    }
    final bool mayQuery;
    try {
      mayQuery = await sharing.mayQueryServer();
    } catch (_) {
      // 로컬 선택 기록조차 읽지 못했다: 연동 안 함으로 추정하지 않는다(D235).
      return const LocalCaptureDraft.undetermined();
    }
    if (!mayQuery) return const LocalCaptureDraft.none();
    final origin = await sharing.readLocalCaptureOrigin(
      currentLocalDatasetId: store == null
          ? null
          : await store.localDatasetId(),
    );
    if (origin.kind == LocalCaptureOriginKind.none) {
      return const LocalCaptureDraft.none();
    }
    if (origin.kind == LocalCaptureOriginKind.unavailable || store == null) {
      // 동의 근거를 읽지 못했다: none으로 바꾸지 않고 가져오기 전에 오류로 멈춘다.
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
      // 원 근거가 철회·교체된 것만 원 결정(정해짐)이다. 소유 보류·남은 연결값 모순은
      // 공유만 멈춘 보류라 정해지지 않았다 — 개인 저장은 하고 공유 재시도 의도는 남긴다.
      return revocationSettlesSharing(error)
          ? LocalCaptureDraft.none(sharingStopReason: error.reason)
          : LocalCaptureDraft.undetermined(sharingStopReason: error.reason);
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
    final observation = NormalObservation.tryRead(rows.single);
    if (observation == null || observation.isCompact) return;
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
        journal: tx,
        scope: jobScope,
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
