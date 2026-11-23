import 'manifest_result.dart';
import 'auth/auth_commit_fence.dart' show AuthFenceWait;
import 'diagnostics/runtime_diagnostics.dart';
import '../services/sync_operation_admission.dart';
import 'dart:async';

import 'gate/community_account_client.dart';
import 'upload/community_uploader.dart';

/// T6(모바일 데이터 경로) 연결 자리 (`contracts/community-ingest/interfaces.md`).
///
/// T6 병합 전까지는 기본값(아래)이 쓰인다. T6 는 같은 이름·시그니처의 실제 구현으로
/// 이 필드를 채우거나(Opus 통합) 이 파일을 실제 모듈로 교체한다.
/// 자세한 요청은 `.agent-runs/T5/REQUESTS.md`.
class CommunityUploadHooks {
  CommunityUploadHooks._();

  /// `community-ingest/manifest` 전 페이지로 `server_completed` 교체 + `meta.manifest_scope` 기록.
  /// false 면 수집·초기화를 시작하지 않는다.
  /// T6 미병합 기본값: 연결이 없으므로 교체할 manifest 가 없어 `true`(게이트·연결 등록 흐름 차단 안 함).
  static Future<bool> Function()? refreshServerCompleted;

  /// 다시 불러오기는 실패 원인을 잃지 않는다. bool 훅은 기존 동기화 호환용이다.
  static Future<ManifestResult> Function()? refreshManifestResult;
  static Future<ManifestResult> Function()? rebuildGateCheck;

  static Future<ManifestResult> checkManifest() async =>
      await refreshManifestResult?.call() ??
      const ManifestResult(ManifestStatus.noContext);

  /// T6 `registerBackgroundJobs()` — 자정·주기 업로드 작업 등록.
  static Future<void> Function()? registerBackgroundJobs;

  /// Client·데모 전환 때 자정·주기 작업 해제.
  static Future<void> Function()? cancelBackgroundJobs;

  /// 수집(capture) 직후 실시간 업로드 깨우기(앱 isolate 의 업로드 제어기). 백그라운드 isolate 에서는 비어 있다.
  static void Function(String trigger)? wakeUpload;

  /// Normal same-isolate pump; real process-local collector participation only.
  /// CONTROL wiring installs the controller's typed entry (no status holder).
  static void Function(String trigger, {SyncSqlParticipation? participation})?
  wakeParticipatingUpload;

  /// Local-only construction of a pump in THIS collector isolate. No server
  /// check/HTTP/native bootstrap is awaited under the personal admission.
  static Future<void> Function()? prepareCollectionUploadPump;

  /// 새 동기화 전에 이전 공유 자료를 실제로 전송하고 남은 건수를 확인한다.
  static Future<({UploadRunResult run, int remaining})> Function()?
  uploadBeforeSync;

  /// T6 `catchUp(reason)` — resume·시작 시 보충 실행.
  static Future<void> Function(String reason)? catchUp;

  /// fine_estimate(observation-v5(fine_estimate 추가)) 기존 신고 다시 보내기 — 크롤링 없이 로컬 DB 로 한 번만
  /// (community/capture/fine_estimate_resend.dart). T6 미병합 기본값: null(no-op) — 연결이
  /// 없을 때는 보낼 게 없다.
  static Future<void> Function()? resendFineEstimate;

  /// Intentional "no resend in this configuration" marker. Assign this instead
  /// of leaving [resendFineEstimate] null: null always means unwired and
  /// [resendFineEstimateNow] throws. (Client mode never calls resend; if a
  /// future configuration must express "none", it assigns this explicitly.)
  static Future<void> resendFineEstimateNone() async {}

  /// T6 `onContributionsDeleted()` — 공유 자료 삭제 성공 뒤 확정된 표시 적용. 남은 표시가 없으면 true(Sol 4차 1).
  static Future<bool> Function()? onContributionsDeleted;

  /// 중앙 삭제 요청 **전** 로컬 삭제 대기 표시(community.db). 실패하면 중앙 삭제를 요청하지 않는다(Sol 2차 H-03a).
  static Future<String> Function()? beginDeletion;

  /// 중앙 삭제가 확실히 실패했을 때 그 표시 하나를 지운다.
  static Future<void> Function(String id)? cancelDeletion;

  /// 중앙 삭제 성공 뒤 모든 표시를 확정·적용한다.
  static Future<void> Function()? confirmDeletion;

  /// 공유 자료 삭제 요청 순서(PC 라우트와 같음): prepared 표시 → 중앙 삭제 → 성공이면 확정·적용.
  /// 반환: 'not_started'(표시를 못 써 중앙 요청 안 함), 'done', 'local_pending'(중앙 삭제됨, 로컬 적용은 다음 업로드 때),
  /// 'unconfirmed'(응답 불명 — 표시 유지·업로드 차단, 다시 요청 필요. 삭제는 여러 번 요청해도 안전 — Sol 3차 H-03d).
  /// 중앙이 확실히 거절(4xx)하면 이 표시만 지우고 예외를 올린다.
  // 공식 계정 변경에서도 같은 영속 삭제 fence를 사용한다.
  static Future<String> requestDeletion(
    Future<void> Function() central, {
    bool Function(Object error)? isDefinitiveRefusal,
    AccountChangeGuard? guard,
  }) async {
    final begin = beginDeletion;
    String id;
    try {
      if (begin == null) return 'not_started';
      await guard?.check();
      id = await begin();
      await guard?.check();
    } on AccountChangeFailure {
      rethrow;
    } catch (_) {
      return 'not_started';
    }
    try {
      await guard?.check();
      await central();
      await guard?.check();
    } on AccountChangeFailure {
      rethrow;
    } catch (e) {
      if ((isDefinitiveRefusal ?? _definitiveRefusal)(e)) {
        try {
          await guard?.check();
          await cancelDeletion?.call(id);
        } catch (_) {} // 지우지 못하면 업로드가 막힌 채 남는다(fail-closed)
        rethrow;
      }
      return 'unconfirmed';
    }
    try {
      final confirm = confirmDeletion;
      if (confirm == null) return 'local_pending';
      await guard?.check();
      await confirm();
      await guard?.check();
      return 'done';
    } on AccountChangeFailure {
      rethrow;
    } catch (_) {
      return 'local_pending';
    }
  }

  /// 중앙이 처리하지 않았음이 확실한 거절: HTTP 4xx. 네트워크·타임아웃·5xx·그 밖 예외는 '불명'.
  static bool _definitiveRefusal(Object e) {
    if (e is! CommunityAccountError) return false;
    final status = e.httpStatus;
    return status != null && status >= 400 && status < 500;
  }

  static Future<bool> refreshServerCompletedNow() async {
    final fn = refreshServerCompleted;
    if (fn == null) return true;
    try {
      return await fn();
    } catch (_) {
      return false;
    }
  }

  static Future<void> registerBackgroundJobsNow() async {
    final fn = registerBackgroundJobs;
    if (fn == null) return;
    try {
      await fn();
    } catch (_) {}
  }

  static Future<void> cancelBackgroundJobsNow() async {
    final fn = cancelBackgroundJobs;
    if (fn == null) return;
    try {
      await fn();
    } catch (_) {}
  }

  static void wakeUploadNow([String trigger = 'realtime']) {
    wakeCollectionUpload(trigger: trigger);
  }

  static void wakeCollectionUpload({
    String trigger = 'realtime',
    SyncSqlParticipation? participation,
  }) {
    final normal = wakeParticipatingUpload;
    if (normal != null) {
      normal(trigger, participation: participation);
      return;
    }
    // A missing participant-aware pump cannot grant an old generic wake the
    // opaque SQL capability. The journal remains durable for later recovery.
    if (participation != null) return;
    try {
      wakeUpload?.call(trigger);
    } catch (_) {}
  }

  static Future<void> catchUpNow(String reason) async {
    final fn = catchUp;
    if (fn == null) return;
    try {
      await fn(reason);
    } catch (_) {}
  }

  static Future<void> resendFineEstimateNow() async {
    final fn = resendFineEstimate;
    if (fn == null) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.backgroundCheck,
        RuntimeDiagStage.error,
        code: 'bootstrap_unavailable',
        method: 'resend_fine_estimate',
      );
      // Unwired resend must surface: a missing callback is a wiring bug, not
      // a successful no-op. Intentional "none" assigns [resendFineEstimateNone].
      throw StateError('resend_fine_estimate_unwired');
    }
    try {
      await fn();
    } catch (error) {
      // This optional sharing follow-up must not undo a private edit. Its
      // failure is still observable; unavailable is never called unselected.
      const missing = {
        'sharing_status_unavailable',
        'local_capture_origin_unavailable',
      };
      final unverified =
          (error is AuthFenceWait && missing.contains(error.code)) ||
          (error is StateError && missing.contains(error.message));
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.backgroundCheck,
        RuntimeDiagStage.error,
        code: unverified ? 'preparation_unverified' : 'unavailable',
        method: 'resend_fine_estimate',
        error: error,
      );
    }
  }

  /// 로컬 차단까지 끝나 남은 표시가 없으면 true. 적용 실패·표시 남음이면 false —
  /// 영속 표시 때문에 업로드·reshare 는 계속 막힌다(H-03, Sol 4차 1).
  static Future<bool> contributionsDeletedNow() async {
    final fn = onContributionsDeleted;
    if (fn == null) return false;
    try {
      return await fn();
    } catch (_) {
      return false;
    }
  }
}

/// 삭제 요청 결과 → 설정 카드 문구. [cleaned] 는 중앙 삭제('done'·'local_pending') 뒤 다시 시도한 로컬 정리가
/// 끝났는지(`handleContributionsDeleted`) — 'local_pending' 이어도 재시도가 끝났으면 성공 문구다.
String deletionOutcomeMessage(String outcome, {bool cleaned = true}) {
  switch (outcome) {
    case 'not_started':
      return '이 휴대폰에 기록하지 못해 삭제를 요청하지 않았어요. 잠시 뒤 다시 시도해 주세요.';
    case 'unconfirmed':
      return '삭제 요청 결과를 확인하지 못했어요. 확인될 때까지 공유를 멈췄어요. 네트워크를 확인한 뒤 다시 요청해 주세요.';
  }
  if (!cleaned) {
    return '서버에서는 삭제했지만 이 휴대폰에 남은 공유 대기 자료를 정리하지 못했어요. 정리될 때까지 공유를 멈췄어요. '
        '삭제 요청을 다시 눌러 주세요(여러 번 눌러도 괜찮아요).';
  }
  return '공유한 자료 삭제를 요청했어요. 다음에 연결을 확인할 때 새 연결을 등록해요.';
}
