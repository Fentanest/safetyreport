// M4c: 업로드 1회 실행의 work_log handle을 둘로 나눠 관리한다.
//
//  - preflight handle P: lease 획득 직후 correlation 없이 시작한다. gate·lane
//    판정·snapshot 확정 중의 모든 조기 종료는 이 handle 하나를 실행 결과로
//    닫는다(상관 증거 없음 = unknown).
//  - keyed handle K: v3 진입 fence를 통과한 뒤, 세션 발급·ingest 전에 시작한다.
//    correlation_run_id는 uploader가 고정한 `UploadRunSnapshot.runId` 하나다.
//    이때 P는 `checkpoint`(counts 0)로 닫는다 — 준비 경계 기록일 뿐
//    업로드 완료나 진전이 아니며 K의 counts·duration에 합산하지 않는다.
//
// 각 handle은 정확히 한 번 finish한다. 업로드 성패는 이 logger의 성패와
// 무관하다(logger 실패는 WorkLog가 marker와 inert handle로 격리).
import '../../services/community_auth_service.dart';
import '../../services/secure_storage_migration.dart';
import '../../services/work_log.dart';

class UploadWorkLog {
  UploadWorkLog();

  WorkLogRun? _preflight;
  WorkLogRun? _current;
  bool _keyed = false;

  /// 테스트가 관측하는 상태.
  bool get keyedStarted => _keyed;
  WorkLogRun? get currentHandle => _current;

  /// lease 획득 뒤 호출한다. action이 끝나면(정상·예외) 그 시점에 열려 있는
  /// handle(P 또는 K)을 `result`/`counts`로 한 번 닫는다.
  Future<T> run<T>(
    Future<T> Function() action, {
    required WorkResult Function(T) result,
    required WorkCounts Function(T) counts,
  }) async {
    _preflight = await WorkLog.begin(WorkCategory.upload, WorkStage.upload);
    _current = _preflight;
    var outcome = WorkResult.failed;
    var tally = const WorkCounts(failed: 1);
    try {
      final value = await action();
      outcome = result(value);
      tally = counts(value);
      return value;
    } finally {
      await WorkLog.duringDelivery(() => _current!.finish(outcome, tally));
    }
  }

  /// v3 진입 fence를 통과한 직후, 세션 발급·ingest 전에 호출한다.
  ///
  /// 고정된 [pinned] 로그인 identity와 [stillValid](snapshot 범위·lease)가
  /// 지금도 같을 때만 P를 `checkpoint`로 닫고 keyed handle을 시작한다. 비동기
  /// 경계(checkpoint finish, native begin)를 지날 때마다 다시 확인하며, 하나라도
  /// 달라졌으면 **일반 logger 장애와 구분해** false를 돌려준다(호출자는
  /// `context_mismatch`로 중단하고 같은 실행을 새 K로 갈아 끼우지 않는다).
  /// 닫힌 preflight는 고치지 않고 자동으로 다시 begin하지도 않는다.
  ///
  /// native begin 자체가 실패/응답 소실이면(identity·scope는 그대로) inert
  /// handle로 계속한다 — logger 실패는 업로드 결과를 바꾸지 않는다(MW5/R9).
  Future<bool> enterKeyed({
    required String runId,
    required String snapshotOwner,
    required ({String owner, String loginEpoch}) pinned,
    required Future<bool> Function() stillValid,
  }) async {
    if (_keyed || _preflight == null) return false;
    if (pinned.owner != snapshotOwner) return false;
    Future<bool> holds() async {
      final live = await SecureStorageMigration.isDone()
          ? await CommunityAuthService.instance.workLogIdentity()
          : null;
      if (live == null ||
          live.owner != pinned.owner ||
          live.loginEpoch != pinned.loginEpoch) {
        return false;
      }
      return stillValid();
    }

    if (!await holds()) return false; // 1: checkpoint 전
    await _preflight!.finish(WorkResult.checkpoint, const WorkCounts());
    // 2: checkpoint finish(native)와 진단 wake를 기다리는 동안 바뀌었을 수 있다.
    if (!await holds()) return false;
    final keyed = await WorkLog.begin(
      WorkCategory.upload,
      WorkStage.upload,
      correlation: WorkLogCorrelation(
        runId: runId,
        owner: pinned.owner,
        loginEpoch: pinned.loginEpoch,
      ),
    );
    // 3: native begin을 기다리는 동안 바뀌었으면, 이미 받아들여진 keyed
    // handle은 deferred로 한 번 닫고 중단한다. begin이 identity 불일치로
    // inert가 된 경우도 장애가 아니라 불일치로 본다.
    if (!await holds()) {
      await keyed.finish(WorkResult.deferred, const WorkCounts());
      return false;
    }
    _keyed = true;
    _current = keyed;
    return true;
  }
}
