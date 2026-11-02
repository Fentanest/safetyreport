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
      await _current!.finish(outcome, tally);
    }
  }

  /// v3 진입 fence를 통과한 직후, 세션 발급·ingest 전에 호출한다.
  ///
  /// 고정된 [pinned] 로그인 identity가 지금도 같을 때만 P를 `checkpoint`로
  /// 닫고 keyed handle을 시작한다. 달라졌으면 아무것도 바꾸지 않고 false를
  /// 돌려준다(호출자는 `context_mismatch`로 중단하며 같은 실행을 새 K로
  /// 갈아 끼우지 않는다).
  Future<bool> enterKeyed({
    required String runId,
    required String snapshotOwner,
    required ({String owner, String loginEpoch}) pinned,
  }) async {
    if (_keyed || _preflight == null) return false;
    if (pinned.owner != snapshotOwner) return false;
    final live = await SecureStorageMigration.isDone()
        ? await CommunityAuthService.instance.workLogIdentity()
        : null;
    if (live == null ||
        live.owner != pinned.owner ||
        live.loginEpoch != pinned.loginEpoch) {
      return false;
    }
    await _preflight!.finish(WorkResult.checkpoint, const WorkCounts());
    _keyed = true;
    _current = await WorkLog.begin(
      WorkCategory.upload,
      WorkStage.upload,
      correlation: WorkLogCorrelation(
        runId: runId,
        owner: pinned.owner,
        loginEpoch: pinned.loginEpoch,
      ),
    );
    return true;
  }
}
