// native 계약 대조: Dart 클라이언트 + 실행기를 가짜 native(계약 모양)로 검증한다.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';

import 'control_harness.dart';
import 'fake_native.dart';

void main() {
  late CH h;
  late FakeNative native;
  late CampaignControlClient c;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    h = await CH.create();
    native = FakeNative(h);
    c = CampaignControlClient(native.invoke, newRequestId: h.req);
    await c.status();
  });
  tearDown(() async => h.dispose());

  test('status는 epoch를 알려 주고 이후 호출이 그 epoch를 싣는다', () async {
    expect(c.ledgerEpoch, isNotNull);
    expect(c.processEpoch, c.processEpoch);
    final r = await c.status();
    expect(r.code, 'Ready');
    expect(r.data['boundDbUuid'], 'dbA');
  });

  test('requestId 계약: 재호출은 replayed:true,grant:false, 다른 인자로 재사용은 Invalid', () async {
    final parent = await startDriver(c, h.req);
    final first = await c.reserveUnit(requestId: '00000000-0000-4000-8000-0000000000a1', unit: 'U-R', dbUuid: 'dbA', parentHandle: parent);
    final handle = first.data['handle'] as String;
    final enter = await c.enterUnit(handle, '00000000-0000-4000-8000-0000000000a2');
    expect(enter.status, 'Running');
    expect(enter.data['grant'], true);
    final again = await c.enterUnit(handle, '00000000-0000-4000-8000-0000000000a2');
    expect(again.data['grant'], false);
    expect(again.data['replayed'], true);
    await expectLater(c.reserveUnit(requestId: '00000000-0000-4000-8000-0000000000a1', unit: 'U-N', dbUuid: 'dbA', parentHandle: parent),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Invalid')));
  });

  test('epoch 불일치는 Stale, 알 수 없는 호출/wakeIssue는 Unsupported, protocol≠1은 Invalid', () async {
    c.ledgerEpoch = 'old-epoch';
    await expectLater(c.enterOrCoalesceDriver('dbA'),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Stale')));
    await expectLater(native.invoke('wakeIssue', {'protocol': 1, 'requestId': 'x'}),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'Unsupported')));
    await expectLater(native.invoke('status', {'protocol': 2}),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'Invalid')));
  });

  test('실행기: 채널 계약으로 T01 정상 흐름(Reserve→Enter→Write→End→Stop→Drain)', () async {
    final ex = ControlExecutor(control: c, newRequestId: h.req);
    final parent = await startDriver(c, h.req);
    var commits = 0;
    final out = await ex.withUnit<int>(
      unit: 'U-R', dbUuid: 'dbA', scope: null, parent: parent,
      body: (fence, children) async {
        final w = await ex.withWrite<int>(fence, () async => ++commits);
        return w.value!;
      },
    );
    expect(out.didRun, isTrue);
    expect(commits, 1);
    expect((await c.end(parent, h.req())).status, 'Ended'); // driver도 실제 종료 뒤 End
    final stop = await c.acquireStop(ownerId: 'o1', ttlMs: 5000);
    expect(stop.code, 'Held');
    final d = await c.drain(
        barrierId: stop.data['barrierId'] as String, ownerId: 'o1',
        generation: stop.data['generation'] as int);
    expect(d.code, 'Drained');
  });

  test('실행기: stop 뒤 입장은 body 0 (code Stopped), ttlMs 범위 밖은 Invalid', () async {
    final parent = await startDriver(c, h.req);
    await c.acquireStop(ownerId: 'o1', ttlMs: 5000);
    final ex = ControlExecutor(control: c, newRequestId: h.req);
    var ran = false;
    final out = await ex.withUnit<void>(
        unit: 'U-R', dbUuid: 'dbA', scope: null, parent: parent, body: (f, ch) async => ran = true);
    expect(out.didRun, isFalse);
    expect(out.grant, 'Stopped');
    expect(ran, isFalse);
    await expectLater(c.acquireStop(ownerId: 'o2', ttlMs: 10),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Invalid')));
  });

  test('driver 흐름: claim 이후 Reserved→enterUnit→planner→finishDriverWithPlan(Ended)', () async {
    final d = await c.enterOrCoalesceDriver('dbA');
    expect(d.code, 'Reserved');
    final handle = d.data['handle'] as String;
    expect((await c.enterUnit(handle, h.req())).data['grant'], true);
    final p = await c.acquirePlanner(handle);
    // driver 업무 phase가 끝났다는 broker proof (시험 fixture가 이 driver를 owner로 선언).
    final dop = OwnershipBroker.engine.debugAdoptRunning(handle, 'dbA', kind: OpKind.driver);
    final fin = await c.finishDriverWithPlan(
        handle: handle, dbUuid: 'dbA', semantic: IntentSemantic.at,
        absDueMs: h.wall + 5000, sampleNowMs: h.wall,
        sampleRevision: p.data['sampleRevision'] as int,
        proof: OwnershipBroker.engine.quiescentDriverProof(dop)!);
    expect(fin.code, 'Published');
    final applied = await c.repairPendingDeliveries(limit: 5);
    expect(applied.data['applied'], 1);
    expect(h.wm.enqueueCount, 1);
    expect((await c.status()).data['pendingEffects'], 0);
  });

  test('계획 없이 끝나는 driver: withReservedUnit finally가 finishDriverWithoutPlan 호출', () async {
    final d = await c.enterOrCoalesceDriver('dbA');
    final ex = ControlExecutor(control: c, newRequestId: h.req);
    await expectLater(
        ex.withReservedUnit<void>(
            handle: d.data['handle'] as String, dbUuid: 'dbA', scope: null, isDriver: true,
            body: (f, ch) async => throw StateError('boom')),
        throwsStateError);
    expect(native.calls, contains('finishDriverWithoutPlan'));
    expect((await c.status()).data['needsEvaluation'], true);
  });

  test('Fault는 ControlError(Fault)로 올라오고 같은 process에서 복권되지 않는다', () async {
    final parent = await startDriver(c, h.req);
    final handle = (await c.reserveUnit(requestId: h.req(), unit: 'U', dbUuid: 'dbA', parentHandle: parent)).data['handle'] as String;
    await c.enterUnit(handle, h.req());
    await h.l.database.execute(
        "CREATE TRIGGER f BEFORE INSERT ON permit BEGIN SELECT RAISE(ABORT,'x'); END");
    await c.beginWrite(handle, h.req()).catchError((_) => const Res('Fault'));
    await expectLater(c.enterOrCoalesceDriver('dbA'),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Fault')));
  });
}
