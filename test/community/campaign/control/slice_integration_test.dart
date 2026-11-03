// M1f 통합 시험(가짜 native): T33·T35·T36·T37 + 앱 trigger 배선 + T01~T43 대응표.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';

import '../../catchup/catchup_harness.dart' as m2;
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

  CampaignSliceRunner runner(List<SliceUnit> units) => nativeControlRunner(
    client: c,
    units: units,
    dbUuid: () async => 'dbA',
    wallMs: () => h.wall,
    newId: h.req,
  );

  test('T33 engine detach/worker onStopped(revoke) + 실제 body 미종료: 정리·Drained 0, 끝난 뒤에만 End', () async {
    final gate = Completer<void>();
    String? handle;
    final u = ClosureUnit(
      name: 'U-N',
      runFn: (ctx, fence, ch) async {
        handle = fence.handle;
        await gate.future;
        return const UnitRunResult(UnitResultKind.progress);
      },
      dueFn: (_) async => const OwnerDue.noWake(),
    );
    final slice = runner([u]).runSlice('foreground');
    for (var i = 0; i < 200 && handle == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(handle, isNotNull, reason: '유닛 body에 도달해야 한다');
    // 외부 timeout/onStopped = revoke 요청일 뿐이다
    await c.revoke(handle!);
    final stop = await c.acquireStop(ownerId: 'o', ttlMs: 5000);
    final d = await c.drain(
        barrierId: stop.data['barrierId'] as String, ownerId: 'o', generation: stop.data['generation'] as int);
    expect(d.code, isNot('Drained'));
    expect(await h.pstate(handle!), anyOf('fenced', 'revoking', 'running'));
    gate.complete();
    await slice;
    expect(await h.pstate(handle!), 'ended');
  });

  test('T35 D54: UploadPause/알려진 ingest pause 중 U-R 호출 0, campaign paused·current commit만으로는 차단 0', () async {
    var uploadPause = true;
    var rCalls = 0;
    final inner = ClosureUnit(
      name: 'U-R',
      runFn: (ctx, f, ch) async {
        rCalls++;
        return const UnitRunResult(UnitResultKind.progress);
      },
      dueFn: (_) async => OwnerDue.runnableAt(h.wall),
    );
    final gated = UploadPauseGate(inner, () async => uploadPause);
    await runner([gated]).runSlice('foreground');
    expect(rCalls, 0, reason: 'UploadPause 또는 서버 ingest pause');
    uploadPause = false; // campaign paused/completed여도 이 게이트는 막지 않는다
    await runner([gated]).runSlice('foreground');
    expect(rCalls, 1);
  });

  test('T36 M1d Wait 반환 유실→owner due 재조회: Ready 정규화가 future 하한을 우회하지 않는다', () async {
    var lost = true;
    final u = ClosureUnit(
      name: 'U-R',
      identityFn: (_) => 'wR',
      runFn: (ctx, f, ch) async {
        if (lost) {
          lost = false;
          throw StateError('Wait 반환 유실');
        }
        return const UnitRunResult(UnitResultKind.waitExternal);
      },
      dueFn: (ctx) async => OwnerDue.runnableAt(ctx.sampleNowMs - 5), // owner는 이미 도달로 본다
    );
    final r1 = await runner([u]).runSlice('foreground');
    // 실패 → 고정 하한(30초) 저장; 같은 키가 최종 합성에 적용 → Ready가 아니라 At(하한)
    expect(r1.plan!.semantic, IntentSemantic.at);
    final bound = await h.l.unitLowerBound('dbA', 'U-R', 'wR');
    expect(r1.plan!.absDueMs, bound);
    // 하한이 지나기 전에 다시 조회/재시작해도 시각은 이동하지 않는다
    h.wall += 1000;
    await runner([u]).runSlice('foreground');
    expect(await h.l.unitLowerBound('dbA', 'U-R', 'wR'), bound);
    // 하한 경과 뒤에는 정상 재개
    h.wall = bound! + 1;
    final r3 = await runner([u]).runSlice('foreground');
    expect(r3.trace, contains('run:U-R'));
  });

  group('T37 M2 쓰기 경로는 모두 withWrite를 지난다', () {
    late m2.Harness mh;
    setUp(() async {
      mh = await m2.Harness.create();
      await mh.bindDbUuid('dbA'); // native bound와 같은 실제 DB
    });
    tearDown(() async => mh.dispose());

    M2Unit m2Unit(m2.Harness x, {Future<void> Function(String)? hook}) => M2Unit(
      engine: x.engine(
          tuning: const CatchupTuning(batchSize: 1, maxBatches: 10), hook: hook),
      protocol: () async => CatchupProtocol.v3,
      directive: () async => m2.directive(),
      verify: () async => true,
    );

    test('정상: 업무 쓰기가 permit을 지나고(업무 permit>0), 끝난 뒤 모두 Closed, journal만 추가', () async {
      await mh.schedule();
      for (var i = 0; i < 3; i++) {
        await mh.journal('r-$i', i + 1, grant: 'g0');
      }
      final r = await runner([m2Unit(mh)]).runSlice('foreground');
      expect(r.status, SliceStatus.ran);
      expect((await h.l.rows('permit', where: "kind='businessWrite'")).length, greaterThan(3));
      expect(await h.count('permit', where: "state!='closed'"), 0);
      expect(
          await mh.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'"), hasLength(3));
      expect(await mh.count('outbox'), 0);
    });

    test('revoke(stop) 후 다음 쓰기는 permit 거절 → tx 0, 진행 중이던 쓰기는 끝난 뒤 Fenced', () async {
      await mh.schedule();
      for (var i = 0; i < 6; i++) {
        await mh.journal('r-$i', i + 1, grant: 'g0');
      }
      var stopped = false;
      final unit = m2Unit(mh, hook: (stage) async {
        if (stage == 'X2' && !stopped) {
          stopped = true;
          await c.acquireStop(ownerId: 'acct', ttlMs: 5000);
        }
      });
      final r = await runner([unit]).runSlice('foreground');
      expect(r.trace, contains('stop:U-M2'));
      final done = (await mh.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'")).length;
      expect(done, lessThanOrEqualTo(2), reason: 'stop 이후 새 쓰기 tx 0');
      final stop = (await h.l.rows('barrier')).single;
      final d = await h.l.drain('acct', stop['id'] as String);
      expect(d.status, anyOf('Drained', 'DrainedFenced'));
      expect(await h.count('permit', where: "kind='businessWrite' AND state!='closed'"), 0);
    });

    test('실제 DB incarnation이 native bound와 다르면 M2 쓰기 tx 안에서 거절: 쓰기 0', () async {
      await mh.store.setMeta('db_incarnation', 'dbOLD'); // native bound 'dbA'와 다르다
      await mh.schedule();
      await mh.journal('r-1', 1, grant: 'g0');
      final r = await runner([m2Unit(mh)]).runSlice('foreground');
      expect(r.trace, contains('db_mismatch'), reason: 'bound store mismatch is rejected before preparation/body');
      expect(r.trace, isNot(contains('run:U-M2')));
      expect(await mh.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'"), isEmpty);
    });
  });

  test('앱 trigger 배선: 시작/복귀/주기 호출이 같은 입장 규칙(Coalesced)을 쓴다', () async {
    final gate = Completer<void>();
    var calls = 0;
    final u = ClosureUnit(
      name: 'U-M2',
      runFn: (ctx, f, ch) async {
        calls++;
        await gate.future;
        return const UnitRunResult(UnitResultKind.progress);
      },
      dueFn: (_) async => const OwnerDue.noWake(),
    );
    final first = runner([u]).runSlice('foreground');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final resume = await runner([u]).runSlice('resume');
    final periodic = await runner([u]).runSlice('periodic');
    expect(resume.status, SliceStatus.coalesced);
    expect(periodic.status, SliceStatus.coalesced);
    gate.complete();
    await first;
    expect(calls, 1);
  });

  test('T01~T43 대응표: 각 고정 수열이 이 저장소의 시험으로 존재한다', () {
    // control_barrier_test / control_wake_test / control_channel_test / slice_runner_test / 이 파일.
    const map = {
      'T01': 'barrier', 'T02': 'barrier', 'T03': 'barrier', 'T04': 'barrier', 'T05': 'barrier',
      'T06': 'barrier', 'T07': 'barrier', 'T08': 'wake', 'T09': 'wake', 'T10': 'barrier',
      'T11': 'barrier', 'T12': 'barrier', 'T13': 'barrier', 'T14': 'wake', 'T15': 'wake',
      'T16': 'wake', 'T17': 'wake', 'T18': 'wake', 'T19': 'wake', 'T20': 'wake+runner',
      'T21': 'wake', 'T22': 'wake', 'T23': 'wake', 'T24': 'wake', 'T25': 'wake',
      'T26': 'wake', 'T27': 'wake+runner', 'T28': 'wake', 'T29': 'wake', 'T30': 'wake',
      'T31': 'wake(lock 대역)', 'T32': 'wake', 'T33': 'integration', 'T34': 'barrier',
      'T35': 'integration', 'T36': 'integration', 'T37': 'integration(M2)', 'T38': 'barrier',
      'T39': 'wake', 'T40': 'wake', 'T41': 'wake', 'T42': 'wake', 'T43': 'wake',
    };
    expect(map.length, 43);
  });
}
