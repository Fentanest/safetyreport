// Astra M1f Dart 670b6b74 재대조 R2-P2-A~E: 고정 반례 B1~B6·C1·E1·A1~A3의 기대 동작.

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/services/background_login_check.dart'
    show dispatchCampaignWake;

import '../../catchup/catchup_harness.dart' as m2;
import 'control_harness.dart';
import 'fake_native.dart';

class _CountingUnit extends ClosureUnit {
  _CountingUnit(String name, this.counter)
    : super(
        name: name,
        runFn: (c, f, ch) async {
          counter.runs++;
          return const UnitRunResult(UnitResultKind.progress);
        },
        dueFn: (_) async => const OwnerDue.noWake(),
      );
  final _Count counter;
}

class _Count {
  int runs = 0;
}

/// capability가 있으면서 grant:false인 beginBootstrap 응답(replay)을 흉내 낸다.
ControlInvoker _replayBootstrap(
  FakeNative native,
) => (String method, Map<String, Object?> args) async {
  if (method == 'beginBootstrap') {
    return {
      'protocol': 1,
      'code': 'Recovering',
      'grant': false,
      'replayed': true,
      'capability': 'cap-old',
    };
  }
  return native.invoke(method, args);
};

/// 캡처 직전에 훅을 실행한다(auth capture 때 DB incarnation이 바뀌는 수열).
class _PreHookFence implements AuthFencePort {
  _PreHookFence(this.inner, this.before);
  final AuthFencePort inner;
  final Future<void> Function() before;
  @override
  Future<AuthTicket> captureTicket(AuthSessionReader reader,
      {Map<String, Object?> scope = const {}}) async {
    await before();
    return inner.captureTicket(reader, scope: scope);
  }

  @override
  Future<String?> checkInTx(dynamic tx, AuthTicket ticket) =>
      inner.checkInTx(tx, ticket);
}

void main() {
  late CH h;
  late FakeNative native;
  late m2.Harness mh;
  setUp(() async {
    h = await CH.create(); // native bound 'dbA'
    native = FakeNative(h);
    mh = await m2.Harness.create();
    await mh.store.setMeta('db_incarnation', 'dbA');
    CampaignSliceWiring.enabled = true;
    CampaignSliceWiring.invoker = native.invoke;
  });
  tearDown(() async {
    CampaignSliceWiring.enabled = false;
    CampaignSliceWiring.units.clear();
    CampaignSliceWiring.invoker = null;
    ConsentCatchup.authFence = null;
    ConsentCatchup.authSessionReader = null;
    await mh.dispose();
    await h.dispose();
  });

  void validAuth() {
    ConsentCatchup.authFence = mh.fence;
    ConsentCatchup.authSessionReader = mh.reader;
  }

  group('R2-P2-A DB 접근은 권한 아래에서만', () {
    test('B1 Recovering + campaignBootstrap + 유효 auth: bootstrap만, driver·업무 body 0', () async {
      await h.dispose();
      h = await CH.createUnbound();
      native = FakeNative(h);
      CampaignSliceWiring.invoker = native.invoke;
      await mh.store.db.rawDelete("DELETE FROM meta WHERE key='db_incarnation'");
      validAuth();
      final cnt = _Count();
      CampaignSliceWiring.units.add(_CountingUnit('U-M2', cnt));
      var opens = 0;
      final r = await dispatchCampaignWake({'campaignBootstrap': true}, openStore: () async {
        opens++;
        return mh.store;
      });
      expect(r, 'executed');
      expect(opens, 1);
      expect(cnt.runs, 0);
      expect(await h.count('participant'), 0, reason: 'bootstrap은 driver를 입장시키지 않는다');
      expect((await h.l.snapshotControl())['bound_db_uuid'], isNotNull);
    });

    test('B2 handle 없는 legacy wake: 업무 DB open 0, native 재평가만', () async {
      var opens = 0;
      final before = (await h.l.snapshotControl())['evaluation_req_seq'] as int;
      final r = await dispatchCampaignWake({'task': 'community-campaign-wake'},
          openStore: () async {
        opens++;
        return mh.store;
      });
      expect(r, 'deferred');
      expect(opens, 0);
      expect((await h.l.snapshotControl())['evaluation_req_seq'] as int, greaterThan(before));
    });

    test('B3 Ready+Held에서 정상 runner 진입: 입장 거절 전 업무 DB 조회 0', () async {
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      expect((await c.acquireStop(ownerId: 'acct', ttlMs: 5000)).code, 'Held');
      var reads = 0;
      final r = await CampaignSliceRunner(
        client: c,
        units: const [],
        dbUuid: () async => 'dbA',
        localDbUuid: () async {
          reads++;
          return 'dbA';
        },
        wallMs: () => h.wall,
        newId: h.req,
      ).runSlice('foreground');
      expect(r.status, SliceStatus.waiting);
      expect(reads, 0);
    });

    test('B6 bootstrap replay(capability는 있으나 grant:false): DB callback 0', () async {
      var opens = 0;
      CampaignSliceWiring.invoker = _replayBootstrap(native);
      final r = await CampaignSliceWiring.runBootstrapOnly(() async {
        opens++;
        return mh.store;
      });
      expect(r!.reason, 'bootstrap_no_grant');
      expect(opens, 0);
    });
  });

  group('R2-P2-B claimed Reserved handle의 소유 수명', () {
    Future<String> claimed() async {
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      final e = await c.enterOrCoalesceDriver('dbA');
      expect(e.code, 'Reserved');
      return e.data['handle'] as String;
    }

    test('B4 auth_fence_unavailable: handle이 입장·종료되고 슬롯이 풀린다', () async {
      final handle = await claimed();
      final cnt = _Count();
      CampaignSliceWiring.units.add(_CountingUnit('U-M2', cnt));
      final r = await CampaignSliceWiring.runSliceFromTrigger(mh.store, 'wake',
          claimedHandle: handle);
      expect(r!.reason, 'auth_fence_unavailable');
      expect(cnt.runs, 0);
      expect(await h.pstate(handle), 'ended', reason: 'reserved로 남지 않는다');
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      expect((await c.enterOrCoalesceDriver('dbA')).code, 'Reserved',
          reason: '다음 trigger가 죽은 예약에 합쳐지지 않는다');
    });

    test('B5 native bound dbA, 로컬 dbB: Running handle로 DbResetObserved, 예약으로 남지 않는다', () async {
      await mh.store.setMeta('db_incarnation', 'dbB');
      final handle = await claimed();
      final before = (await h.l.snapshotControl())['reset_state'];
      validAuth();
      final cnt = _Count();
      CampaignSliceWiring.units.add(_CountingUnit('U-M2', cnt));
      final r = await CampaignSliceWiring.runSliceFromTrigger(mh.store, 'wake',
          claimedHandle: handle);
      expect(r!.reason, 'DbMismatch');
      expect(cnt.runs, 0);
      final st = await h.pstate(handle);
      expect(st, isNot('reserved'));
      expect(st, isNot('running'));
      expect((await h.l.snapshotControl())['reset_state'], isNot(before),
          reason: 'reset 복구가 시작된다');
    });

    test('입장 거절(Stop)된 claimed handle도 종료된다', () async {
      final handle = await claimed();
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      await c.acquireStop(ownerId: 'acct', ttlMs: 5000);
      validAuth();
      final r = await CampaignSliceWiring.runSliceFromTrigger(mh.store, 'wake',
          claimedHandle: handle);
      expect(r!.status, SliceStatus.waiting);
      expect(await h.pstate(handle), 'ended');
    });
  });

  test('C1 networkAllowed=false: 최종 계획도 같은 gate로 평가, inner due 호출 0·NoWake', () async {
    final c = CampaignControlClient(native.invoke, newRequestId: h.req);
    await c.status();
    var innerDue = 0;
    final inner = ClosureUnit(
      name: 'U-R',
      runFn: (ctx, f, ch) async => const UnitRunResult(UnitResultKind.progress),
      dueFn: (ctx) async {
        innerDue++;
        return OwnerDue.runnableAt(ctx.sampleNowMs);
      },
    );
    var gate = 0;
    final r = await CampaignSliceRunner(
      client: c,
      units: [NetworkGatedUnit(inner)],
      dbUuid: () async => 'dbA',
      wallMs: () => h.wall,
      newId: h.req,
      networkAllowed: () async {
        gate++;
        return false;
      },
    ).runSlice('periodic');
    expect(r.status, SliceStatus.ran);
    expect(innerDue, 0);
    expect(gate, greaterThanOrEqualTo(2), reason: '실행 gate와 계획 gate를 각각 평가');
    expect(r.plan!.semantic, IntentSemantic.none);
  });

  group('R2-P2-E 실행 identity 결합', () {
    Future<CampaignSliceRunner> runnerWith({
      required M2Unit unit,
      AuthFencePort? fence,
    }) async {
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      return CampaignSliceRunner(
        client: c,
        units: [unit],
        dbUuid: () async => 'dbA',
        localDbUuid: () async => mh.store.meta('db_incarnation'),
        authFence: fence ?? mh.fence,
        sessionReader: mh.reader,
        wallMs: () => h.wall,
        newId: h.req,
      );
    }

    M2Unit m2unit({Future<void> Function()? beforeGate}) =>
        _HookedM2(
          beforeGate,
          engine: mh.engine(tuning: const CatchupTuning(batchSize: 1, maxBatches: 10)),
          protocol: () async => CatchupProtocol.v3,
          directive: () async => m2.directive(),
          verify: () async => true,
        );

    Future<int> journalG1() async =>
        (await mh.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'")).length;

    test('A1 slice가 g1을 고정한 뒤 g2 재로그인: M2는 g1로만 검증되어 거절, 새 journal 0', () async {
      await mh.schedule();
      for (var i = 0; i < 3; i++) {
        await mh.journal('r-$i', i + 1, grant: 'g0');
      }
      final owner = mh.sessionOwner!;
      final run = await runnerWith(
        unit: m2unit(beforeGate: () => mh.switchAuth(owner, login: 'li-g2')),
      );
      final r = await run.runSlice('foreground');
      expect(await journalG1(), 0);
      expect(r.trace, contains('stop:U-M2'));
    });

    test('A2 withAuthWrite: ticket DB·fence DB·실제 DB 중 하나라도 다르면 쓰기 0', () async {
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      final ex = ControlExecutor(control: c, newRequestId: h.req);
      final res = await c.reserveUnit(requestId: h.req(), unit: 'U-M2', dbUuid: 'dbA');
      final handle = res.data['handle'] as String;
      await c.enterUnit(handle, h.req());
      final fence = UnitFence(handle: handle, dbUuid: 'dbA', scope: null);
      final good = await mh.fence.captureTicket(mh.reader);
      final foreignTicket = AuthTicket(
        dbUuid: 'dbB',
        authGeneration: good.authGeneration,
        ownerId: good.ownerId,
        loginInstance: good.loginInstance,
      );
      var wrote = false;
      Future<void> body(tx) async {
        wrote = true;
        await tx.insert('meta', {'key': 'foreign', 'value': '1'});
      }

      await expectLater(
        ex.withAuthWrite<void>(
            fence: fence, store: mh.store, authFence: mh.fence, ticket: foreignTicket, body: body),
        throwsA(isA<AuthStale>()),
      );
      expect(wrote, isFalse);
      // 실제 DB가 바뀐 경우(ticket·fence는 dbA)
      await mh.store.setMeta('db_incarnation', 'dbB');
      await expectLater(
        ex.withAuthWrite<void>(
            fence: fence, store: mh.store, authFence: mh.fence, ticket: good, body: body),
        throwsA(isA<AuthStale>()),
      );
      expect(wrote, isFalse);
      expect(await mh.store.meta('foreign'), isNull);
    });

    test('A3 사전 UUID 읽기(dbA) 뒤 auth capture 때 DB가 dbB: DB 불일치 처리, 새 journal 0', () async {
      await mh.schedule();
      await mh.journal('r-1', 1, grant: 'g0');
      final run = await runnerWith(
        unit: m2unit(),
        fence: _PreHookFence(mh.fence, () => mh.store.setMeta('db_incarnation', 'dbB')),
      );
      final r = await run.runSlice('foreground');
      expect(r.reason, 'DbMismatch');
      expect(await journalG1(), 0);
    });

    test('A3b ticket은 dbA인데 이후 실제 DB가 dbB: M2 tx 안 identity 검사로 거절', () async {
      await mh.schedule();
      await mh.journal('r-1', 1, grant: 'g0');
      final run = await runnerWith(
        unit: m2unit(beforeGate: () => mh.store.setMeta('db_incarnation', 'dbB')),
      );
      final r = await run.runSlice('foreground');
      expect(await journalG1(), 0);
      expect(r.trace, contains('stop:U-M2'));
    });

    test('대조군: 모든 identity가 같으면 정상 실행되고 journal이 추가된다', () async {
      await mh.schedule();
      for (var i = 0; i < 2; i++) {
        await mh.journal('r-$i', i + 1, grant: 'g0');
      }
      final run = await runnerWith(unit: m2unit());
      final r = await run.runSlice('foreground');
      expect(r.status, SliceStatus.ran);
      expect(await journalG1(), 2);
    });
  });
}

class _HookedM2 extends M2Unit {
  _HookedM2(this.before, {required super.engine, required super.protocol,
      required super.directive, required super.verify});
  final Future<void> Function()? before;
  bool _done = false;
  @override
  Future<bool> gateAllows(SliceContext c) async {
    if (before != null && !_done) {
      _done = true;
      await before!();
    }
    return super.gateAllows(c);
  }
}
