// M1d due 계산 (addendum v2 V2-7.3 + addendum v3 V3-1).
//
// 대기 하한은 내구 하한 여러 개의 **max** 하나로 합성한다. Step의 `Wait`와
// owner due 재조회(`nextReconcileDue`)는 이 파일의 같은 함수(`computeDue`)를
// 쓴다(I-D47). 일반 poll 행이 EmptyTail Wait를 가릴 수 없다.
library;

import 'campaign_store.dart';
import 'reconcile_attempt_view.dart';
import 'reconcile_decide.dart';
import 'reconcile_model.dart';
import 'reconcile_rec_store.dart';
import 'run_key.dart';
import 'package:sqflite/sqflite.dart';

/// due 계산 입력 (영속 상태의 스냅샷).
class DueState {
  const DueState({
    required this.terminal,
    required this.committedOpen,
    required this.corrupt,
    required this.runnable,
    required this.openRequestDeviceOnly,
    required this.midTraversal,
    this.serverBackoffMs,
    this.waitAnyMs,
    this.waitAccountMs,
    this.pollNextMs,
  });

  final bool terminal;

  /// §AD4 입력 조건(열린 attempt 일치 + commit_acked + fix) 성립.
  final bool committedOpen;
  final bool corrupt;
  final Set<ReconcileScope> runnable;

  /// 열린 K(prepared|sent)가 있으면 그 요청 모양(device-only 여부), 없으면 null.
  final bool? openRequestDeviceOnly;

  /// account 순회 중(열린 trav + next_cursor 존재).
  final bool midTraversal;
  final int? serverBackoffMs;
  final int? waitAnyMs;
  final int? waitAccountMs;
  final int? pollNextMs;
}

DateTime _max(DateTime a, int? ms) {
  if (ms == null) return a;
  final b = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  return b.isAfter(a) ? b : a;
}

/// 다음에 보낼 요청의 종류 (addendum v4 V4-1.1).
enum RequestKind { resend, nextPage, newRequest }

/// `planNext`의 결과: 요청 계획이거나 그 자리에서 정해지는 due.
class NextPlan {
  const NextPlan.request(this.kind, this.deviceOnly) : fixed = null;
  const NextPlan.fixed(Due this.fixed)
      : kind = null,
        deviceOnly = false;
  final RequestKind? kind;
  final bool deviceOnly;
  final Due? fixed;
  bool get isRequest => kind != null;
}

/// P1~P8 (addendum v4 V4-1.1). due와 Step 입구가 **같은** 함수를 쓴다.
NextPlan planNext(DueState s, {required bool uploadPause}) {
  if (s.terminal) return const NextPlan.fixed(NoDue()); // P1
  if (uploadPause) return const NextPlan.fixed(WaitExternalDue('upload_resume')); // P2
  if (s.corrupt) return const NextPlan.fixed(BlockedDue('corrupt')); // P3
  if (!s.committedOpen) return const NextPlan.fixed(NoDue()); // P4
  if (s.runnable.isEmpty) return const NextPlan.fixed(BlockedDue('reconcile_stopped')); // P5
  final openShape = s.openRequestDeviceOnly;
  if (openShape != null) {
    return NextPlan.request(RequestKind.resend, openShape); // P6
  }
  if (s.midTraversal && s.runnable.contains(ReconcileScope.account)) {
    return const NextPlan.request(RequestKind.nextPage, false); // P7
  }
  final deviceOnly = requestShapeFor(s.runnable) == RequestShape.deviceOnly;
  return NextPlan.request(RequestKind.newRequest, deviceOnly); // P8
}

/// 요청이 실제로 나갈 수 있는 최초 시각 (addendum v4 V4-1.2).
/// B=server_backoff, A=wait_any 는 모든 요청, WA=wait_account 는 accountChain만,
/// P=poll 은 **newRequest에만**.
DateTime eligibleAt(DueState s, NextPlan plan, DateTime now) {
  assert(plan.isRequest);
  var t = now.toUtc();
  t = _max(t, s.serverBackoffMs);
  t = _max(t, s.waitAnyMs);
  if (!plan.deviceOnly) t = _max(t, s.waitAccountMs);
  if (plan.kind == RequestKind.newRequest) t = _max(t, s.pollNextMs);
  return t;
}

Due computeDue(DueState s, DateTime now, {required bool uploadPause}) {
  final plan = planNext(s, uploadPause: uploadPause);
  if (!plan.isRequest) return plan.fixed!;
  return RunnableAt(eligibleAt(s, plan, now));
}

/// 영속 행에서 [DueState]를 읽는다 (한 tx executor 위, 읽기 전용).
Future<DueState?> readDueState(
  CampaignStore store,
  CampaignRunKey key,
  DatabaseExecutor ex,
) async {
  final snap = await readAttemptSnapshot(store, key, ex);
  if (snap == null) return null;
  final run = key.stableId;
  final rec = RecStore(ex);
  final a = snap.attemptSeq;
  final committedOpen = snap.nonTerminal &&
      snap.openMatchesRun &&
      snap.committed &&
      snap.fix != null;
  final corrupt = (await rec.get(run, 0, 'corrupt')) != null;
  final acct = ScopeState.fromJson(await rec.get(run, a, 'scope:account'));
  final dev = ScopeState.fromJson(await rec.get(run, a, 'scope:device'));
  final devTrack = DevState.fromJson(await rec.get(run, a, 'dev'));
  final runnable = runnableScopes(account: acct, device: dev, dev: devTrack);
  final curRid = await rec.currentRequestId(run, a);
  bool? openShape;
  if (curRid != null) {
    final k = await rec.readRequest(run, a, curRid);
    if (k != null && k.phase.isOpen) openShape = k.deviceOnly;
  }
  final cursor = await rec.get(run, a, 'cursor');
  final mid = cursor != null &&
      cursor['open'] == true &&
      cursor['next_cursor'] != null;
  int? ms(Map<String, Object?>? m, String k) => (m?[k] as num?)?.toInt();
  return DueState(
    terminal: snap.terminal,
    committedOpen: committedOpen,
    corrupt: corrupt,
    runnable: runnable,
    openRequestDeviceOnly: openShape,
    midTraversal: mid,
    serverBackoffMs: ms(await rec.get(run, 0, 'backoff'), 'until_ms'),
    waitAnyMs: ms(await rec.get(run, a, 'wait:any'), 'until_ms'),
    waitAccountMs: ms(await rec.get(run, a, 'wait:account'), 'until_ms'),
    pollNextMs: ms(await rec.get(run, a, 'poll'), 'next_ms'),
  );
}

/// `nextReconcileDue` — M1f가 반환을 저장하지 않고 재조회하는 owner due.
Future<Due> nextReconcileDue(
  CampaignStore store,
  CampaignRunKey key, {
  required DateTime now,
  required bool uploadPause,
  DatabaseExecutor? executor,
}) async {
  final ex = executor ?? store.db;
  final s = await readDueState(store, key, ex);
  if (s == null) return const NoDue();
  return computeDue(s, now, uploadPause: uploadPause);
}
