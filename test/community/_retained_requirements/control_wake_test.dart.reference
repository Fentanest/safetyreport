// R3: wake 논리 의도·ticket·영수증 (T14~T32, T39) + DbReset(T08/T09) + 상태표 열거.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_plan.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'control_harness.dart';

void main() {
  late CH h;
  setUp(() async => h = await CH.create());
  tearDown(() async => h.dispose());

  Future<Res> repair(Map<String, Object?> d) => repairDelivery(
    ledger: h.l,
    wm: h.wm,
    epoch: d['epoch'] as String,
    seq: d['seq'] as int,
    newRequestId: h.req,
    wallMs: () => h.wall,
  );

  test('정규화·합성: Ready/At/None, now만 이동한 Ready는 같은 의미(T26 기반)', () {
    final g = aggregateOwnerDue(
        [const OwnerDue.runnableAt(1000), const OwnerDue.runnableAt(5000), const OwnerDue.noWake()], 1001);
    expect(g.semantic, IntentSemantic.ready);
    expect(g.absDueMs, 1001);
    final g2 = aggregateOwnerDue([const OwnerDue.runnableAt(5000), const OwnerDue.runnableAt(3000)], 1001);
    expect([g2.semantic, g2.absDueMs], [IntentSemantic.at, 3000]);
    expect(aggregateOwnerDue([const OwnerDue.noWake()], 1).semantic, IntentSemantic.none);
    expect(aggregateOwnerDue([], 1).semantic, IntentSemantic.none);
  });

  test('T14 commitPlan→Apply 성공→응답 유실→조회/Repair×3: pendingEffects 0, 추가 enqueue 0', () async {
    await h.publishAt(h.wall + 30000);
    final d = await h.firstDelivery();
    final first = await repair(d);
    expect(first.status, 'Applied');
    expect(await h.l.pendingEffects(), isEmpty);
    for (var i = 0; i < 3; i++) {
      await repair(d);
    }
    expect(h.wm.enqueueCount, 1);
    expect(await h.l.pendingEffects(), isEmpty);
    expect(h.wm.calls.any((c) => c.contains('cancel') || c.contains('replace')), isFalse);
  });

  test('T15 intent/seq/Pending 생성 write 실패: 전부 없음 또는 전부 있음', () async {
    for (final table in ['intent', 'delivery']) {
      final x = await CH.create();
      await x.l.database.execute(
          "CREATE TRIGGER f BEFORE INSERT ON $table BEGIN SELECT RAISE(ABORT,'injected'); END");
      final p = await x.publishAt(x.wall + 1000);
      expect(p.finish.status, 'Fault');
      await x.restart();
      expect(await x.count('delivery'), 0, reason: table);
      expect((await x.l.snapshotControl())['next_seq'], 1, reason: 'seq-only 0');
      expect(await x.count('intent', where: "state='current'"), 0, reason: '부분 intent 0');
      await x.dispose();
    }
  });

  test('T16 Applying 영속→enqueue 전 kill→재시작: 동일 intent/abs_due, 동일 UUID 적용', () async {
    await h.publishAt(h.wall + 30000);
    final d = await h.firstDelivery();
    final b = await h.l.beginApply(d['epoch'] as String, d['seq'] as int, h.req());
    expect(b.status, 'ApplyGrant');
    final uuid = b.data['request_uuid'];
    final due = b.data['abs_due_ms'];
    await h.restart();
    final st = await h.firstDelivery();
    expect(st['state'], 'applying');
    final r = await repair(st);
    expect(r.status, 'Applied');
    expect(h.wm.enqueued.keys, [uuid]);
    expect(h.wm.enqueued[uuid]!['delay'], (due as int) - h.wall);
  });

  test('T17 enqueue 성공→receipt 전 kill→재시작: WorkInfo 발견, 추가 enqueue 0', () async {
    await h.publishAt(h.wall + 30000);
    final d = await h.firstDelivery();
    final b = await h.l.beginApply(d['epoch'] as String, d['seq'] as int, h.req());
    await h.wm.enqueueKeep(
        requestUuid: b.data['request_uuid'] as String,
        uniqueName: b.data['unique_name'] as String,
        delayMs: 1,
        input: const {});
    await h.restart();
    final r = await repair(await h.firstDelivery());
    expect(r.status, 'Applied');
    expect(h.wm.enqueueCount, 1);
  });

  test('T18 abs_due=30, Applying 중단, Clock(31): abs_due=30 유지, delay=0, +30 재부여 0', () async {
    h.wall = 20;
    await h.publishAt(30);
    final d = await h.firstDelivery();
    await h.l.beginApply(d['epoch'] as String, d['seq'] as int, h.req());
    h.wall = 31;
    await h.restart();
    await repair(await h.firstDelivery());
    final call = h.wm.calls.singleWhere((c) => c.startsWith('enqueue:'));
    expect(call.endsWith(':0'), isTrue, reason: call);
    expect((await h.l.rows('intent')).single['abs_due_ms'], 30);
  });

  test('T19 WM terminal/no-claim: 새 delivery seq/UUID만, 같은 intent.abs_due', () async {
    await h.publishAt(h.wall + 60000);
    final d = await h.firstDelivery();
    h.wm.obsOf = (_) => WorkObs.cancelled;
    final r = await repair(d);
    expect(r.status, 'NewDelivery');
    final all = await h.l.rows('delivery', args: null);
    expect(all.length, 2);
    expect(all[0]['state'], 'finished');
    expect(all[0]['finish_reason'], 'not_delivered');
    expect(all[1]['intent_id'], all[0]['intent_id']);
    expect(all[1]['request_uuid'], isNot(all[0]['request_uuid']));
    expect((await h.l.rows('intent')).single['abs_due_ms'], h.wall + 60000);
  });

  test('T20 due=1000→wake 1001→Claim→입구: Ready 정규화, REPLACE/cancel 0, 첫 유닛 도달', () async {
    h.wall = 900;
    await h.publishAt(1000);
    final d = await h.firstDelivery();
    await repair(d);
    h.wall = 1001;
    final c = await h.l.claimDelivery(
        epoch: d['epoch'] as String,
        seq: d['seq'] as int,
        requestUuid: d['request_uuid'] as String,
        dbUuid: 'dbA',
        requestId: h.req());
    expect(c.status, 'Claimed');
    final handle = c.data['handle'] as String;
    expect((await h.l.enterUnit(handle, h.req())).status, 'FirstExecutionGrant');
    final unit = await h.running(unit: 'U-R', parent: handle);
    expect(await h.pstate(unit), 'running', reason: '첫 U-R 도달');
    expect(h.wm.calls.where((x) => x.contains('replace') || x.contains('cancel')), isEmpty);
    expect(h.wm.enqueueCount, 1, reason: '입구에서 이 ticket을 다시 적용하지 않는다');
  });

  test('T21 Claim이 enqueue receipt보다 먼저 도착→late Applied: Claimed 후퇴 0', () async {
    await h.publishAt(h.wall);
    final d = await h.firstDelivery();
    await h.l.beginApply(d['epoch'] as String, d['seq'] as int, h.req());
    final c = await h.l.claimDelivery(
        epoch: d['epoch'] as String, seq: d['seq'] as int,
        requestUuid: d['request_uuid'] as String, dbUuid: 'dbA', requestId: h.req());
    expect(c.status, 'Claimed');
    final late = await h.l.recordApplied(d['epoch'] as String, d['seq'] as int, h.req());
    expect(late.status, 'NoEffect');
    expect((await h.firstDelivery())['state'], 'claimed');
  });

  test('T22 duplicate Claim/foreground/다른 engine: 한 active driver 또는 coalesced, body grant 1', () async {
    await h.publishAt(h.wall);
    final d = await h.firstDelivery();
    Future<Res> claim(String rid) => h.l.claimDelivery(
        epoch: d['epoch'] as String, seq: d['seq'] as int,
        requestUuid: d['request_uuid'] as String, dbUuid: 'dbA', requestId: rid);
    final c1 = await claim('c1');
    expect(c1.status, 'Claimed');
    expect((await claim('c2')).status, 'AlreadyClaimed');
    final fg = await h.l.enterOrCoalesceDriver('fg', 'dbA');
    expect(fg.status, 'Coalesced');
    expect(await h.count('participant', where: "is_driver=1 AND state!='ended'"), 1);
    final ctl = await h.l.snapshotControl();
    expect((ctl['evaluation_req_seq'] as int) > (ctl['evaluation_done_seq'] as int), isTrue,
        reason: 'needs_evaluation 유지');
  });

  test('T23 현재 driver 진행 중→새 의도→old WM 효과 지연: 현재 engine 취소 0, 옛 전달 native 거절', () async {
    await h.publishAt(h.wall + 5000);
    final old = await h.firstDelivery();
    // 현재 driver 실행 중에 더 이른 새 의도가 게시된다
    final drv = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
    final handle = drv.data['handle'] as String;
    await h.l.enterUnit(handle, h.req());
    final p = await h.l.acquirePlanner(handle, h.req());
    final f = await h.l.finishDriverWithPlan(
        handle: handle, sampleReqSeq: p.data['req_seq'] as int,
        goal: PlanGoal(IntentSemantic.at, h.wall + 1000, 'c0'),
        sampleNowMs: h.wall, requestId: h.req(), attempt: 1);
    expect(f.status, 'Finished');
    expect((await h.l.rows('delivery', where: 'seq=?', args: [old['seq']])).single['state'], 'retired');
    final late = await h.l.claimDelivery(
        epoch: old['epoch'] as String, seq: old['seq'] as int,
        requestUuid: old['request_uuid'] as String, dbUuid: 'dbA', requestId: h.req());
    expect(late.status, 'RejectedObsolete');
    expect(h.wm.calls.where((c) => c.contains('cancel')), isEmpty);
    expect(await h.count('participant', where: "state!='ended' AND is_driver=1"), 0);
  });

  test('T24 old ticket callback이 새 driver 시작 뒤 Finish: 새 slot 불변', () async {
    final a = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
    final oldH = a.data['handle'] as String;
    await h.l.enterUnit(oldH, h.req());
    await h.l.finishDriverStopped(oldH, h.req());
    final b = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
    final newH = b.data['handle'] as String;
    await h.l.finishDriverStopped(oldH, h.req()); // late finish
    expect((await h.l.snapshotControl())['active_driver_handle'], newH);
    expect(await h.pstate(newH), 'reserved');
  });

  test('T25 WM 조회 실패 vs 없음 vs RUNNING vs FINISHED: 실패를 없음으로 오인 0', () async {
    await h.publishAt(h.wall + 5000);
    final d = await h.firstDelivery();
    h.wm.obsOf = (_) => WorkObs.queryFailed;
    var r = await repair(d);
    expect(r.status, 'ScheduleWait');
    expect(h.wm.enqueueCount, 0);
    // gate가 있으면 즉시 재시도하지 않는다 (조기 조회로 연장 0)
    final gate = (await h.firstDelivery())['retry_at_ms'];
    r = await repair(d);
    expect(r.status, 'GateWait');
    expect((await h.firstDelivery())['retry_at_ms'], gate);
    h.wall += 60000;
    h.wm.obsOf = (_) => WorkObs.running;
    r = await repair(await h.firstDelivery());
    expect(r.status, 'Applied');
    expect(h.wm.enqueueCount, 0);
    final x = await CH.create();
    await x.publishAt(x.wall + 5000);
    x.wm.obsOf = (_) => WorkObs.absent;
    final rr = await repairDelivery(
        ledger: x.l, wm: x.wm, epoch: (await x.firstDelivery())['epoch'] as String,
        seq: (await x.firstDelivery())['seq'] as int, newRequestId: x.req, wallMs: () => x.wall);
    expect(rr.status, 'Applied');
    expect(x.wm.enqueueCount, 1);
    await x.dispose();
  });

  test('T26 같은 Ready를 다른 now로 조회×3: 미소비 current 의도면 ticket/목표 증가 0', () async {
    await h.publishAt(null, ready: true);
    final ids = (await h.l.rows('intent')).length;
    final seq = (await h.l.snapshotControl())['next_seq'];
    for (var i = 1; i <= 3; i++) {
      h.wall += 500 * i;
      final d = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
      final handle = d.data['handle'] as String;
      await h.l.enterUnit(handle, h.req());
      // 소비되지 않은 Current(Ready)에 대한 재게시는 같은 실행 기회
      final cur = (await h.l.rows('intent', where: "state='current'")).single;
      expect(cur['semantic'], 'ready');
      await h.l.finishDriverStopped(handle, h.req());
    }
    expect((await h.l.rows('intent')).length, ids);
    expect((await h.l.snapshotControl())['next_seq'], seq);
  });

  test('T26b 계획 재게시: 도달한 목표→Ready는 동일 실행 기회(새 delivery 0), 더 이른 At은 새 의도', () async {
    h.wall = 100;
    await h.publishAt(150); // abs_due 150
    final seq0 = (await h.l.snapshotControl())['next_seq'];
    h.wall = 200; // 목표 도달
    final dr = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
    final handle = dr.data['handle'] as String;
    await h.l.enterUnit(handle, h.req());
    var p = await h.l.acquirePlanner(handle, h.req());
    // 같은 목표가 Ready로 관측: 기존 current 유지 (current는 아직 Pending이라 consumed 아님)
    await h.l.finishDriverWithPlan(
        handle: handle, sampleReqSeq: p.data['req_seq'] as int,
        goal: PlanGoal(IntentSemantic.ready, 200, 'c0'), sampleNowMs: 200,
        requestId: h.req(), attempt: 1);
    expect((await h.l.snapshotControl())['next_seq'], seq0, reason: '새 ticket 0');
    expect((await h.l.rows('intent')).single['abs_due_ms'], 150, reason: '기존 abs_due 유지');
  });

  test('T27 NoProgress/Yield 결과→retry_at 저장→조회/restart 반복: 비이동, Progress 뒤 재개', () async {
    Future<Res> out(String id, String kind) => h.l.recordUnitOutcome(
        dbUuid: 'dbA', unit: 'U-R', workIdentity: 'w1', outcomeId: id, kind: kind, requestId: h.req());
    final r1 = await out('o1', 'noProgress');
    final at = r1.data['retry_at'];
    expect(at, h.wall + 30000);
    h.wall += 5000;
    expect((await out('o1', 'noProgress')).data['retry_at'], at, reason: '같은 outcome 재생');
    await h.restart();
    expect(await h.l.unitLowerBound('dbA', 'U-R', 'w1'), at, reason: 'restart 비이동');
    final r2 = await out('o2', 'noProgress');
    expect(r2.data['retry_at'], h.wall + 60000, reason: 'capped backoff 2번째');
    final r3 = await out('o3', 'progress');
    expect(r3.data['retry_at'], isNull);
    expect(await h.l.unitLowerBound('dbA', 'U-R', 'w2'), isNull, reason: 'work_identity 다르면 이월 0');
    final y = await out('o4', 'yield');
    expect(y.data['retry_at'], h.wall + 30000);
  });

  test('T28 DueChange commit→plan 전 process death→다음 trigger: 재평가 요청 보존', () async {
    await h.l.requestEvaluation('ev1', dbUuid: 'dbA');
    final before = await h.l.snapshotControl();
    await h.restart();
    final after = await h.l.snapshotControl();
    expect((after['evaluation_req_seq'] as int) > (after['evaluation_done_seq'] as int), isTrue);
    expect(after['evaluation_req_seq'], greaterThan(before['evaluation_req_seq'] as int));
  });

  test('requestEvaluation: 동일 event 재생은 seq/due 불변, 기존 이른 의도는 뒤로 밀지 않음', () async {
    h.wall = 1000;
    await h.l.requestEvaluation('ev1', dbUuid: 'dbA');
    final c1 = await h.l.snapshotControl();
    h.wall = 5000;
    final again = await h.l.requestEvaluation('ev1', dbUuid: 'dbA');
    expect(again.data['replay'], true);
    final c2 = await h.l.snapshotControl();
    expect(c2['evaluation_req_seq'], c1['evaluation_req_seq']);
    expect(c2['evaluation_due_ms'], c1['evaluation_due_ms']);
    await h.l.requestEvaluation('ev2', dbUuid: 'dbA');
    expect((await h.l.snapshotControl())['evaluation_due_ms'], c1['evaluation_due_ms'],
        reason: '더 이른 기존 due 유지');
  });

  test('T29 plan A 지연→plan B 경합→A revoke→A 늦은 commit: A 늦은 게시 0', () async {
    final a = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
    final ah = a.data['handle'] as String;
    await h.l.enterUnit(ah, h.req());
    final pa = await h.l.acquirePlanner(ah, h.req());
    // 두 번째 driver(다른 engine)는 coalesced 이지만 planner 직렬화 자체도 확인
    expect((await h.l.acquirePlanner(ah, h.req())).status, 'Ok');
    final bd = await h.running(unit: 'planner-b');
    expect((await h.l.acquirePlanner(bd, h.req())).status, 'Busy');
    await h.l.revoke(ah, h.req());
    expect(await h.pstate(ah), 'fenced');
    expect((await h.l.acquirePlanner(bd, h.req())).status, 'Ok', reason: 'A revoke 뒤 B 진행');
    final late = await h.l.finishDriverWithPlan(
        handle: ah, sampleReqSeq: pa.data['req_seq'] as int,
        goal: PlanGoal(IntentSemantic.at, h.wall + 9, 'c0'), sampleNowMs: h.wall,
        requestId: h.req(), attempt: 1);
    expect(late.status, 'Revoked');
    expect(await h.count('intent'), 0);
    expect(await h.count('delivery'), 0);
  });

  test('§6.8 req_seq가 바뀌면 RetryPlan, 3회 소진은 고정 evaluation_due로 후속 예약', () async {
    final d = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
    final handle = d.data['handle'] as String;
    await h.l.enterUnit(handle, h.req());
    final p = await h.l.acquirePlanner(handle, h.req());
    final sample = p.data['req_seq'] as int;
    await h.l.requestEvaluation('x', dbUuid: 'dbA'); // active driver → coalesce, req_seq+1
    Future<Res> fin(int attempt) => h.l.finishDriverWithPlan(
        handle: handle, sampleReqSeq: sample, goal: const PlanGoal.none(),
        sampleNowMs: h.wall, requestId: h.req(), attempt: attempt);
    expect((await fin(1)).status, 'RetryPlan');
    expect((await fin(2)).status, 'RetryPlan');
    expect(await h.pstate(handle), 'running', reason: 'driver 유지');
    final last = await fin(3);
    expect(last.status, 'Finished');
    expect(last.data['exhausted'], true);
    expect(await h.pstate(handle), 'ended');
    final cur = (await h.l.rows('intent', where: "state='current'")).single;
    expect(cur['creation_reason'], 'evaluation');
    expect(cur['abs_due_ms'], (await h.l.snapshotControl())['evaluation_due_ms']);
    final ctl = await h.l.snapshotControl();
    expect((ctl['evaluation_req_seq'] as int) > (ctl['evaluation_done_seq'] as int), isTrue,
        reason: 'req_seq 미소비');
  });

  test('§6.8 정상 FinishPlan: done_seq=req_seq, 슬롯 해제, driver Ended, delivery Finished', () async {
    final d = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
    final handle = d.data['handle'] as String;
    await h.l.enterUnit(handle, h.req());
    final p = await h.l.acquirePlanner(handle, h.req());
    final f = await h.l.finishDriverWithPlan(
        handle: handle, sampleReqSeq: p.data['req_seq'] as int,
        goal: PlanGoal(IntentSemantic.at, h.wall + 100, 'c0'), sampleNowMs: h.wall,
        requestId: h.req(), attempt: 1);
    expect(f.status, 'Finished');
    final ctl = await h.l.snapshotControl();
    expect(ctl['evaluation_done_seq'], ctl['evaluation_req_seq']);
    expect(ctl['active_driver_handle'], isNull);
    expect(ctl['planner_handle'], isNull);
    expect(ctl['control_retry_count'], 0);
    expect(await h.pstate(handle), 'ended');
    expect(await h.count('delivery', where: "state='pending'"), 1);
  });

  test('§6.8 body 실패: retry_count+1, 고정 retry due(30s·2^(k-1) 상한 15분), Stop은 의무 보존', () async {
    h.wall = 0;
    for (var k = 1; k <= 3; k++) {
      final d = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
      final handle = d.data['handle'] as String;
      await h.l.enterUnit(handle, h.req());
      final f = await h.l.finishDriverFailure(handle, h.req(), 'dbA');
      expect(f.data['retry_count'], k);
    }
    final ctl = await h.l.snapshotControl();
    expect(ctl['control_retry_count'], 3);
    expect(backoffAt(0, 11, const ControlConfig()), 15 * 60 * 1000, reason: '상한');
    final d = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
    await h.l.enterUnit(d.data['handle'] as String, h.req());
    final before = (await h.l.snapshotControl())['evaluation_req_seq'] as int;
    await h.l.finishDriverStopped(d.data['handle'] as String, h.req());
    expect((await h.l.snapshotControl())['evaluation_req_seq'] as int, greaterThan(before));
  });

  test('T30 원장 장애(같은 process): Start/Write/Drain/Publish 모두 보수 거절, singleton reset 위장 0', () async {
    final handle = await h.running();
    await h.l.database.execute(
        "CREATE TRIGGER f BEFORE INSERT ON permit BEGIN SELECT RAISE(ABORT,'injected'); END");
    expect((await h.l.beginWrite(handle, h.req())).status, 'Fault');
    await h.l.database.execute('DROP TRIGGER f');
    expect(h.l.currentHealth, ControlHealth.fault);
    expect((await h.l.reserveUnit(requestId: h.req(), unit: 'U', dbUuid: 'dbA')).status, 'Fault');
    expect((await h.l.beginWrite(handle, h.req())).status, 'Fault');
    expect((await h.l.acquireStop('o', h.req())).status, 'Fault');
    expect((await h.l.drain('o', 'x')).status, 'Unknown');
    expect((await h.l.enterOrCoalesceDriver(h.req(), 'dbA')).status, 'Fault');
    expect((await h.l.finishDriverWithPlan(handle: handle, sampleReqSeq: 1, goal: const PlanGoal.none(), sampleNowMs: h.wall, requestId: h.req(), attempt: 1)).status, 'Fault');
    expect(h.l.currentHealth, ControlHealth.fault, reason: '읽기 한 번으로 복권 0');
    await h.restart();
    expect(h.l.currentHealth, ControlHealth.ready, reason: '새 boot만 복구');
  });

  test('T31 old P live+lock 유지→새 Q: lock 거절, 원장 초기화·Drained 0', () async {
    await h.l.close();
    final q = await h.lockBoot(FakeLock(false));
    expect(q.currentHealth, ControlHealth.cold);
    expect((await q.reserveUnit(requestId: 'r', unit: 'U', dbUuid: 'dbA')).status, 'Unavailable');
    expect((await q.drain('o', 'x')).status, 'Unavailable');
    await h.boot();
    expect((await h.l.snapshotControl())['bound_db_uuid'], 'dbA', reason: '원장 변화 0');
  });

  test('T32 P 종료→Q lock 확보: 정상 원장은 abs_due 보존, Claimed는 Finished(process_gone); 소실은 새 epoch', () async {
    await h.publishAt(h.wall + 7000);
    final d = await h.firstDelivery();
    final c = await h.l.claimDelivery(
        epoch: d['epoch'] as String, seq: d['seq'] as int,
        requestUuid: d['request_uuid'] as String, dbUuid: 'dbA', requestId: h.req());
    final handle = c.data['handle'] as String;
    await h.l.enterUnit(handle, h.req());
    final epoch1 = (await h.l.snapshotControl())['ledger_epoch'];
    await h.restart();
    expect(await h.pstate(handle), 'ended');
    expect(await h.state('participant', 'end_reason', 'handle', handle), 'process_gone');
    expect((await h.firstDelivery())['state'], 'finished');
    expect((await h.firstDelivery())['finish_reason'], 'process_gone');
    expect((await h.l.rows('intent')).single['abs_due_ms'], h.wall + 7000, reason: 'abs_due 보존');
    final ctl = await h.l.snapshotControl();
    expect(ctl['ledger_epoch'], epoch1);
    expect((ctl['evaluation_req_seq'] as int) > (ctl['evaluation_done_seq'] as int), isTrue);
    // 원장 실제 소실: lock 확보 뒤 새 epoch, 옛 epoch delivery 실행 0
    await h.l.close();
    await databaseFactoryFfi.deleteDatabase(h.path);
    await h.boot();
    expect(h.l.currentHealth, ControlHealth.recovering, reason: 'DB UUID 확인 전 입장 차단');
    expect((await h.l.observeDbUuid(h.req(), 'dbA')).status, 'Ok');
    final ctl2 = await h.l.snapshotControl();
    expect(ctl2['ledger_epoch'], isNot(epoch1));
    expect(ctl2['next_seq'], 1);
    final old = await h.l.claimDelivery(
        epoch: d['epoch'] as String, seq: d['seq'] as int,
        requestUuid: d['request_uuid'] as String, dbUuid: 'dbA', requestId: h.req());
    expect(old.status, 'RejectedObsolete');
    expect(old.data['why'], 'epoch');
  });

  test('T39 seq overflow·CapacityWait: 기존 의무 삭제·wrap·무추적 실행 0', () async {
    final x = await CH.create(config: const ControlConfig(maxSeq: 2));
    await x.publishAt(x.wall + 5);
    expect(await x.count('delivery'), 1);
    final d = await x.l.enterOrCoalesceDriver(x.req(), 'dbA');
    final handle = d.data['handle'] as String;
    await x.l.enterUnit(handle, x.req());
    final p = await x.l.acquirePlanner(handle, x.req());
    final f = await x.l.finishDriverWithPlan(
        handle: handle, sampleReqSeq: p.data['req_seq'] as int,
        goal: PlanGoal(IntentSemantic.at, x.wall + 99, 'c0'), sampleNowMs: x.wall,
        requestId: x.req(), attempt: 1);
    expect(f.status, 'Fault');
    expect(x.l.currentHealth, ControlHealth.fault);
    expect((await x.firstDelivery())['seq'], 1, reason: 'wrap 0');
    await x.dispose();
    final y = await CH.create(config: const ControlConfig(maxRows: 6));
    var capacity = false;
    for (var i = 0; i < 12 && !capacity; i++) {
      final r = await y.l.reserveUnit(requestId: y.req(), unit: 'U', dbUuid: 'dbA');
      capacity = r.status == 'CapacityWait';
    }
    expect(capacity, isTrue);
    expect(await y.count('participant') > 0, isTrue, reason: '기존 행 삭제 0');
    await y.dispose();
  });

  test('T40 최종 plan 조회→새 trigger coalesce→FinishPlan: CAS 실패→재조회, 3회 소진도 trigger 유실 0', () async {
    final d = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
    final handle = d.data['handle'] as String;
    await h.l.enterUnit(handle, h.req());
    final p = await h.l.acquirePlanner(handle, h.req());
    final sample = p.data['req_seq'] as int;
    await h.l.enterOrCoalesceDriver(h.req(), 'dbA'); // late trigger → coalesce(req_seq+1)
    final r = await h.l.finishDriverWithPlan(
        handle: handle, sampleReqSeq: sample, goal: const PlanGoal.none(),
        sampleNowMs: h.wall, requestId: h.req(), attempt: 1);
    expect(r.status, 'RetryPlan');
    final ctl = await h.l.snapshotControl();
    expect((ctl['evaluation_req_seq'] as int) > (ctl['evaluation_done_seq'] as int), isTrue,
        reason: 'late trigger 유실 0');
  });

  test('T41 FinishPlan 원자 commit→새 wake 즉시 Claim→옛 apply/finish 반환: 새 driver 진입, late callback 후퇴 0', () async {
    final d = await h.l.enterOrCoalesceDriver(h.req(), 'dbA');
    final oldH = d.data['handle'] as String;
    await h.l.enterUnit(oldH, h.req());
    final p = await h.l.acquirePlanner(oldH, h.req());
    await h.l.finishDriverWithPlan(
        handle: oldH, sampleReqSeq: p.data['req_seq'] as int,
        goal: PlanGoal(IntentSemantic.ready, h.wall, 'c0'), sampleNowMs: h.wall,
        requestId: h.req(), attempt: 1);
    final ticket = await h.firstDelivery();
    final c = await h.l.claimDelivery(
        epoch: ticket['epoch'] as String, seq: ticket['seq'] as int,
        requestUuid: ticket['request_uuid'] as String, dbUuid: 'dbA', requestId: h.req());
    expect(c.status, 'Claimed', reason: '옛 driver에 coalesce되지 않는다');
    final newH = c.data['handle'] as String;
    expect(newH, isNot(oldH));
    // 옛 apply 반환/finish가 늦게 도착
    expect((await h.l.recordApplied(ticket['epoch'] as String, ticket['seq'] as int, h.req())).status,
        'NoEffect');
    await h.l.finishDriverWithoutPlanIfStillLive(oldH, 'stopped', h.req(), 'dbA');
    expect((await h.l.snapshotControl())['active_driver_handle'], newH);
    expect((await h.firstDelivery())['state'], 'claimed');
  });

  test('T42 보호 permit Granted→TTL 만료→늦은 enter: 거절·Closed (InUse는 T10대로 유지)', () async {
    final b = await h.stop('o1');
    final id = b.data['id'] as String;
    final p = await h.l.beginProtected('o1', id, PermitKind.communityPrepare, h.req());
    final permit = p.data['permit'] as String;
    h.mono += 120000;
    expect((await h.l.enterProtected(permit, h.req())).status, 'Closed',
        reason: '만료와 함께 미사용 Granted는 이미 취소');
    expect(await h.state('permit', 'state', 'id', permit), 'closed');
  });

  test('T43 최초 bootstrap UUID: Recovering 동안 Drained/입장 0, 바인딩 뒤에만 Ready', () async {
    final x = await CH.create();
    await x.l.close();
    await databaseFactoryFfi.deleteDatabase(x.path);
    await x.boot(); // 원장 소실 → 새 epoch, bound UUID 없음
    expect(x.l.currentHealth, ControlHealth.recovering);
    expect((await x.l.reserveUnit(requestId: x.req(), unit: 'U', dbUuid: 'dbA')).status, 'Recovering');
    expect((await x.l.acquireStop('o', x.req())).status, 'Recovering');
    expect((await x.l.drain('o', 'x')).status, 'Unknown');
    expect((await x.l.enterOrCoalesceDriver(x.req(), 'dbA')).status, 'Recovering');
    // bootstrap 결과 유실: 같은 request로 재호출해도 한 번만 바인딩
    expect((await x.l.observeDbUuid('boot-1', 'dbA')).status, 'Ok');
    expect((await x.l.observeDbUuid('boot-1', 'dbA')).data['replay'], true);
    expect(x.l.currentHealth, ControlHealth.ready);
    expect((await x.l.reserveUnit(requestId: x.req(), unit: 'U', dbUuid: 'dbB')).status, 'Denied',
        reason: '바운드 UUID와 다르면 입장 0');
    expect((await x.l.reserveUnit(requestId: x.req(), unit: 'U', dbUuid: 'dbA')).status, 'Granted');
    await x.dispose();
  });

  group('DbReset (T08/T09, §5)', () {
    test('T08 Revoke→같은 process DB UUID 변경 관측: 원장 유지, old UUID 쓰기 0, 종료 전 Drained 0', () async {
      final handle = await h.running();
      final w = await h.l.beginWrite(handle, h.req());
      await h.l.enterWrite(w.data['permit'] as String, h.req());
      await h.publishAt(h.wall + 10); // 현재 의도 보유 (driver 종료)
      final r = await h.l.observeDbUuid(h.req(), 'dbB');
      expect(r.status, 'Mismatch');
      expect(await h.l.barrierState(), BarrierState.held);
      expect(await h.pstate(handle), 'revoking');
      expect((await h.l.beginWrite(handle, h.req())).status, 'Denied');
      expect(await h.count('intent', where: "state='obsolete'") >= 1, isTrue);
      final b = await h.l.rows('barrier');
      expect((await h.l.drain('internal', b.single['id'] as String)).status, 'Timeout',
          reason: '옛 connection의 실제 사용 종료 전 Drained 0');
      expect((await h.l.reserveUnit(requestId: h.req(), unit: 'U', dbUuid: 'dbB')).status, 'Denied');
    });

    test('T09 정상 reset 시작→UUID commit/bind 사이 kill: Ready 추측 0, 새 process에서 멱등 재개', () async {
      final b = await h.stop('o1');
      final id = b.data['id'] as String;
      final p = await h.l.beginProtected('o1', id, PermitKind.dbReset, h.req());
      final permit = p.data['permit'] as String;
      await h.l.enterProtected(permit, h.req());
      expect((await h.l.beginDbReset('rs1', permit)).status, 'Ok');
      expect((await h.l.snapshotControl())['reset_state'], 'InProgress');
      expect((await h.l.reserveUnit(requestId: h.req(), unit: 'U', dbUuid: 'dbA')).status, 'Denied');
      await h.restart(); // kill
      expect((await h.l.snapshotControl())['reset_state'], 'InProgress', reason: 'Ready 추측 0');
      expect((await h.l.reserveUnit(requestId: h.req(), unit: 'U', dbUuid: 'dbA')).status, 'Denied');
      expect((await h.l.completeDbReset('rs2', 'dbNew')).status, 'Ok');
      expect((await h.l.completeDbReset('rs2', 'dbNew')).data['replay'], true, reason: '멱등');
      expect((await h.l.reserveUnit(requestId: h.req(), unit: 'U', dbUuid: 'dbA')).status, 'Denied',
          reason: 'old UUID 참가 복권 0');
      expect((await h.l.reserveUnit(requestId: h.req(), unit: 'U', dbUuid: 'dbNew')).status, 'Granted');
    });
  });

  group('delivery 6상태 × 사건 열거', () {
    test('Claim/Apply/Reconcile(성공·실패)/Supersede 각 칸이 한 결과이며 phase 후퇴 0', () async {
      const states = ['pending', 'applying', 'applied', 'claimed', 'finished', 'retired'];
      const rank = {'pending': 0, 'applying': 1, 'applied': 2, 'claimed': 3, 'finished': 4, 'retired': 4};
      for (final s in states) {
        for (final ev in ['claim', 'apply', 'recordApplied', 'obsRunning', 'obsTerminal', 'obsQueryFail']) {
          final x = await CH.create();
          await x.publishAt(x.wall + 1000);
          final d = await x.firstDelivery();
          await x.l.database.update('delivery', {'state': s}, where: 'seq=?', whereArgs: [d['seq']]);
          final e = d['epoch'] as String;
          final q = d['seq'] as int;
          Res r;
          switch (ev) {
            case 'claim':
              r = await x.l.claimDelivery(
                  epoch: e, seq: q, requestUuid: d['request_uuid'] as String,
                  dbUuid: 'dbA', requestId: x.req());
            case 'apply':
              r = await x.l.beginApply(e, q, x.req());
            case 'recordApplied':
              r = await x.l.recordApplied(e, q, x.req());
            case 'obsRunning':
              r = await x.l.reconcileObserved(e, q, WorkObs.running, x.req());
            case 'obsTerminal':
              r = await x.l.reconcileObserved(e, q, WorkObs.failed, x.req());
            default:
              r = await x.l.reconcileObserved(e, q, WorkObs.queryFailed, x.req());
          }
          expect(r.status, isNotEmpty, reason: '$s×$ev');
          expect(r.status, isNot('Fault'), reason: '$s×$ev');
          final after = (await x.l.rows('delivery', where: 'seq=?', args: [q])).single['state'] as String;
          expect(rank[after]! >= rank[s]!, isTrue, reason: '$s×$ev 후퇴 $after');
          if (s == 'claimed' && ev == 'claim') expect(r.status, 'AlreadyClaimed');
          if (s == 'finished' && ev == 'claim') expect(r.status, 'AlreadyFinished');
          if (s == 'retired' && ev == 'claim') expect(r.status, 'RejectedObsolete');
          if ((s == 'claimed' || s == 'finished' || s == 'retired') && ev.startsWith('obs')) {
            expect(r.status, 'NoEffect', reason: '$s×$ev OS 존재 여부로 재생 0');
          }
          await x.dispose();
        }
      }
    });

    test('intent 5종(없음/Current예약/Current None/Consumed/Obsolete) × 계획 사건: 규칙표대로', () async {
      Future<int> deliveries() => h.count('delivery');
      // 없음 + At → Current + Pending
      await h.publishAt(h.wall + 1000);
      expect(await deliveries(), 1);
      // Current(예약) + 동일 At → 변화 0
      await h.publishAt(h.wall + 1000);
      expect(await deliveries(), 1);
      // Current(예약) + 더 이른 At → 옛 Obsolete + 옛 delivery Retired + 새 Current+Pending
      await h.publishAt(h.wall + 10);
      expect(await h.count('delivery', where: "state='retired'"), 1);
      expect(await h.count('delivery', where: "state='pending'"), 1);
      // Current(예약) + None → 옛 Obsolete + Current(None), delivery 없음
      await h.publishAt(null);
      expect(await h.count('delivery', where: "state='pending'"), 0);
      expect(await h.count('intent', where: "state='current' AND semantic='none'"), 1);
      // Current(None) + None → no-op
      final n = await h.count('intent');
      await h.publishAt(null);
      expect(await h.count('intent'), n);
      // Current(None) + Ready → 새 Current + Pending
      await h.publishAt(null, ready: true);
      expect(await h.count('delivery', where: "state='pending'"), 1);
      expect(await h.count('intent', where: "state='obsolete'") >= 2, isTrue, reason: 'Obsolete 복권 0');
    });
  });
}

