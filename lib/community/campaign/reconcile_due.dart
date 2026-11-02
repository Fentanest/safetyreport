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

/// 요청 모양에 적용되는 하한 (V3-1): chain은 `wait_account` 포함, device-only는 제외.
DateTime runnableFloor(DueState s, DateTime now, {required bool deviceOnly}) {
  var t = now.toUtc();
  t = _max(t, s.serverBackoffMs);
  t = _max(t, s.waitAnyMs);
  if (!deviceOnly) t = _max(t, s.waitAccountMs);
  return t;
}

Due computeDue(DueState s, DateTime now, {required bool uploadPause}) {
  if (s.terminal) return const NoDue();
  if (uploadPause) return const WaitExternalDue('upload_resume');
  if (s.corrupt) return const BlockedDue('corrupt');
  if (!s.committedOpen) return const NoDue();
  if (s.runnable.isEmpty) return const BlockedDue('reconcile_stopped');
  // 5. 열린 K
  final openShape = s.openRequestDeviceOnly;
  if (openShape != null) {
    return RunnableAt(runnableFloor(s, now, deviceOnly: openShape));
  }
  // 6. 순회 중
  if (s.midTraversal && s.runnable.contains(ReconcileScope.account)) {
    return RunnableAt(runnableFloor(s, now, deviceOnly: false));
  }
  // 7. 새 순회/새 요청: 모양의 하한 + poll
  final deviceOnly = requestShapeFor(s.runnable) == RequestShape.deviceOnly;
  final floor = runnableFloor(s, now, deviceOnly: deviceOnly);
  return RunnableAt(_max(floor, s.pollNextMs));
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
