import 'official_ios_failure.dart';
import 'package:flutter/foundation.dart'
    show Listenable, ValueListenable, ValueNotifier, visibleForTesting;
import '../community/sharing/sharing_status.dart';
import '../community/auth/auth_commit_fence.dart' show AuthFenceWait;
import '../community/diagnostics/runtime_diagnostics.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;
import 'file_storage.dart' show DatabaseStorageBusy;
import 'db_failure.dart';
import '../community/capture/local_capture_draft.dart';
import 'server_error_message.dart';
import 'dart:async';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../community/capture/capture_retry_store.dart';
import '../community/capture/community_capture.dart';
import 'app_prefs_keys.dart';
import 'db_optimize.dart';
import 'db_optimize_state.dart';
import 'duplicate_projection_service.dart';
import 'local_db_service.dart';
import 'maintenance_service.dart';
import 'official_api_error.dart';
import 'network_request_exception.dart';
import 'standalone_api_service.dart';
import 'standalone_auth_service.dart';
import 'standalone_pending_queue_store.dart';
import 'sync_engine.dart';
import 'work_log.dart';
import 'prefs_inbox.dart';
import 'sync_operation_admission.dart';

/// 개별 fetch 결과 — drainIfPending 분기용.
enum _FetchResult {
  success, // 정상 처리 + 큐 제거
  notInDb, // DB에 없음 → 증분 fallback 1회
  itemFailure, // 이 신고의 상세 확인·저장 실패 → 큐 유지하고 다음 신고
  forbidden, // 포털 403 — 상한 판정 뒤 결과 안내를 확정한다
  networkError, // 연결·로그인·429 대기 소진·저장소 불가 → 큐 유지하고 drain 종료
}

/// 한 신고를 이번에 확인하지 못한 이유(사용자 안내용 분류).
enum SingleSyncFailure { storage, login, connection, notFound, other }

/// 사용자가 고른 신고 한 건의 이번 확인 결과.
class SingleSyncOutcome {
  const SingleSyncOutcome.done({required this.changed})
    : httpStatus = null,
      officialFailure = null,
      notice = null,
      failure = null,
      reached = true,
      stopped = false,
      startProblem = false;
  const SingleSyncOutcome.failed(
    SingleSyncFailure this.failure, {
    this.httpStatus,
    this.notice,
    this.officialFailure,
  }) : changed = false,
       reached = true,
       stopped = false,
       startProblem = false;

  /// 이번 확인이 끝날 때까지 이 신고의 차례가 오지 않았다(대기 목록에는 남아 있다).
  const SingleSyncOutcome.notReached()
    : httpStatus = null,
      officialFailure = null,
      notice = null,
      changed = false,
      failure = null,
      reached = false,
      stopped = false,
      startProblem = false;

  /// 사용자가 동기화를 멈췄거나(알림의 중지 포함) 실행 시간이 끝나 확인하지 않았다. 항목 실패가 아니다.
  const SingleSyncOutcome.stopped()
    : httpStatus = null,
      officialFailure = null,
      notice = null,
      changed = false,
      failure = null,
      reached = false,
      stopped = true,
      startProblem = false;

  /// 확인을 시작하지 못한 이유를 그대로 보인다(대기 목록에는 남아 있다). [startProblem]이면 빨간 안내,
  /// 아니면 정보 안내다 — 예: 다른 작업이 끝난 뒤 이어서 확인하기로 넘긴 경우.
  const SingleSyncOutcome.blocked(this.notice, {this.startProblem = true})
    : httpStatus = null,
      officialFailure = null,
      changed = false,
      failure = null,
      reached = false,
      stopped = false;
  final int? httpStatus;

  /// 아이폰의 공식 연결 실패가 정해 준 안내, 또는 확인을 시작하지 못한 이유(닫힌 이유의 쉬운 문장).
  /// URL·토큰·원문은 담지 않는다.
  final String? notice;
  final Object? officialFailure;
  final bool changed;
  final SingleSyncFailure? failure;
  final bool reached;
  final bool stopped;
  final bool startProblem;
}

/// 꾹 눌러 고른 신고의 동기화 결과를 쉬운 말로 알린다(폴드 2026-11-09: 결과 안내가 없어 '반응 없음'으로 보였다).
class SingleSyncSummary {
  const SingleSyncSummary(
    this.message, {
    required this.problem,
    this.handedOver = false,
  });
  final String message;
  final bool problem;

  /// 아직 결과가 없는 신고를 지금 도는 확인이 끝난 뒤 이어서 확인한다. 화면은 그 결과를 한 번 더 기다린다.
  final bool handedOver;

  static String _reason(SingleSyncFailure failure) => switch (failure) {
    SingleSyncFailure.storage => '휴대폰에 저장하지 못했어요',
    SingleSyncFailure.login => '안전신문고에 다시 로그인해야 해요',
    SingleSyncFailure.connection => '안전신문고에 연결하지 못했어요',
    SingleSyncFailure.notFound => '안전신문고 목록에서 이 신고를 찾지 못했어요',
    SingleSyncFailure.other => '확인하는 중에 문제가 생겼어요',
  };

  /// [waiting]: 결과는 아직 없지만 지금 도는 확인이 끝난 뒤 이어서 확인하기로 넘겨받은 신고번호.
  /// 그 밖에 결과가 없는 신고는 이어서 확인한다고 약속하지 않는다(검수 fold209-7060def4).
  /// [handedOverMessage]: 넘겨받은 이유를 담은 안내(예: DB 정리 중). 없으면 일반 「다른 확인이 진행 중」 문구.
  static SingleSyncSummary of(
    List<String> requested,
    Map<String, SingleSyncOutcome> outcomes, {
    Set<String> waiting = const {},
    Iterable<int> httpStatuses = const [],
    String? handedOverMessage,
  }) {
    final summary = _of(
      requested,
      outcomes,
      waiting: waiting,
      handedOverMessage: handedOverMessage,
    );
    return SingleSyncSummary(
      httpStatusMessage(summary.message, null, statuses: httpStatuses),
      problem: summary.problem,
      handedOver: summary.handedOver,
    );
  }

  static SingleSyncSummary _of(
    List<String> requested,
    Map<String, SingleSyncOutcome> outcomes, {
    Set<String> waiting = const {},
    String? handedOverMessage,
  }) {
    final results = [
      for (final n in requested)
        if (outcomes[n] != null) outcomes[n]!,
    ];
    final failed = results.where((r) => r.failure != null).toList();
    if (failed.isNotEmpty) {
      return SingleSyncSummary(
        httpStatusMessage(
          '신고를 확인하지 못했어요: ${failed.first.notice ?? _reason(failed.first.failure!)}. 대기 목록에 남겨 두고 다음에 다시 확인해요.',
          null,
          statuses: failed.map((r) => r.httpStatus).whereType<int>(),
        ),
        problem: true,
      );
    }
    // 확인을 시작하지 못한 이유(다른 작업이 자리를 쥐고 있었음·최적화 중·접근 잠금·시작 오류)를
    // 그대로 보인다. 예전에는 이 갈래가 모두 「잠시 뒤 다시 눌러 주세요」로 끝나 이유가 사라졌다.
    final blocked = results
        .where((r) => r.failure == null && r.notice != null)
        .toList();
    if (blocked.isNotEmpty) {
      return SingleSyncSummary(
        blocked.first.notice!,
        problem: blocked.first.startProblem,
      );
    }
    final done = results.where((r) => r.reached).length;
    final changed = results.where((r) => r.changed).length;
    final rest = requested.length - done;
    final handedOver =
        rest > 0 &&
        requested.every(
          (n) => outcomes[n]?.reached == true || waiting.contains(n),
        );
    if (done == 0 &&
        requested.any((n) => outcomes[n]?.stopped == true) &&
        requested.every(
          (n) => outcomes[n]?.stopped == true || waiting.contains(n),
        )) {
      return const SingleSyncSummary(
        '동기화를 멈춰서 고른 신고는 확인하지 않았어요. 대기 목록에 남아 있어요.',
        problem: false,
      );
    }
    if (done == 0) {
      return handedOver
          ? SingleSyncSummary(
              handedOverMessage ??
                  '다른 확인이 진행 중이에요. 그 확인이 끝나면 고른 신고를 먼저 확인하고 결과를 알려 드릴게요.',
              problem: false,
              handedOver: true,
            )
          : const SingleSyncSummary(
              '이번에는 고른 신고를 확인하지 못했어요. 대기 목록에 남아 있어요. 잠시 뒤 다시 눌러 주세요.',
              problem: true,
            );
    }
    final head = changed > 0
        ? '신고 $done건을 확인했어요. 바뀐 내용 $changed건을 저장했어요.'
        : '신고 $done건을 확인했어요. 바뀐 내용은 없어요.';
    if (rest == 0) return SingleSyncSummary(head, problem: false);
    return handedOver
        ? SingleSyncSummary(
            '$head 나머지 $rest건은 지금 하는 확인이 끝나면 이어서 확인할게요.',
            problem: false,
            handedOver: true,
          )
        : SingleSyncSummary(
            '$head 나머지 $rest건은 아직 확인하지 못했어요. 대기 목록에 남아 있어요.',
            problem: true,
          );
  }
}

/// 드레인이 시작하지 못한 이유. 사용자가 고른 동기화를 이어서 넘길지, 실제 이유를 보일지 가른다.
enum _DrainBlock { none, optimize, otherWork, dbClosed, localAccess, failure }

/// 개인 접근이 막힌 이유. 화면 문구와 WorkLog 코드를 가른다.
/// 값은 `CommunityGate.personalStatus`(개인 접근 판정)와 필수 업데이트·필수 안내에서 온다.
enum LocalAccessBlock {
  updateRequired,
  noticeRequired,
  noOfficialAccount,
  accountChangePending,
  ownerEmpty,
  ownerQuarantined,
  unknown,
}

/// 한 번의 드레인 시도 결과. [started]가 아니면 [block]이 이유다.
class _DrainAttempt {
  const _DrainAttempt.started()
    : started = true,
      block = _DrainBlock.none,
      error = null,
      notice = null,
      localAccess = null,
      problem = null;
  const _DrainAttempt.blocked(
    this.block, {
    this.error,
    this.notice,
    this.localAccess,
    this.problem,
  }) : started = false;
  final bool started;
  final _DrainBlock block;
  final Object? error;

  /// 이미 쉬운 말로 정해진 안내(예: 공유 준비 차단). 있으면 다른 문구 대신 이것을 보인다.
  final String? notice;

  /// [block]이 localAccess 일 때 막힌 이유. 모르면 null(일반 문구).
  final LocalAccessBlock? localAccess;

  /// 빨간 실패로 보일지. null이면 block으로 정한다(optimize·dbClosed는 정보 안내).
  final bool? problem;
}

enum _WaitResult { free, stopped, dbClosed, timedOut }

/// 시작하지 못한 이유를 사용자에게 보일 때 쓰는 문장. 승인 전에는 이 상수만 고치면 된다.
class _StartBlockText {
  // localAccessAllowed 가 false 인 이유별 문구. 모두 "대기 목록에 올려 두었다"와
  // "그 이유가 풀린 뒤 어느 경로로 다시 확인하는지"를 담는다.
  // 이어서 확인 경로: 앱 복귀(main.dart:1694-1702) → ReportProvider.checkAutoSyncOnResume
  // (report_provider.dart:1293-1309) → _drainAndRefresh → drainIfPending(:1325),
  // 게이트가 잠겨 있었다면 복구 알림(main.dart:322-339) → onPersonalGatePassed/onGatePassed
  // → _drainAndRefresh(report_provider.dart:1196·1217).
  static const localAccessUpdate =
      '앱을 새 버전으로 업데이트해 주세요. 고른 신고는 대기 목록에 올려 두었고, 업데이트한 뒤 앱을 다시 열면 자동으로 이어서 확인해요.';
  static const localAccessNotice =
      '먼저 확인해야 하는 안내가 있어요. 고른 신고는 대기 목록에 올려 두었고, 안내를 확인한 뒤 앱으로 돌아오면 자동으로 이어서 확인해요.';
  static const localAccessNoOfficialAccount =
      '안전신문고에 다시 로그인해 주세요. 고른 신고는 대기 목록에 올려 두었고, 로그인을 마친 뒤 앱으로 돌아오면 자동으로 이어서 확인해요.';
  static const localAccessAccountChange =
      '계정 변경을 마칠 때까지 기다려 주세요. 고른 신고는 대기 목록에 올려 두었고, 계정 변경이 끝난 뒤 앱으로 돌아오면 자동으로 이어서 확인해요.';
  static const localAccessOwnerEmpty =
      '안전신문고에 「로그인」한 뒤 화면의 카카오 계정 확인을 마쳐 주세요. 계정이 다르면 「로그인 방법 선택」으로 다시 확인할 수 있어요. 고른 신고는 대기 목록에 올려 두었고, 확인이 끝나면 이어서 확인해요.';
  static const localAccessOwnerQuarantined =
      '안전신문고에 「로그인」한 뒤, 이 휴대폰 자료에 연결했던 카카오 계정으로 확인해 주세요. 계정이 다르면 「로그인 방법 선택」으로 다시 확인할 수 있어요. 계속 확인되지 않으면 화면 위 안내를 따라 주세요. 고른 신고는 대기 목록에 올려 두었고, 확인이 끝나면 이어서 확인해요.';
  static const localAccessUnknown =
      '지금은 확인을 시작할 수 없어요. 고른 신고는 대기 목록에 올려 두었고, 화면의 안내를 해결한 뒤 앱으로 돌아오면 자동으로 이어서 확인해요.';

  // DB 최적화가 실제 처리 중일 때. 끝나면 DbOptimize.drainStarter 로 자동 이어간다.
  static const optimize =
      '휴대폰 자료를 정리하는 중이라 동기화를 잠시 미뤘어요. 고른 신고는 대기 목록에 올려 두었고, 정리가 끝나면 자동으로 이어서 확인해요.';
  // 5분을 기다려도 정리가 끝나지 않았을 때. 같은 drainStarter 로 정리가 끝나면 자동 이어간다.
  static const optimizeTimedOut =
      '휴대폰 자료 정리가 오래 걸리고 있어요. 고른 신고는 대기 목록에 올려 두었고, 정리가 끝나면 자동으로 이어서 확인해요.';

  // 다른 엔진(다른 isolate)의 동기화·업로드가 자리를 쥐고 있을 때도 첫 안내는 기존 handedOver 문구를
  // 쓴다(사용자 확정). 5분을 넘기면 아래 otherWorkTimedOut* 문구로 사실을 알린다.
  // 같은 엔진의 목록 동기화가 5분을 넘겼을 때. 끝 신호(SyncEngine.runStateChanges)에 걸어 두고
  // 그 신호가 오면 drainIfPending 으로 이어서 확인한다.
  static const otherWorkTimedOutSame =
      '지금 확인이 길어지고 있어요. 고른 신고는 대기 목록에 올려 두었고, 그 확인이 끝나면 자동으로 이어서 확인해요.';
  // 다른 엔진 임대가 5분을 넘겼을 때. 이 프로세스에 끝 신호가 없어 앱 복귀/알림 drain 이 이어 간다.
  static const otherWorkTimedOutOther =
      '다른 확인이 길어지고 있어요. 고른 신고는 대기 목록에 올려 두었고, 앱으로 돌아오면 자동으로 이어서 확인해요.';
  // 기다리는 도중 백업·복원 등으로 DB 연결을 닫아야 해서 이번 확인을 미뤘을 때.
  static const dbClosed =
      '휴대폰 자료를 백업·복원하거나 정리하는 중이라 잠시 미뤘어요. 고른 신고는 대기 목록에 올려 두었고, 작업이 끝난 뒤 앱으로 돌아오면 자동으로 이어서 확인해요.';
}

/// Standalone 모드 자동 동기화 드레인.
///
/// 알림 수신 시 Kotlin NotificationService 가:
///   - 네이티브 SQLite 처리 큐에 신고번호를 보존하고 WorkManager 예약
///   - 대기/재시도 알림 표시 (앱 복귀 시에도 같은 큐를 처리)
///
/// [drainIfPending] 처리 정책 (앱 종료에 견고):
///   - 큐의 항목을 한 건씩 꺼내 처리하고, **성공을 확인한 후에만** 큐에서 제거
///     → 앱이 처리 도중 죽어도 미완료 항목은 큐에 남아 다음 launch 의 drain 에서 재처리됨.
///   - 각 항목 처리:
///       1. DB 에서 신고번호로 조회 → C_NO 있으면 상세 API 개별 호출 + upsert (개별 fetch)
///       2. DB 에 없으면 → **이번 drain 에서 연도 묶음마다 1회** 증분 sync (SyncEngine.start) fallback
///          증분 후 다시 개별 fetch 시도.
///       3. 증분 후에도 미발견·상세 한 건 실패 → 큐에 남기고 다음 신고(3건 연속이면 종료)
///   - 같은 번호는 이번 drain 에서 한 번만 처리한다. 실패한 번호·도중에 온 같은 번호의 새 알림은 다음 drain 에서 확인한다.
///   - 처리 도중 Kotlin 이 큐에 추가하는 신호도 다음 iteration 에서 자연스럽게 잡힘
///     (큐 read 시 prefs.reload 로 디스크 동기화).
///
/// FGS는 프로세스 우선순위를 높인다. Activity 소유 FlutterEngine의 생존이나
/// 완료를 보장하지 않으며, 엔진 종료·취소 시 미완료 의도를 유지한다.
///
/// drain 종료 후 실제로 변경된 신고는 SyncEngine.emitChanges 로:
///   - flutter.pending_crawl_changes SharedPref 에 누적 → main.dart 카드 시트
///   - 20건 이하면 개별 heads-up, 21건 이상이면 총건수 알림 한 건 (MainActivity.showNotification)
class StandaloneAutoSyncService {
  // 한두 건의 항목 오류는 넘기되, 전체 장애 때 큐 전체에 요청을 보내지 않는다.
  static const _maxConsecutiveItemFailures = 3;

  /// 다른 작업이 personal_sync 자리를 쥐고 있을 때 이어서 확인하기로 넘기고 기다리는 최대 시간.
  /// 넘기기로 한 선택은 영속 대기열에도 들어 있어, 기다리는 중 앱(엔진)이 끝나도 다음 실행이 확인한다.
  /// 시험에서 짧게 줄일 수 있게 값은 [handoverLimitForTest]·[handoverPollForTest]로 둔다.
  @visibleForTesting
  static Duration handoverLimitForTest = const Duration(minutes: 5);
  @visibleForTesting
  static Duration handoverPollForTest = const Duration(milliseconds: 500);
  static Duration get _handoverLimit => handoverLimitForTest;
  static Duration get _handoverPoll => handoverPollForTest;

  static final _running = ValueNotifier(false);
  static bool get isRunning => _running.value;
  static ValueListenable<bool> get runningListenable => _running;

  /// Pending 큐 read — `StandalonePendingQueueStore.read` 의 호환 alias.
  /// 외부 호출자가 줄어들면 제거 예정.
  static List<String> readPendingQueue(SharedPreferences prefs) =>
      StandalonePendingQueueStore.read(prefs);

  /// 개별 fetch 에서 발견한 변경사항. SyncEngine.emitChanges 로 일괄 emit.
  /// (SyncEngine.start() 의 자체 _lastChanges 는 자동 emit 됨.)
  static List<Map<String, dynamic>> _singleFetchChanges = [];

  /// 신고번호별 이번 확인 결과. 꾹 눌러 동기화한 화면이 [waitForOutcomes] 로 읽는다.
  static final Map<String, SingleSyncOutcome> _outcomes = {};
  static final Map<String, Set<int>> _displayHttpStatuses = {};
  static final StreamController<void> _outcomeChanges =
      StreamController<void>.broadcast();

  static void _record(String reportNumber, SingleSyncOutcome outcome) {
    // A failure seen after a stop request (cancelled query, closed connection) is the stop, not the report's
    // own failure: the drain end records it as stopped (review fold209-r1-6a7ae1d6).
    if (outcome.failure != null && SyncEngine.stopRequested) return;
    _outcomes[reportNumber] = outcome;
    _requested.remove(reportNumber);
    _outcomeChanges.add(null);
  }

  /// 꾹 눌러 고른 신고 중 아직 결과가 없는 것. 이 엔진의 drain 은 이것을 먼저 꺼낸다(native 창 포함).
  static final Set<String> _requested = {};

  /// 마지막 [_drainIfPending] 이 중지(사용자·알림의 중지, DB 닫기, 작업 소유권 취소)나 실행 시간 끝으로 멈췄는지.
  static bool _lastRunStopped = false;

  /// 연속 실패 상한에서 멈추면 넘겨받은 선택이 있어도 자동으로 새 drain 을 시작하지 않는다.
  static bool _lastRunItemFailureLimit = false;

  /// 이 엔진에서 지금 도는 drain(끝난 뒤 이어서 하는 확인 포함). 없으면 null.
  static Completer<void>? _active;

  /// 지금 넘겨받은 확인의 이유(예: DB 정리 중). 첫 handedOver 안내를 이유별로 고른다.
  static String? _handoverReason;

  /// 이 엔진의 drain(이어서 하는 확인 포함)이 모두 끝나면 완료된다.
  static Future<void> get idle => _active?.future ?? Future<void>.value();

  /// 앞선 결과를 지운다(같은 신고를 다시 요청할 때).
  static void forgetOutcomes(Iterable<String> reportNumbers) {
    for (final n in reportNumbers) {
      _outcomes.remove(n);
      _displayHttpStatuses.remove(n);
    }
  }

  /// [reportNumbers] 모두의 결과가 나오거나 [drain] 이 끝나면 요약을 돌려준다.
  /// 대기 목록의 나머지 항목을 다 처리할 때까지 기다리지 않는다.
  static Future<SingleSyncSummary> waitForOutcomes(
    List<String> reportNumbers,
    Future<void> drain,
  ) async {
    bool complete() => reportNumbers.every(_outcomes.containsKey);
    if (!complete()) {
      final done = Completer<void>();
      final sub = _outcomeChanges.stream.listen((_) {
        if (complete() && !done.isCompleted) done.complete();
      });
      try {
        await Future.any([done.future, drain.then((_) {}, onError: (_) {})]);
      } finally {
        await sub.cancel();
      }
    }
    return SingleSyncSummary.of(
      reportNumbers,
      _outcomes,
      waiting: _requested,
      handedOverMessage: _handoverReason,
      httpStatuses: reportNumbers
          .where((n) => _outcomes[n]?.stopped != true)
          .expand((n) => _displayHttpStatuses[n] ?? const <int>{}),
    );
  }

  /// 공유 DB 연결을 쓰는 백그라운드 작업으로 등록한다 — 백업·복원이 도중에 연결을 닫지 않게(M-25).
  ///
  /// 반환: 실제 작업을 시작했으면 true. 최적화 중 보류·소유권 경합이면 false — 알림 대기열(기존 영속 큐)은
  /// 그대로 두고, 최적화 보류 표시는 [DbOptimize] 가 실제로 시작된 뒤에만 지운다(유실 금지).
  ///
  /// [prefer]: 사용자가 꾹 눌러 고른 신고번호. 대기 목록의 앞선 항목보다 먼저 꺼낸다. 이 엔진에서 다른 drain 이
  /// 이미 돌고 있으면 그 drain 이 넘겨받는다: 다음 항목으로 이것을 먼저 꺼내고, 그 전에 끝나면 끝난 뒤 한 번 더
  /// 확인한다(검수 fold209-7060def4 — 예전에는 바쁘면 그냥 false 로 끝나 선택이 사라졌다). 차례가 끝내 오지 않은
  /// 신고는 [SingleSyncOutcome.notReached] 로 남긴다.
  ///
  /// 고른 확인([prefer] 있음)이 다른 작업의 자리 때문에 시작하지 못하면(다른 엔진의 동기화·업로드, 같은 엔진의
  /// 목록 동기화, DB 최적화) 그 작업이 끝난 뒤 이어서 확인하도록 넘긴다(handedOver). 넘긴 뒤에도 시작하지
  /// 못하거나 넘길 수 없는 갈래(접근 잠금·시작 오류)는 실제 이유를 안내하고 작업 로그에 닫힌 이유 코드로
  /// 남긴다. 예전에는 이 갈래가 모두 「잠시 뒤 다시 눌러 주세요」만 보이고 이유가 사라졌다(이슈 180).
  ///
  /// [sharing]은 수집 판정(D235)이다 — 호출부가 반드시 정한다. 그 isolate의 판정
  /// (`collectionCaptureJudge`)을 넘기고, null은 "판정 없음"(개인만 저장, 공유 재시도
  /// 의도 보존)이다. 연동 안 함과 다르다.
  static Future<bool> drainIfPending({
    bool backgroundWorker = false,
    required LocalCaptureJudge sharing,
    Future<void> Function()? validateScope,
    Set<String> prefer = const {},
    LocalAccessBlock? localAccessBlock,
  }) async {
    // The foreground startup supplies this guard. Leave the durable queue for
    // the first admission that can verify the sharing database.
    if (SyncEngine.sharingStartupBlock != null) return false;
    _requested.addAll(prefer);
    // Another drain of this engine owns the run: it takes the requests (see above).
    if (_active != null) return false;
    final active = _active = Completer<void>();
    var started = false;
    var handedOver = false;
    _DrainAttempt? attempt;
    _lastRunStopped = false;
    _lastRunItemFailureLimit = false;
    try {
      // 사용자가 고른 확인은 DB 최적화가 실제로 처리 중이어도 그 작업이 끝난 뒤 이어서 확인하도록
      // 넘긴다. 여기서 _admittedDrain 을 부르지 않아 영속 보류(drainStarter)와 겹치지 않는다.
      if (prefer.isNotEmpty && await _optimizeBusy()) {
        handedOver = _handOverAfterBlock(
          _DrainBlock.optimize,
          backgroundWorker: backgroundWorker,
          sharing: sharing,
          validateScope: validateScope,
          localAccessBlock: localAccessBlock,
        );
      } else {
        attempt = await _admittedDrain(
          backgroundWorker: backgroundWorker,
          sharing: sharing,
          validateScope: validateScope,
          localAccessBlock: localAccessBlock,
        );
        started = attempt.started;
        // Requests that arrived while this drain was busy and did not get their turn: check them now, once.
        // Never after a stopped run: a new operation would clear the stop and check (and save) again
        // although the user stopped the sync (review fold209-r1-6a7ae1d6).
        if (started &&
            !_lastRunStopped &&
            !_lastRunItemFailureLimit &&
            _requested.isNotEmpty) {
          attempt = await _admittedDrain(
            backgroundWorker: backgroundWorker,
            sharing: sharing,
            validateScope: validateScope,
            localAccessBlock: localAccessBlock,
          );
          started = attempt.started || started;
        }
        // 사용자가 꾹 눌러 고른 확인이 다른 작업(다른 엔진의 동기화·업로드, 같은 엔진의 목록 동기화)의
        // 자리 때문에 시작하지 못했으면, 그 작업이 끝난 뒤 이어서 확인하도록 넘긴다. 예전에는 이 갈래가
        // 결과 없는 notReached 로 떨어져 「잠시 뒤 다시 눌러 주세요」만 보이고 이유가 사라졌다(이슈 180).
        if (!attempt.started &&
            !_lastRunStopped &&
            _requested.isNotEmpty &&
            prefer.isNotEmpty) {
          if (attempt.block == _DrainBlock.otherWork) {
            handedOver = _handOverAfterBlock(
              _DrainBlock.otherWork,
              backgroundWorker: backgroundWorker,
              sharing: sharing,
              validateScope: validateScope,
              localAccessBlock: localAccessBlock,
            );
            if (!handedOver) _blockRequests(attempt);
          } else {
            _blockRequests(attempt);
          }
        }
      }
    } finally {
      if (!handedOver) {
        final stopped = _lastRunStopped;
        for (final n in _requested.toList()) {
          _record(
            n,
            stopped
                ? const SingleSyncOutcome.stopped()
                : const SingleSyncOutcome.notReached(),
          );
        }
        _requested.clear();
        _active = null;
        _maybeRunAfterRun();
        active.complete();
        if (prefer.isNotEmpty && attempt != null && !attempt.started) {
          await _logStartBlocked(attempt, waiting: prefer.length);
        }
      }
    }
    return started;
  }

  static Future<_DrainAttempt> _admittedDrain({
    required bool backgroundWorker,
    required LocalCaptureJudge sharing,
    Future<void> Function()? validateScope,
    LocalAccessBlock? localAccessBlock,
  }) async {
    SyncEngine.wireOfficialApiHooks();
    // DB 최적화가 실제로 신고를 처리하는 동안만 알림 동기화를 뒤로 미루고 표시만 영속한다(명세 7-3).
    // 쉬는 동안(login_required·outage·partial·대기)에는 바로 실행한다.
    // 별도 엔진(알림 백그라운드)에서는 메모리 상태가 보이지 않으므로 영속 표시도 본다(명세 7-4).
    // 알림 대기열 자체는 기존 영속 큐가 맡는다. 소유권을 잡기 전에 판단해 큐를 막지 않는다.
    if (DbOptimize.blocksSync || await DbOptimize.isProcessingPersisted()) {
      SyncEngine.emitLog(DbOptimizeState.deferLogLine);
      DbOptimize.drainStarter = () =>
          StandaloneAutoSyncService.runDeferredDrain(sharing: sharing);
      await DbOptimize.markDrainDeferred();
      return const _DrainAttempt.blocked(_DrainBlock.optimize);
    }
    _DrainAttempt attempt = const _DrainAttempt.blocked(
      _DrainBlock.otherWork,
    );
    try {
      attempt = await SyncOperationAdmission.runPersonal(
        () => LocalDbService.runBackgroundWork(
          () => SyncEngine.withCollectionUploadPump(
            () => _drainIfPending(
              backgroundWorker: backgroundWorker,
              sharing: sharing,
              localAccessBlock: localAccessBlock,
            ),
            sharing: sharing,
          ),
        ),
        // 입장이 거절되면 다른 동기화·업로드가 personal_sync 자리를 쥐고 있다는 뜻이다. 기다렸다
        // 이어서 확인할 수 있도록 그 갈래를 그대로 돌려준다.
        const _DrainAttempt.blocked(_DrainBlock.otherWork),
        openStore: SyncEngine.openCommunityStoreForTest,
        validateScope: validateScope,
      );
    } on SyncAdmissionDenied catch (e) {
      SyncEngine.emitLog(e.toString());
      attempt = _DrainAttempt.blocked(_DrainBlock.failure, error: e);
    } catch (error) {
      if (isOfficialIosFailure(error)) {
        SyncEngine.emitOfficialFailure(error);
        return _DrainAttempt.blocked(_DrainBlock.failure, error: error);
      } else {
        // Closed labels only: exception text can contain account IDs, paths or
        // SQL. The original type family and known cause remain diagnosable.
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.backgroundCheck,
          RuntimeDiagStage.error,
          code: _startFailureCode(error),
          error: error,
        );
        SyncEngine.emitLog(_startFailureMessage(error));
        attempt = _DrainAttempt.blocked(_DrainBlock.failure, error: error);
      }
    }
    // drain 종료 경로(성공·소유권 경합 공통): 영속 보류 요청이 남아 있으면 시작한다.
    // 성공으로 끝나면 쉬는 최적화를 깨워 재판단한다(명세 7-1·7-3). 최적화가 실제로
    // 처리 중이면 계속 보류한다. 예외 종료(소유권 상실 등)에서도 남은 보류 요청을
    // 재확인한다(재진입 가드 유지 — 이중 시작 금지).
    try {
      if (attempt.started) {
        await DbOptimize.notifySyncSucceeded(sharing: sharing);
      } else {
        await DbOptimize.notifySyncFinished();
      }
    } catch (_) {}
    return attempt;
  }

  static String _startFailureCode(Object error) {
    if (error is DatabaseException ||
        error is FileSystemException ||
        error is DatabaseStorageBusy) {
      final kind = classifyDbFailure(error);
      return kind == DbFailureKind.inUse || kind == DbFailureKind.locked
          ? 'StorageWait'
          : 'store_unavailable';
    }
    if (error is CaptureStoreUnavailable &&
        const {
          'local_capture_scope_unavailable',
          'local_capture_origin_unavailable',
        }.contains(error.message)) {
      return 'preparation_unverified';
    }
    if (error is AuthFenceWait &&
        const {
          'auth_session_mismatch',
          'transition_pending',
          'preparation_unverified',
          'store_unavailable',
          'StorageWait',
          'CapacityWait',
        }.contains(error.code)) {
      return error.code;
    }
    return 'unavailable';
  }

  static String _startFailureMessage(Object error) {
    const retained = '대기 중인 신고는 그대로 남아 있어요.';
    if (error is DatabaseException ||
        error is FileSystemException ||
        error is DatabaseStorageBusy) {
      return switch (classifyDbFailure(error)) {
        DbFailureKind.storageFull =>
          '휴대폰 저장공간이 부족해 개별 확인을 시작하지 못했어요. 공간을 비운 뒤 다시 시도해 주세요. $retained',
        DbFailureKind.inUse || DbFailureKind.locked =>
          '다른 작업이 자료를 사용 중이라 개별 확인을 시작하지 못했어요. 그 작업이 끝난 뒤 다시 시도해 주세요. $retained',
        DbFailureKind.other =>
          '${plainDbFailureCause(error)} 개별 확인을 시작하지 않았어요. 다시 시도해 주세요. $retained',
      };
    }
    return _genericStartFailureMessage;
  }

  static const _genericStartFailureMessage =
      '개별 확인을 시작하지 못했어요. 잠시 뒤 다시 시도해 주세요. 대기 중인 신고는 그대로 남아 있어요.';

  /// 시작하지 못한 이유를 사용자에게 그대로 보인다. 예전에는 이 갈래가 모두
  /// 「잠시 뒤 다시 눌러 주세요」로 끝나 실제 이유가 화면에도 기록에도 남지 않았다(이슈 180).
  static String _startBlockMessage(_DrainAttempt attempt) {
    final notice = attempt.notice;
    if (notice != null) return notice;
    return switch (attempt.block) {
      _DrainBlock.optimize => _StartBlockText.optimize,
      _DrainBlock.otherWork => SyncOperationAdmission.busyMessage(null),
      _DrainBlock.dbClosed => _StartBlockText.dbClosed,
      _DrainBlock.localAccess => _localAccessMessage(attempt.localAccess),
      _DrainBlock.failure => attempt.error == null
          ? _genericStartFailureMessage
          : _startFailureMessage(attempt.error!),
      _DrainBlock.none => _genericStartFailureMessage,
    };
  }

  static String _localAccessMessage(LocalAccessBlock? block) =>
      switch (block) {
        LocalAccessBlock.updateRequired => _StartBlockText.localAccessUpdate,
        LocalAccessBlock.noticeRequired => _StartBlockText.localAccessNotice,
        LocalAccessBlock.noOfficialAccount =>
          _StartBlockText.localAccessNoOfficialAccount,
        LocalAccessBlock.accountChangePending =>
          _StartBlockText.localAccessAccountChange,
        LocalAccessBlock.ownerEmpty => _StartBlockText.localAccessOwnerEmpty,
        LocalAccessBlock.ownerQuarantined =>
          _StartBlockText.localAccessOwnerQuarantined,
        LocalAccessBlock.unknown || null => _StartBlockText.localAccessUnknown,
      };

  /// 시작하지 못한 이유를 사용자가 고른 신고마다 남긴다(대기 목록에는 그대로 남아 있다).
  static void _blockRequests(_DrainAttempt attempt) {
    final message = _startBlockMessage(attempt);
    SyncEngine.emitLog(message);
    final problem =
        attempt.problem ??
        (attempt.block != _DrainBlock.optimize &&
            attempt.block != _DrainBlock.dbClosed);
    for (final n in _requested.toList()) {
      _record(n, SingleSyncOutcome.blocked(message, startProblem: problem));
    }
  }

  /// 다른 작업이 personal_sync 자리를 쥐고 있거나 DB 최적화가 처리 중일 때, 그 작업이 끝난 뒤
  /// 고른 신고를 이어서 확인한다. 화면에는 먼저 handedOver 안내가 나가고, 실제 결과는 이 엔진의
  /// [idle] 이 끝난 뒤 알린다.
  static bool _handOverAfterBlock(
    _DrainBlock block, {
    required bool backgroundWorker,
    required LocalCaptureJudge sharing,
    Future<void> Function()? validateScope,
    LocalAccessBlock? localAccessBlock,
  }) {
    final active = _active;
    if (active == null || _requested.isEmpty) return false;
    final waiting = _requested.length;
    final picked = _requested.toSet();
    // 첫 handedOver 안내는 정리 중일 때만 D612 문구 1로 바꾼다. 다른 작업(같은/다른 엔진)은
    // 기존 「그 확인이 끝나면 … 결과를 알려 드릴게요」를 쓴다(사용자 확정).
    _handoverReason = block == _DrainBlock.optimize
        ? _StartBlockText.optimize
        : null;
    unawaited(() async {
      var attempt = _DrainAttempt.blocked(block);
      var stoppedWithoutRun = false;
      try {
        final wait = await _waitForSlot(block);
        if (wait == _WaitResult.stopped) {
          final sharingBlock = SyncEngine.sharingStartupBlock;
          if (sharingBlock != null) {
            attempt = _DrainAttempt.blocked(
              _DrainBlock.failure,
              notice: sharingBlock.message,
            );
          } else {
            stoppedWithoutRun = true;
          }
        } else if (wait == _WaitResult.dbClosed) {
          attempt = const _DrainAttempt.blocked(
            _DrainBlock.dbClosed,
            notice: _StartBlockText.dbClosed,
            problem: false,
          );
        } else if (wait == _WaitResult.timedOut) {
          final sameEngineNow =
              SyncEngine.isRunning || SyncOperationAdmission.hasOwner;
          attempt = _DrainAttempt.blocked(
            block,
            notice: block == _DrainBlock.optimize
                ? _StartBlockText.optimizeTimedOut
                : (sameEngineNow
                      ? _StartBlockText.otherWorkTimedOutSame
                      : _StartBlockText.otherWorkTimedOutOther),
            // D611: 상한은 실패가 아니라 대기 안내다.
            problem: false,
          );
          if (block == _DrainBlock.otherWork && sameEngineNow) {
            // 같은 엔진이면 끝 신호에 걸어 두고 그때 이어서 확인한다.
            _armAfterRun(
              sharing: sharing,
              prefer: picked,
              validateScope: validateScope,
            );
          }
        } else {
          attempt = await _admittedDrain(
            backgroundWorker: backgroundWorker,
            sharing: sharing,
            validateScope: validateScope,
            localAccessBlock: localAccessBlock,
          );
          if (attempt.started &&
              !_lastRunStopped &&
              !_lastRunItemFailureLimit &&
              _requested.isNotEmpty) {
            attempt = await _admittedDrain(
              backgroundWorker: backgroundWorker,
              sharing: sharing,
              validateScope: validateScope,
              localAccessBlock: localAccessBlock,
            );
          }
        }
        if (!attempt.started && !stoppedWithoutRun) {
          _blockRequests(attempt);
        }
      } catch (error) {
        attempt = _DrainAttempt.blocked(_DrainBlock.failure, error: error);
        _blockRequests(attempt);
      } finally {
        final stopped = stoppedWithoutRun || _lastRunStopped;
        for (final n in _requested.toList()) {
          _record(
            n,
            stopped
                ? const SingleSyncOutcome.stopped()
                : const SingleSyncOutcome.notReached(),
          );
        }
        _requested.clear();
        // Clear this handover's reason before any continuation can start and set a new one.
        _handoverReason = null;
        _active = null;
        // The long same-engine sync may have ended before this finally took back _active.
        _maybeRunAfterRun();
        // 정리가 끝나기 전에 기다림을 포기했어도, 고른 신고는 영속 대기열에 있다. 정리가 끝날 때
        // 부르는 기존 drainStarter(runDeferredDrain)를 지금 걸어 두어 자동으로 이어서 확인한다.
        if (!stoppedWithoutRun &&
            !attempt.started &&
            attempt.block == _DrainBlock.optimize) {
          await _armDeferredSync(sharing: sharing, prefer: picked);
        }
        await _logStartBlocked(
          attempt,
          waiting: waiting,
          stopped: stoppedWithoutRun,
        );
        active.complete();
      }
    }());
    return true;
  }

  /// 정리가 오래 걸려 기다림을 포기했을 때도, 정리가 끝나면 고른 신고를 먼저 확인하도록
  /// 기존 지연 drain 경로(DbOptimize.drainStarter → runDeferredDrain)를 걸어 둔다.
  /// 정리가 이미 끝났으면(포기와 신호 사이) 바로 한 번 시작한다.
  static Future<void> _armDeferredSync({
    required LocalCaptureJudge sharing,
    required Set<String> prefer,
  }) async {
    DbOptimize.drainStarter = () =>
        runDeferredDrain(sharing: sharing, prefer: prefer);
    try {
      await DbOptimize.markDrainDeferred();
    } catch (_) {}
    if (!await _optimizeBusy()) {
      final started = await runDeferredDrain(sharing: sharing, prefer: prefer);
      if (started) {
        try {
          await DbOptimize.clearDrainDeferred();
        } catch (_) {}
      }
    }
  }

  static final Set<String> _afterRunPrefer = {};
  static LocalCaptureJudge? _afterRunSharing;
  static Future<void> Function()? _afterRunValidateScope;
  static Listenable? _afterRunSignal;

  /// 같은 엔진의 긴 목록 동기화·작업 소유자가 5분을 넘겼을 때: 그 작업의 끝 신호
  /// ([SyncEngine.runStateChanges]·[SyncOperationAdmission.ownerChanges])에 고른 신고를 걸어 두고,
  /// 끝나면 자동으로 이어서 확인한다. `SyncEngine` 은 `_running=false` 를 먼저 울리고 그 뒤
  /// `runPersonal` 이 소유자를 풀어 `hasOwner` 가 늦게 false 가 되므로 두 신호를 모두 듣는다.
  static void _armAfterRun({
    required LocalCaptureJudge sharing,
    required Set<String> prefer,
    Future<void> Function()? validateScope,
  }) {
    _afterRunPrefer.addAll(prefer);
    _afterRunSharing = sharing;
    _afterRunValidateScope = validateScope;
    if (_afterRunSignal == null) {
      _afterRunSignal = Listenable.merge([
        SyncEngine.runStateChanges,
        SyncOperationAdmission.ownerChanges,
      ]);
      _afterRunSignal!.addListener(_onRunStateForHandover);
    }
    _maybeRunAfterRun();
  }

  static void _onRunStateForHandover() => _maybeRunAfterRun();

  static void _maybeRunAfterRun() {
    if (_afterRunPrefer.isEmpty) return;
    if (SyncEngine.isRunning || SyncOperationAdmission.hasOwner) return;
    // The handover continuation still owns this engine; its finally calls this again after clearing.
    if (_active != null) return;
    final prefer = Set<String>.from(_afterRunPrefer);
    final sharing = _afterRunSharing;
    final validateScope = _afterRunValidateScope;
    if (sharing == null) return;
    _afterRunPrefer.clear();
    _afterRunSharing = null;
    _afterRunValidateScope = null;
    _afterRunSignal?.removeListener(_onRunStateForHandover);
    _afterRunSignal = null;
    unawaited(
      drainIfPending(
        sharing: sharing,
        prefer: prefer,
        validateScope: validateScope,
      ),
    );
  }

  /// 시험 격리: 넘김 상태와 끝 신호 리스너를 비운다.
  @visibleForTesting
  static void resetHandoverForTest() {
    _handoverReason = null;
    _afterRunPrefer.clear();
    _afterRunSharing = null;
    _afterRunValidateScope = null;
    _afterRunSignal?.removeListener(_onRunStateForHandover);
    _afterRunSignal = null;
  }

  /// 이 엔진의 목록 동기화나 다른 엔진의 personal_sync 임대, DB 최적화 처리가 끝날 때까지 기다린다.
  static Future<_WaitResult> _waitForSlot(_DrainBlock block) async {
    final deadline = DateTime.now().add(_handoverLimit);
    // 같은 엔진은 끝나는 신호가 있다: 목록 동기화·FGS 변화는 SyncEngine.runStateChanges,
    // 작업 소유자 해제는 SyncOperationAdmission.ownerChanges, 최적화 상태 변화는
    // DbOptimizeState.revision. 신호가 오면 바로 깨어나고, 다른 엔진의 personal_sync 임대는
    // 프로세스 밖 신호가 없어 같은 주기의 짧은 대기로 다시 확인한다.
    final signal = block == _DrainBlock.optimize
        ? DbOptimizeState.revision
        : Listenable.merge([
            SyncEngine.runStateChanges,
            SyncOperationAdmission.ownerChanges,
          ]);
    while (DateTime.now().isBefore(deadline)) {
      if (LocalDbService.closeRequested) return _WaitResult.dbClosed;
      if (SyncEngine.sharingStartupBlock != null) {
        // 시작할 수 없는 상태로 바뀌었다 — 이유는 호출부가 그 블록의 문구로 알린다.
        return _WaitResult.stopped;
      }
      if (block == _DrainBlock.optimize) {
        if (!await _optimizeBusy()) return _WaitResult.free;
      } else if (!SyncEngine.isRunning && !SyncOperationAdmission.hasOwner) {
        final remaining = await SyncOperationAdmission.busyRemaining(
          openStore: SyncEngine.openCommunityStoreForTest,
        );
        if (remaining == null) return _WaitResult.free;
      }
      await _wakeOrDelay(signal);
    }
    return _WaitResult.timedOut;
  }

  /// [signal]이 울리면 바로, 울리지 않으면 [_handoverPoll] 뒤에 돌아온다.
  static Future<void> _wakeOrDelay(Listenable signal) async {
    final wake = Completer<void>();
    void notify() {
      if (!wake.isCompleted) wake.complete();
    }

    signal.addListener(notify);
    try {
      await Future.any([
        wake.future,
        Future<void>.delayed(_handoverPoll),
      ]);
    } finally {
      signal.removeListener(notify);
    }
  }

  static Future<bool> _optimizeBusy() async =>
      DbOptimize.blocksSync || await DbOptimize.isProcessingPersisted();

  /// 시작하지 못한 이유를 작업 로그(WorkLog)에 닫힌 이유 코드로 남긴다. 개인정보·계정·경로는 넣지 않는다.
  static Future<void> _logStartBlocked(
    _DrainAttempt attempt, {
    required int waiting,
    bool stopped = false,
  }) async {
    final result = stopped
        ? WorkResult.interrupted
        : _startBlockWorkResult(attempt);
    try {
      await WorkLog.track(
        WorkCategory.sync,
        WorkStage.prepareRaw,
        () async {},
        result: (_) => result,
        counts: (_) => WorkCounts(
          waiting: result == WorkResult.failed ? 0 : waiting,
          failed: result == WorkResult.failed ? waiting : 0,
        ),
      );
    } catch (_) {}
  }

  static WorkResult _startBlockWorkResult(_DrainAttempt attempt) {
    switch (attempt.block) {
      case _DrainBlock.optimize:
      case _DrainBlock.otherWork:
      case _DrainBlock.dbClosed:
      case _DrainBlock.none:
        return WorkResult.deferred;
      case _DrainBlock.localAccess:
        return switch (attempt.localAccess) {
          LocalAccessBlock.updateRequired => WorkResult.deferred,
          LocalAccessBlock.noticeRequired => WorkResult.waitingConsent,
          LocalAccessBlock.noOfficialAccount ||
          LocalAccessBlock.accountChangePending => WorkResult.waitingAuth,
          LocalAccessBlock.ownerEmpty ||
          LocalAccessBlock.ownerQuarantined => WorkResult.failed,
          LocalAccessBlock.unknown || null => WorkResult.waitingConnection,
        };
      case _DrainBlock.failure:
        final error = attempt.error;
        if (error is AuthFenceWait &&
            const {
              'auth_session_mismatch',
              'transition_pending',
              'preparation_unverified',
            }.contains(error.code)) {
          return WorkResult.waitingAuth;
        }
        return WorkResult.failed;
    }
  }

  /// 최적화가 끝난·오류 난 뒤 보류한 drain 을 한 번 시작한다. 실제로 시작했을 때만 true.
  /// [prefer]는 정리가 오래 걸려 기다림을 포기한 사용자의 고른 신고다 — 정리가 끝난 뒤 먼저 확인한다.
  static Future<bool> runDeferredDrain({
    required LocalCaptureJudge sharing,
    Set<String> prefer = const {},
  }) async {
    if (!await DbOptimize.isDrainDeferred()) return true;
    return drainIfPending(sharing: sharing, prefer: prefer);
  }

  static Future<_DrainAttempt> _drainIfPending({
    bool backgroundWorker = false,
    required LocalCaptureJudge sharing,
    LocalAccessBlock? localAccessBlock,
  }) async {
    final deadline = DateTime.now().add(const Duration(minutes: 6));
    if (isRunning || SyncEngine.isRunning) {
      // 같은 엔진의 목록 동기화가 personal_sync 자리를 쥐고 있다. 끝난 뒤 이어서 확인한다.
      return const _DrainAttempt.blocked(_DrainBlock.otherWork);
    }
    // DB 최적화가 실제로 신고를 처리하는 동안만 뒤로 미룬다(명세 7-3).
    // (소유권을 잡기 전 drainIfPending() 에서 이미 판단했다. 여기서 한 번 더 막아 경합에 대비한다.)
    // 별도 엔진에서는 메모리 상태가 보이지 않으므로 영속 표시도 본다(명세 7-4).
    if (DbOptimize.blocksSync || await DbOptimize.isProcessingPersisted()) {
      SyncEngine.emitLog(DbOptimizeState.deferLogLine);
      DbOptimize.drainStarter = () =>
          StandaloneAutoSyncService.runDeferredDrain(sharing: sharing);
      await DbOptimize.markDrainDeferred();
      return const _DrainAttempt.blocked(_DrainBlock.optimize);
    }
    if (SyncEngine.localAccessAllowed != null &&
        !await SyncEngine.localAccessAllowed!()) {
      return _DrainAttempt.blocked(
        _DrainBlock.localAccess,
        localAccess: localAccessBlock,
      );
    }
    SyncEngine.beginOperation();
    _running.value = true;
    _singleFetchChanges = [];
    bool didAnyWork = false;
    bool completedAll = false;
    bool didIncremental = false;
    final attempted = <String>{};
    var consecutiveItemFailures = 0;
    final consecutiveForbiddenReports = <String>[];
    // 이번 drain 에서 이미 목록을 받은 연도 묶음(연도를 모르는 번호는 전체 목록 = null). 같은 묶음은 한 번만 받는다.
    final checkedYears = <String>{};
    bool fgsAcquired = false;
    bool preflightDone = false;
    Object? primary;
    try {
      final prefs = await SharedPreferences.getInstance();

      while (true) {
        if (backgroundWorker && DateTime.now().isAfter(deadline)) break;
        await SyncOperationAdmission.checkOwnership();
        if (SyncEngine.stopRequested) break; // 큐는 그대로 — 다음 drain 에서 이어 감
        await prefs.reload();
        // Picked numbers go first, also from outside native's oldest-200 window.
        await PrefsInbox.synchronize(
          prefs,
          PrefsInbox.queue,
          prefer: _requested,
        );
        final claim = StandalonePendingQueueStore.claim(
          prefs,
          prefer: {..._requested},
          exclude: attempted,
        );
        if (claim == null) {
          completedAll = StandalonePendingQueueStore.read(prefs).isEmpty;
          break;
        }

        // 첫 작업 직전에 FGS 가동 (큐가 비어 있으면 굳이 가동 안 함).
        if (!backgroundWorker && !fgsAcquired) {
          await SyncEngine.acquireFgs('개별 동기화 중...');
          fgsAcquired = true;
        }
        if (SyncEngine.stopRequested) break;
        didAnyWork = true;

        if (!preflightDone) {
          try {
            await LocalDbService.requireAccountChangeComplete();
            await SyncEngine.flushPendingUploadBeforeSync();
            preflightDone = true;
          } catch (e) {
            SyncEngine.emitLog('이전에 올리지 못한 공유 자료가 남아 있어 개별 동기화를 시작하지 않았어요: $e');
            break; // 큐는 남겨 두고 다음 실행에서 다시 확인한다.
          }
        }

        // 큐 맨 앞 항목을 꺼내 처리 — 큐에서 제거는 성공 확인 후에만!
        // (앱이 처리 도중 죽으면 항목이 큐에 남아 다음 drain 에서 재시도)
        final spp = claim.reportNumber;
        attempted.add(spp);

        var result = await _tryFetchSingle(spp, sharing: sharing);

        // 네트워크 일시 오류 → 큐 유지하고 drain 종료 (네트워크 복구 후 다음 launch 재시도)
        // C_NO 가 DB 에 있는데도 errno=104 등으로 실패한 경우 증분 fallback 으로 빠지면 안 됨.
        if (result == _FetchResult.networkError) {
          SyncEngine.emitLog(
            httpStatusMessage(
              '대기 중인 신고 확인을 멈췄어요. 대기 목록은 그대로 남아 있어요: $spp',
              _outcomes[spp]?.httpStatus,
            ),
          );
          break;
        }

        // DB 미발견 → 그 신고번호의 접수 연도 목록만 받아 증분한다(연도 묶음마다 이번 drain 에서 1회).
        // 번호 형식이 아니라 연도를 모르면 전체 목록으로 1회.
        final years = StandaloneApiService.reportNumberYears(spp);
        final yearsKey = years == null
            ? 'all'
            : (years.toList()..sort()).join(',');
        if (result == _FetchResult.notInDb &&
            !checkedYears.contains('all') &&
            checkedYears.add(yearsKey)) {
          // 목록 동기화의 beginOperation 이 중지 표시를 지우기 전에 확인한다.
          if (SyncEngine.stopRequested ||
              (backgroundWorker && DateTime.now().isAfter(deadline))) {
            break;
          }
          await SyncOperationAdmission.checkOwnership();
          didIncremental = true;
          SyncEngine.emitLog(
            years == null
                ? '새 신고와 변경된 신고를 한 번 더 확인해요.'
                : '${yearsKey.replaceAll(',', '·')}년 목록에서 새 신고와 변경된 신고를 한 번 더 확인해요.',
          );
          try {
            final sync = await SyncEngine.start(
              fullSync: false,
              backgroundWorker: backgroundWorker,
              sharing: sharing,
              listYears: years,
              // 알림이 가리킨 신고를 찾을 때까지는 목록 읽기를 멈추지 않는다.
              listTargets: {spp},
            );
            if (sync.failed ||
                sync.busy ||
                sync.cancelled ||
                !sync.listComplete) {
              _displayHttpStatuses[spp] = sync.httpStatuses;
              SyncEngine.emitLog(
                httpStatusMessage(
                  '확인을 끝내지 못했어요. 대기 목록은 그대로 남겨 둬요.',
                  null,
                  statuses: sync.httpStatuses,
                ),
              );
              break;
            }
            // 증분 후 DB 에 들어왔을 가능성 → 한 번 더 개별 시도
            result = await _tryFetchSingle(spp, sharing: sharing);
            // 증분 후 재시도에서도 네트워크 오류면 큐 유지하고 종료
            if (result == _FetchResult.networkError) {
              SyncEngine.emitLog(
                httpStatusMessage(
                  '다시 확인하다 네트워크 오류가 났어요. 대기 목록은 그대로 남아 있어요: $spp',
                  _outcomes[spp]?.httpStatus,
                ),
              );
              break;
            }
          } catch (e) {
            final notice = officialFailureMessage(
              e,
              fallback: '새 신고 확인에 실패했어요. 잠시 뒤 다시 시도해 주세요.',
            );
            if (isOfficialIosFailure(e)) {
              // 아이폰의 공식 연결 실패: 어떤 이유로 멈췄는지 결과 안내에 남기고 큐는 그대로 둔다.
              _record(
                spp,
                SingleSyncOutcome.failed(
                  SingleSyncFailure.connection,
                  notice: notice,
                  officialFailure: e,
                ),
              );
            }
            SyncEngine.emitLog(notice);
            break;
          }
        }

        if (SyncEngine.stopRequested ||
            (backgroundWorker && DateTime.now().isAfter(deadline))) {
          break;
        }
        await SyncOperationAdmission.checkOwnership();
        if (result != _FetchResult.success) {
          if (result == _FetchResult.notInDb) {
            _record(
              spp,
              const SingleSyncOutcome.failed(SingleSyncFailure.notFound),
            );
          }
          if (result == _FetchResult.forbidden) {
            consecutiveForbiddenReports.add(spp);
          } else {
            consecutiveForbiddenReports.clear();
          }
          consecutiveItemFailures++;
          final allForbiddenAtLimit =
              consecutiveItemFailures >= _maxConsecutiveItemFailures &&
              consecutiveForbiddenReports.length == consecutiveItemFailures;
          if (result == _FetchResult.forbidden && !allForbiddenAtLimit) {
            _record(
              spp,
              const SingleSyncOutcome.failed(
                SingleSyncFailure.other,
                httpStatus: 403,
              ),
            );
          }
          if (consecutiveItemFailures >= _maxConsecutiveItemFailures) {
            _lastRunItemFailureLimit = true;
            if (allForbiddenAtLimit) {
              // 처음 두 건만으로 로그인 문제라 단정하지 않는다. 세 건 모두 거부된 뒤 안내를 바꾼다.
              for (final number in consecutiveForbiddenReports) {
                _record(
                  number,
                  const SingleSyncOutcome.failed(
                    SingleSyncFailure.login,
                    httpStatus: 403,
                  ),
                );
              }
              SyncEngine.emitLog(
                httpStatusMessage(
                  '안전신문고가 신고 $consecutiveItemFailures건의 조회를 연달아 거부해 확인을 멈췄어요. 다시 로그인한 뒤 확인해 주세요. 대기 목록은 그대로 남아 있어요.',
                  403,
                ),
              );
            } else {
              SyncEngine.emitLog(
                '신고 $consecutiveItemFailures건을 연달아 확인하지 못해 이번 확인을 멈췄어요. 대기 목록에 남겨 두고 다음에 다시 확인해요.',
              );
            }
            break;
          }
          SyncEngine.emitLog('이 신고는 대기 목록에 남겨 두고 다음 신고를 확인해요.');
          continue;
        }
        consecutiveItemFailures = 0;
        consecutiveForbiddenReports.clear();
        if (SyncEngine.stopRequested) break;
        await StandalonePendingQueueStore.acknowledge(prefs, claim);
        // 다음 iteration 으로 → drain 도중 Kotlin 이 추가한 항목까지 처리.
      }

      // 큐 지정 크롤링 끝의 촬영 시각 재시도(서버 _process_and_save_results 와 같음).
      // 증분 fallback 을 탔으면 그 동기화 끝에서 이미 했다.
      if (preflightDone &&
          didAnyWork &&
          !didIncremental &&
          !LocalDbService.closeRequested) {
        final photo = await SyncEngine.backfillMissingPhotos();
        MaintenanceService.backfillLogLines(photo).forEach(SyncEngine.emitLog);
      }

      if (preflightDone) await SyncEngine.uploadCapturedAfterSync();

      // 개별 fetch 변경사항 일괄 emit
      if (_singleFetchChanges.isNotEmpty) {
        await SyncEngine.emitChanges(_singleFetchChanges);
      }
    } catch (error) {
      primary = error;
      if (stopsOfficialIosRun(error)) completedAll = false;
      rethrow;
    } finally {
      _lastRunStopped =
          (primary != null && stopsOfficialIosRun(primary)) ||
          SyncEngine.stopRequested ||
          (backgroundWorker && DateTime.now().isAfter(deadline));
      _running.value = false;
      // CrawlScreen 의 'sync 진행 중' 인디케이터 해제 신호.
      // (개별 fetch 는 SyncEngine.start() 를 거치지 않으므로 done 이벤트가 자동 emit 안 됨.)
      if (didAnyWork) {
        SyncEngine.emitDone(
          completedAll ? '개별 동기화를 마쳤어요' : '개별 동기화를 잠시 미뤘어요 (대기 목록은 그대로)',
        );
      }
      if (fgsAcquired) {
        await awaitOfficialIosCleanup(SyncEngine.releaseFgs, primary: primary);
      }
    }
    // 소유권을 잡고 실제 작업을 시작한 뒤에만 true — 보류 표시는 이때 지운다.
    return const _DrainAttempt.started();
  }

  /// 신고번호로 DB 조회 → C_NO 있으면 상세 API 개별 호출 + upsert.
  ///
  /// 반환:
  ///   - success      : 정상 처리 (큐 제거)
  ///   - notInDb      : C_NO 모름 → 증분 fallback 트리거
  ///   - itemFailure  : 상세 한 건 실패 (큐 유지, 다음 신고)
  ///   - networkError : 연결·로그인·429 대기 소진·저장소 불가 (큐 유지, drain 종료)
  ///
  /// 답변 알림에 대한 갱신 요청이므로 종결여부와 무관하게 항상 크롤링.
  /// 실제 저장 변경만 알린다. 변화 없는 조회도 큐를 완료 처리하고 로그·done 으로 완료를 알린다.
  static Future<_FetchResult> _tryFetchSingle(
    String reportNumber, {
    required LocalCaptureJudge sharing,
  }) async {
    _displayHttpStatuses.remove(reportNumber);
    SyncEngine.emitLog('개별 동기화: $reportNumber 확인 중...');
    final existing = await LocalDbService.getReportByNumber(reportNumber);
    if (existing == null || existing.id.isEmpty) {
      SyncEngine.emitLog('개별 동기화: $reportNumber 신고를 휴대폰에서 찾지 못했어요.');
      return _FetchResult.notInDb;
    }
    final beforeStatus = existing.status;
    try {
      SyncEngine.emitLog('상세 내용을 받는 중 (ID=${existing.id})');
      final community = await SyncEngine.openCommunitySession();
      final localDraft = await LocalCaptureDraft.beforeFetch(
        sharing: sharing,
        store: community.store,
        projectNamespace: community.projectNamespace,
      );
      final fetched = await StandaloneApiService.fetchReportDetail(existing.id);
      await SyncOperationAdmission.checkOwnership();
      // 증분·rebuild 와 같은 함수로 capture+저장한다. 재로그인 재시도 경로가
      // 같은 건을 두 번 불러도 두 번째는 동일 내용이라 이벤트가 생기지 않는다.
      // 알림 단건도 원본 표·파일에 저장한다(원본 출처 'notification', 명세 1-3).
      if (SyncEngine.stopRequested) return _FetchResult.networkError;
      SavedDetail saved;
      try {
        saved = await SyncEngine.captureAndSaveDetail(
          cNo: existing.id,
          item: <String, dynamic>{},
          detail: fetched.result,
          envelope: fetched.envelope,
          rawSource: 'notification',
          trigger: 'realtime',
          tracker: CaptureTracker(),
          communityStore: community.store,
          retryFile: community.retryFile,
          projectNamespace: community.projectNamespace,
          localDraft: localDraft,
          isCancelled: () => SyncEngine.stopRequested,
        );
      } on CaptureStoreUnavailable catch (e) {
        SyncEngine.emitLog(
          '휴대폰 저장소 오류로 대기 중인 신고 확인을 멈췄어요. 대기 목록은 그대로 남아 있어요: $reportNumber → $e',
        );
        _record(
          reportNumber,
          const SingleSyncOutcome.failed(SingleSyncFailure.storage),
        );
        return _FetchResult.networkError;
      } on DetailFailed catch (e) {
        SyncEngine.emitLog(
          userErrorMessage(e, fallback: '신고를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
        );
        _record(
          reportNumber,
          const SingleSyncOutcome.failed(SingleSyncFailure.other),
        );
        return _FetchResult.itemFailure;
      }
      final report = saved.report;
      final duplicateRefresh =
          await DuplicateProjectionService.refreshDuplicateGroups(
            await LocalDbService.db,
            trackChanges: true,
          );
      // 일반 동기화의 _trackChange 와 같은 저장 결과·분류를 쓴다.
      // 상태가 같아도 답변·처분 등의 변경은 알리고, 동일 응답 재조회는 이력을 늘리지 않는다.
      String? changeType;
      if (saved.saved.isNew || saved.saved.changed) {
        changeType = saved.saved.isNew
            ? ChangeType.newReport
            : beforeStatus != report.status
            ? ChangeType.statusChanged
            : ChangeType.contentChanged;
        _singleFetchChanges.add(
          SyncEngine.reportToChangeMap(
            report,
            changeType,
            syncedAt: saved.saved.syncedAt,
          ),
        );
      }
      _singleFetchChanges.addAll(
        (duplicateRefresh['changes'] as List? ?? const [])
            .whereType<Map<String, dynamic>>(),
      );
      SyncEngine.emitLog(
        '확인했어요: $reportNumber → ${changeType ?? '변경 없음'} (상태=${report.status})',
      );
      _record(
        reportNumber,
        SingleSyncOutcome.done(changed: changeType != null),
      );
      return _FetchResult.success;
    } on TokenExpiredException catch (e) {
      // 재로그인이 필요한 상태 — 큐를 지우면 이 신고를 영영 놓친다. 큐를 보존하고 멈춘다.
      SyncEngine.emitLog(
        httpStatusMessage(
          '다시 로그인해야 해서 대기 중인 신고 확인을 멈췄어요. 대기 목록은 그대로 남아 있어요: $reportNumber',
          errorHttpStatus(e),
        ),
      );
      _record(
        reportNumber,
        SingleSyncOutcome.failed(
          SingleSyncFailure.login,
          httpStatus: errorHttpStatus(e),
        ),
      );
      return _FetchResult.networkError;
    } on AuthTemporarilyUnavailableException catch (e) {
      // OfficialRateLimitedException(429 대기 소진)도 이 타입이다. 다음 항목으로 넘기지 않는다.
      SyncEngine.emitLog(
        httpStatusMessage(
          '안전신문고에 연결하지 못해 대기 중인 신고 확인을 멈췄어요. 대기 목록은 그대로 남아 있어요: $reportNumber',
          errorHttpStatus(e),
        ),
      );
      _record(
        reportNumber,
        SingleSyncOutcome.failed(
          SingleSyncFailure.connection,
          httpStatus: errorHttpStatus(e),
        ),
      );
      return _FetchResult.networkError;
    } on SocketException catch (e) {
      SyncEngine.emitLog(
        httpStatusMessage('네트워크 오류가 났어요: $reportNumber', errorHttpStatus(e)),
      );
      _record(
        reportNumber,
        SingleSyncOutcome.failed(
          SingleSyncFailure.connection,
          httpStatus: errorHttpStatus(e),
        ),
      );
      return _FetchResult.networkError;
    } on TimeoutException catch (e) {
      SyncEngine.emitLog('응답이 늦어 시간이 초과됐어요: $reportNumber');
      _record(
        reportNumber,
        SingleSyncOutcome.failed(
          SingleSyncFailure.connection,
          httpStatus: errorHttpStatus(e),
        ),
      );
      return _FetchResult.networkError;
    } on http.ClientException catch (e) {
      SyncEngine.emitLog(
        httpStatusMessage('네트워크 오류가 났어요: $reportNumber', errorHttpStatus(e)),
      );
      _record(
        reportNumber,
        SingleSyncOutcome.failed(
          SingleSyncFailure.connection,
          httpStatus: errorHttpStatus(e),
        ),
      );
      return _FetchResult.networkError;
    } catch (e) {
      if (isOfficialIosFailure(e)) {
        // 아이폰의 공식 연결 실패는 항목 실패로 낮추지 않는다. 이 신고의 결과 안내에 이유를 남기고
        // 다음 신고로 넘어가지 않는다(대기 목록은 그대로).
        final notice = officialFailureMessage(e, fallback: '');
        SyncEngine.emitLog(notice);
        _record(
          reportNumber,
          SingleSyncOutcome.failed(
            SingleSyncFailure.connection,
            notice: notice,
            officialFailure: e,
          ),
        );
        return stopsOfficialIosRun(e)
            ? _FetchResult.networkError
            : _FetchResult.itemFailure;
      }
      // 401·419는 즉시 로그인 안내. 포털 403은 항목 실패로 남기고 연속 상한에서 판단한다.
      if (e is OfficialApiException && e.requiresImmediateLogin) {
        SyncEngine.emitLog(
          httpStatusMessage(
            '다시 로그인해야 해서 대기 중인 신고 확인을 멈췄어요. 대기 목록은 그대로 남아 있어요.',
            e.httpStatus,
          ),
        );
        _record(
          reportNumber,
          SingleSyncOutcome.failed(
            SingleSyncFailure.login,
            httpStatus: errorHttpStatus(e),
          ),
        );
        return _FetchResult.networkError;
      }
      if (e is NetworkRequestException || e is TlsException) {
        SyncEngine.emitLog(
          httpStatusMessage('네트워크 오류가 났어요: $reportNumber', errorHttpStatus(e)),
        );
        _record(
          reportNumber,
          SingleSyncOutcome.failed(
            SingleSyncFailure.connection,
            httpStatus: errorHttpStatus(e),
          ),
        );
        return _FetchResult.networkError;
      }
      SyncEngine.emitLog(
        userErrorMessage(e, fallback: '신고를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
      );
      if (e is OfficialApiException && e.httpStatus == 403) {
        // 상한 판단 전에 other를 알리면 세 번째 403의 선택 안내가 너무 일찍 끝난다.
        return _FetchResult.forbidden;
      }
      _record(
        reportNumber,
        SingleSyncOutcome.failed(
          SingleSyncFailure.other,
          httpStatus: errorHttpStatus(e),
        ),
      );
      return _FetchResult.itemFailure;
    }
  }

  /// 수동 초기화 용도.
  static Future<void> clearPending() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(AppPrefsKeys.standalonePendingReports);
  }
}
