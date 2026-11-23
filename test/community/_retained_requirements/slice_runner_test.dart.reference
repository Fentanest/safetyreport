// M1f 배선 시험: runSlice 순서·결과 기록·계획·D54·#23 소비·M2 유닛 (v7 Part A).
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/slice/campaign_lifecycle.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';

import 'control_harness.dart';
import 'fake_native.dart';

/// 사람이 읽는 라벨 → 결정적 UUID (native는 outcomeId를 UUID로 검증한다).
String uuidOf(String label) {
  final h = label.codeUnits.fold<int>(7, (a, b) => (a * 131 + b) & 0xffffffffffff);
  return '20000000-0000-4000-8000-${h.toRadixString(16).padLeft(12, '0')}';
}

class Rec {
  final order = <String>[];
  final sampleNows = <int>[];
}

void main() {
  late CH h;
  late FakeNative native;
  late CampaignControlClient c;
  late Rec rec;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    h = await CH.create();
    native = FakeNative(h);
    c = CampaignControlClient(native.invoke, newRequestId: h.req);
    await c.status();
    rec = Rec();
  });
  tearDown(() async => h.dispose());

  ClosureUnit unit(
    String name, {
    UnitResultKind kind = UnitResultKind.progress,
    OwnerDue? due,
    Future<bool> Function(SliceContext)? gate,
    Object? throwing,
    String? outcomeId,
    String Function(SliceContext)? identity,
  }) => ClosureUnit(
    name: name,
    gateFn: gate,
    identityFn: identity,
    runFn: (ctx, fence, ch) async {
      rec.order.add(name);
      rec.sampleNows.add(ctx.sampleNowMs);
      if (throwing != null) throw throwing;
      return UnitRunResult(kind, outcomeId: outcomeId == null ? null : uuidOf(outcomeId));
    },
    dueFn: (ctx) async => due ?? const OwnerDue.noWake(),
  );

  List<ClosureUnit> six({Map<String, ClosureUnit>? over}) => [
    for (final n in CampaignSliceRunner.order) over?[n] ?? unit(n),
  ];

  CampaignSliceRunner runner(List<SliceUnit> units) => nativeControlRunner(
    client: c,
    units: units,
    dbUuid: () async => 'dbA',
    wallMs: () => h.wall,
    newId: h.req,
  );

  test('정상 slice: 여섯 유닛이 [M2,N,R,C.recv,C.local,G] 순서로 실행되고 driver는 계획과 함께 종료', () async {
    final r = await runner(six(over: {
      'U-N': unit('U-N', due: OwnerDue.runnableAt(h.wall + 5000)),
    })).runSlice('foreground');
    expect(r.status, SliceStatus.ran);
    expect(rec.order, CampaignSliceRunner.order);
    expect(r.plan!.semantic, IntentSemantic.at);
    expect(r.plan!.absDueMs, h.wall + 5000);
    final ctl = await h.l.snapshotControl();
    expect(ctl['active_driver_handle'], isNull);
    expect(ctl['planner_handle'], isNull);
    expect(await h.count('participant', where: "state!='ended'"), 0);
    expect(await h.count('delivery', where: "state IN ('pending','applied')"), 1);
    // 부모 driver와 유닛은 모두 실제 종료 뒤 Ended
    expect(await h.count('participant', where: "end_reason='ended'"), 7);
    expect(native.calls.where((method) => method == 'releasePlanner'), isEmpty,
        reason: 'terminal plan already released planner; no post-ACK lookup after GC');
  });

  test('모든 owner 조회는 같은 sampleNow를 받는다 (한 번의 계획 조회)', () async {
    await runner(six()).runSlice('foreground');
    expect(rec.sampleNows.toSet().length, 1);
  });

  test('유닛 실패는 다른 허용 유닛을 생략하지 않고 NoProgress로 기록, 다음 slice 입구가 하한으로 건너뜀', () async {
    final units = six(over: {'U-R': unit('U-R', throwing: StateError('boom'), identity: (_) => 'wR')});
    final r = await runner(units).runSlice('foreground');
    expect(r.trace, containsAll(['fail:U-R', 'run:U-C.recv', 'run:U-G']));
    expect(rec.order, CampaignSliceRunner.order, reason: '실패 뒤에도 나머지 유닛 실행');
    final at = await h.l.unitLowerBound('dbA', 'U-R', 'wR');
    expect(at, h.wall + 30000);
    rec.order.clear();
    h.wall += 5000;
    final r2 = await runner(units).runSlice('foreground');
    expect(r2.trace, contains('gate:U-R:backoff'));
    expect(rec.order, isNot(contains('U-R')), reason: '입구 하한');
    expect(await h.l.unitLowerBound('dbA', 'U-R', 'wR'), at, reason: '조회·재시작은 시각을 이동하지 않는다');
  });

  test('최종 due 합성도 같은 하한을 쓴다 (하한보다 이른 owner due를 올림)', () async {
    final units = six(over: {
      'U-R': unit('U-R',
          kind: UnitResultKind.noProgress,
          due: OwnerDue.runnableAt(h.wall),
          identity: (_) => 'wR',
          outcomeId: 'o1'),
    });
    final r = await runner(units).runSlice('foreground');
    expect(r.plan!.semantic, IntentSemantic.at, reason: 'Ready가 아니라 하한 시각');
    expect(r.plan!.absDueMs, h.wall + 30000);
  });

  test('같은 outcomeId 재생은 카운터·시각을 올리지 않고, WaitExternal/Blocked는 하한을 줄이지 않는다', () async {
    final first = six(over: {'U-R': unit('U-R', kind: UnitResultKind.noProgress, outcomeId: 'same', identity: (_) => 'wR')});
    await runner(first).runSlice('foreground');
    final at = await h.l.unitLowerBound('dbA', 'U-R', 'wR');
    // 하한 경과 뒤 같은 outcome 재생
    h.wall += 60000;
    await runner(first).runSlice('foreground');
    expect(await h.l.unitLowerBound('dbA', 'U-R', 'wR'), at);
    for (final k in [UnitResultKind.waitExternal, UnitResultKind.blocked]) {
      h.wall += 60000;
      final u = six(over: {'U-R': unit('U-R', kind: k, outcomeId: 'x$k', identity: (_) => 'wR')});
      await runner(u).runSlice('foreground');
      expect(await h.l.unitLowerBound('dbA', 'U-R', 'wR'), at, reason: '$k: 새 retry 0·하한 불감소');
    }
  });

  test('Progress는 해당 키의 count를 초기화하고 work_identity가 다르면 하한을 이월하지 않는다', () async {
    final bad = six(over: {'U-G': unit('U-G', kind: UnitResultKind.noProgress, outcomeId: 'a', identity: (_) => 'w1')});
    await runner(bad).runSlice('foreground');
    expect(await h.l.unitLowerBound('dbA', 'U-G', 'w1'), isNotNull);
    expect(await h.l.unitLowerBound('dbA', 'U-G', 'w2'), isNull);
    h.wall += 60000;
    final good = six(over: {'U-G': unit('U-G', kind: UnitResultKind.progress, outcomeId: 'b', identity: (_) => 'w1')});
    await runner(good).runSlice('foreground');
    expect(await h.l.unitLowerBound('dbA', 'U-G', 'w1'), isNull);
  });

  test('StopOrLostScope: 남은 유닛을 실행하지 않고 slice는 계획과 함께 정상 종료', () async {
    final units = six(over: {'U-N': unit('U-N', throwing: const StopOrLostScope('scope'))});
    final r = await runner(units).runSlice('foreground');
    expect(rec.order, ['U-M2', 'U-N']);
    expect(r.trace, contains('stop:U-N'));
    expect(r.status, SliceStatus.ran);
    expect((await h.l.snapshotControl())['active_driver_handle'], isNull);
  });

  test('D54: UploadPause 중 U-R caller 호출 0, due는 NoWake; 해제 뒤 호출', () async {
    var paused = true;
    var rCalls = 0;
    final inner = ClosureUnit(
      name: 'U-R',
      runFn: (c1, f, ch) async {
        rCalls++;
        return const UnitRunResult(UnitResultKind.progress);
      },
      dueFn: (_) async => OwnerDue.runnableAt(h.wall),
    );
    final units = six(over: {})..removeWhere((u) => u.name == 'U-R');
    final all = <SliceUnit>[...units, UploadPauseGate(inner, () async => paused)];
    final r1 = await runner(all).runSlice('foreground');
    expect(rCalls, 0);
    expect(r1.trace, contains('gate:U-R:closed'));
    expect(r1.plan!.semantic, IntentSemantic.none);
    paused = false;
    await runner(all).runSlice('foreground');
    expect(rCalls, 1);
  });

  test('foreground 동시 입장: 두 번째 runSlice는 Coalesced이고 body는 한 번', () async {
    final gate = Completer<void>();
    final slow = ClosureUnit(
      name: 'U-M2',
      runFn: (c1, f, ch) async {
        rec.order.add('U-M2');
        await gate.future;
        return const UnitRunResult(UnitResultKind.progress);
      },
      dueFn: (_) async => const OwnerDue.noWake(),
    );
    final units = <SliceUnit>[slow];
    final first = runner(units).runSlice('foreground');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final second = await runner(units).runSlice('foreground');
    expect(second.status, SliceStatus.coalesced);
    gate.complete();
    await first;
    expect(rec.order, ['U-M2']);
    final ctl = await h.l.snapshotControl();
    expect(ctl['evaluation_done_seq'], ctl['evaluation_req_seq'],
        reason: '종료 계획이 coalesce된 trigger를 소비');
  });

  test('T20 end-to-end: claim(engine 전) → runSlice(claimedHandle) → 첫 유닛 도달, REPLACE/cancel 0', () async {
    h.wall = 900;
    await h.publishAt(1000);
    final d = await h.firstDelivery();
    await h.l.beginApply(d['epoch'] as String, d['seq'] as int, h.req());
    h.wall = 1001;
    final claim = await h.l.claimDelivery(
        epoch: d['epoch'] as String, seq: d['seq'] as int,
        requestUuid: d['request_uuid'] as String, dbUuid: 'dbA', requestId: h.req());
    final r = await runner(six()).runSlice('wake', claimedHandle: claim.data['handle'] as String);
    expect(r.status, SliceStatus.ran);
    expect(rec.order.first, 'U-M2');
    expect(h.wm.calls.where((x) => x.contains('replace') || x.contains('cancel')), isEmpty);
    expect((await h.firstDelivery())['state'], 'finished');
  });

  test('bootstrap: Recovering에서 capability로 UUID 확인 뒤에만 Ready (body 권한 없음)', () async {
    await h.l.close();
    await h.boot(); // 같은 파일: bound 있음 → Ready
    final fresh = await CH.create();
    await fresh.l.close();
    await databaseFactoryFfi.deleteDatabase(fresh.path);
    await fresh.boot();
    final n2 = FakeNative(fresh);
    final c2 = CampaignControlClient(n2.invoke, newRequestId: fresh.req);
    var opened = 0;
    final r = nativeControlRunner(
        client: c2,
        units: const [],
        dbUuid: () async => 'dbA',
        bootstrapDb: () async {
          opened++;
          return 'dbA';
        },
        wallMs: () => fresh.wall,
        newId: fresh.req);
    expect((await r.runSlice('x')).reason, 'Recovering');
    expect(opened, 0, reason: 'runSlice는 DB를 열지 않는다');
    expect((await r.runBootstrap()).reason, 'BootstrapReady');
    expect(opened, 1);
    expect((await r.runBootstrap()).reason, 'bootstrap_no_grant');
    expect(opened, 1, reason: 'Ready 뒤에는 다시 열지 않는다');
    await fresh.dispose();
  });

  /// #23의 기존 admission/file gate를 보유한 것으로 치는 시험용 통과 범위.
  Future<R?> Function<R>(Future<R> Function() inner) admitted() =>
      <R>(Future<R> Function() inner) async => inner();

  group('#23 stopAndPrepare (CampaignLifecycle)', () {
    test('Drained 뒤 personal_destructive 동작이 끝난 뒤에만 permit Close·release', () async {
      final life = CampaignLifecycle(c);
      var ran = 0;
      final res = await life.stopAndPrepare<int>(
        ownerId: 'acct',
        kind: ProtectedKind.personalDestructive,
        dbUuid: 'dbA',
        withExistingAdmission: admitted(),
        body: () async => ++ran,
      );
      expect(res.status, 'Done');
      expect(ran, 1);
      expect(await h.count('permit', where: "state!='closed'"), 0);
      expect(await h.l.barrierState(), BarrierState.released);
    });

    test('Fenced 참가자가 남으면 personal_destructive는 거절, community_prepare만 허용', () async {
      await h.running(); // body가 끝나지 않은 유닛 → stop 뒤 Fenced
      final life = CampaignLifecycle(c);
      var ran = 0;
      final a = await life.stopAndPrepare<int>(
        ownerId: 'acct', kind: ProtectedKind.personalDestructive, dbUuid: 'dbA',
        withExistingAdmission: admitted(),
        drainTimeout: const Duration(milliseconds: 100),
        body: () async => ++ran,
      );
      expect(a.status, 'Timeout');
      expect(ran, 0);
      final b = await life.stopAndPrepare<int>(
        ownerId: 'acct', kind: ProtectedKind.communityPrepare, dbUuid: 'dbA',
        body: () async => ++ran,
      );
      expect(b.status, 'Done');
      expect(ran, 1);
    });

    test('E1 기존 admission wrapper 없이는 personal_destructive를 거절하고 native도 건드리지 않는다', () async {
      final life = CampaignLifecycle(c);
      var ran = 0;
      final res = await life.stopAndPrepare<int>(
        ownerId: 'acct', kind: ProtectedKind.personalDestructive, dbUuid: 'dbA',
        body: () async => ++ran,
      );
      expect(res.status, 'NotAllowed');
      expect(res.detail, 'existing_admission_required');
      expect(ran, 0);
      expect(await h.count('barrier'), 0, reason: 'stop barrier도 만들지 않는다');
      expect(await h.count('permit'), 0);
    });

    test('기존 gate가 거절하면 보호 permit을 열지 않는다', () async {
      final life = CampaignLifecycle(c);
      final res = await life.stopAndPrepare<int>(
        ownerId: 'acct', kind: ProtectedKind.personalDestructive, dbUuid: 'dbA',
        withExistingAdmission: <R>(inner) async => null, body: () async => 1,
      );
      expect(res.status, 'NotAllowed');
      expect(await h.count('permit'), 0);
    });

    test('기존 admission은 beginProtected부터 body·close까지 보유된다', () async {
      final life = CampaignLifecycle(c);
      var held = false;
      var heldInBody = false;
      var heldAtClose = false;
      final res = await life.stopAndPrepare<int>(
        ownerId: 'acct', kind: ProtectedKind.personalDestructive, dbUuid: 'dbA',
        withExistingAdmission: <R>(inner) async {
          held = true;
          try {
            return await inner();
          } finally {
            heldAtClose = (await h.count('permit', where: "state!='closed'")) == 0;
            held = false;
          }
        },
        body: () async {
          heldInBody = held && (await h.count('permit', where: "state='inUse'")) == 1;
          return 1;
        },
      );
      expect(res.status, 'Done');
      expect(heldInBody, isTrue);
      expect(heldAtClose, isTrue, reason: 'closeProtected까지 scope 안에서 끝난다');
      expect(held, isFalse);
    });

    test('동작이 실패해도 permit은 실제 끝난 뒤 Close, 실패는 호출자에게 전달', () async {
      final life = CampaignLifecycle(c);
      await expectLater(
          life.stopAndPrepare<int>(
              ownerId: 'acct', kind: ProtectedKind.personalDestructive, dbUuid: 'dbA',
              withExistingAdmission: admitted(),
              body: () async => throw StateError('io')),
          throwsStateError);
      expect(await h.count('permit', where: "state!='closed'"), 0);
    });

    test('stop 중 도착한 runSlice는 입장하지 않는다 (Stopped)', () async {
      final stop = await c.acquireStop(ownerId: 'acct', ttlMs: 5000);
      expect(stop.code, 'Held');
      final r = await runner(six()).runSlice('foreground');
      expect(r.status, SliceStatus.waiting);
      expect(rec.order, isEmpty);
    });
  });

  test('r1 소비 순서: 원 child가 실제 End 된 뒤에만 recordUnitOutcome, 살아 있는 child/driver 대체는 거절', () async {
    final driver = await c.enterOrCoalesceDriver('dbA');
    final dh = driver.data['handle'] as String;
    await c.enterUnit(dh, h.req());
    final child = await c.reserveUnit(requestId: h.req(), unit: 'U-R', dbUuid: 'dbA', parentHandle: dh);
    final ch = child.data['handle'] as String;
    await c.enterUnit(ch, h.req());
    Future<ControlReply> rec1(String handle, [String id = 'o1']) => c.recordUnitOutcome(
        handle: handle, workIdentity: 'w', outcomeId: uuidOf(id), outcome: 'NoProgress', nowMs: h.wall);
    await expectLater(rec1(ch), throwsA(isA<ControlError>().having((e) => e.code, 'code', 'InvalidTransition')),
        reason: 'Running child');
    await expectLater(rec1(dh), throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Invalid')),
        reason: 'driver 대체 금지');
    await c.end(ch, h.req());
    final ok = await rec1(ch);
    expect(ok.code, 'Ready');
    expect(ok.data['retryAtMs'], isNotNull);
    expect((await rec1(ch)).data['retryAtMs'], ok.data['retryAtMs'],
        reason: '같은 outcomeId 재기록은 시각을 올리지 않는다');
    await c.end(dh, h.req());
    await expectLater(rec1(ch, 'o2'), throwsA(isA<ControlError>()), reason: '부모 driver가 Running이 아니다');
  });
}
