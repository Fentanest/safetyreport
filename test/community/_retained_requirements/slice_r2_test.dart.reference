// Astra M1f Dart 670b6b74 재대조 R2-P2-A~E: 고정 반례 B1~B6·C1·E1·A1~A3의 기대 동작.

import 'dart:async';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import '../../catchup/test_auth_fence.dart' show TestAuthTicket;

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/slice/campaign_lifecycle.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:safetyreport/community/community_store.dart';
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
ControlInvoker _replayBootstrap(FakeNative native) =>
    (String method, Map<String, Object?> args) async {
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
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async {
    await before();
    return inner.captureTicket(reader, execution: execution, scope: scope);
  }

  @override
  Future<void> checkInTx(dynamic tx, AuthTicket ticket, AuthWriteContext wc) =>
      inner.checkInTx(tx, ticket, wc);

  @override
  Future<T> withAuthWrite<T>({
    required AuthTicket ticket,
    required AuthExecutionContext execution,
    required AuthSqlAction<T> action,
  }) =>
      inner.withAuthWrite(ticket: ticket, execution: execution, action: action);
}

void main() {
  late CH h;
  late FakeNative native;
  late m2.Harness mh;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    h = await CH.create(); // native bound 'dbA'
    native = FakeNative(h);
    mh = await m2.Harness.create();
    await mh.bindDbUuid('dbA');
    CampaignSliceWiring.enabled = true;
    CampaignSliceWiring.invoker = native.invoke;
  });
  tearDown(() async {
    CampaignSliceWiring.enabled = false;
    CampaignSliceWiring.units.clear();
    CampaignSliceWiring.invoker = null;
    ConsentCatchup.authFenceFactory = null;
    ConsentCatchup.authSessionReader = null;
    await mh.dispose();
    await h.dispose();
  });

  void validAuth() {
    ConsentCatchup.authFenceFactory = (_, _) => mh.fence;
    ConsentCatchup.authSessionReader = mh.reader;
  }

  group('R2-P2-A DB 접근은 권한 아래에서만', () {
    test('B1 공통 Recovering bootstrap: 유효 권한 아래 DB만 확인, 제품 body0', () async {
      await h.dispose();
      h = await CH.createUnbound();
      native = FakeNative(h);
      CampaignSliceWiring.invoker = native.invoke;
      await mh.store.db.rawDelete(
        "DELETE FROM meta WHERE key='db_incarnation'",
      );
      validAuth();
      final cnt = _Count();
      CampaignSliceWiring.units.add(_CountingUnit('U-M2', cnt));
      var opens = 0;
      final r = await AuthControlBootstrap(
        client: CampaignControlClient(native.invoke, newRequestId: h.req),
        bootstrapDb: () async {
          opens++;
          return AuthControlWiring.ensureDbIncarnation(mh.store);
        },
        newId: h.req,
      ).run();
      expect(r.status, ControlBootstrapStatus.ran);
      expect(r.reason, 'BootstrapReady');
      expect(opens, 1);
      expect(cnt.runs, 0);
      expect(
        await h.count('participant'),
        0,
        reason: 'bootstrap은 driver를 입장시키지 않는다',
      );
      expect((await h.l.snapshotControl())['bound_db_uuid'], isNotNull);
    });

    test('B2 폐지된 legacy wake: 업무 DB open0·native 재평가0', () async {
      var opens = 0;
      final before = (await h.l.snapshotControl())['evaluation_req_seq'] as int;
      final r = await dispatchCampaignWake(
        {'task': 'community-campaign-wake'},
        openStore: () async {
          opens++;
          return mh.store;
        },
      );
      expect(r, isA<NotAdmitted>());
      expect((r as NotAdmitted).reason, 'feature_retired');
      expect(opens, 0);
      expect(
        (await h.l.snapshotControl())['evaluation_req_seq'] as int,
        before,
      );
    });

    test('B3 Ready+Held에서 정상 runner 진입: 입장 거절 전 업무 DB 조회 0', () async {
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      expect((await c.acquireStop(ownerId: 'acct', ttlMs: 5000)).code, 'Held');
      var reads = 0;
      final r = await nativeControlRunner(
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

    test(
      'B6 bootstrap replay(capability는 있으나 grant:false): DB callback 0',
      () async {
        var opens = 0;
        final recovering = await CH.createUnbound();
        addTearDown(recovering.dispose);
        CampaignSliceWiring.invoker = _replayBootstrap(FakeNative(recovering));
        final r = await CampaignSliceWiring.runBootstrapOnly(() async {
          opens++;
          return mh.store;
        });
        expect(
          r!.reason,
          'bootstrap_observed',
          reason: 'capability는 있으나 최초 grant가 아닌 응답 = 다른 실행의 관찰(완료 proof 없음)',
        );
        expect(r.completion, isNull);
        expect(opens, 0);
      },
    );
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
      final r = await CampaignSliceWiring.runSliceFromTrigger(
        mh.store,
        'wake',
        claimedHandle: handle,
      );
      expect(r!.reason, 'auth_fence_unavailable');
      expect(cnt.runs, 0);
      expect(await h.pstate(handle), 'ended', reason: 'reserved로 남지 않는다');
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      expect(
        (await c.enterOrCoalesceDriver('dbA')).code,
        'Reserved',
        reason: '다음 trigger가 죽은 예약에 합쳐지지 않는다',
      );
    });

    test(
      'B5 native bound dbA, 로컬 dbB: Running handle로 DbResetObserved, 예약으로 남지 않는다',
      () async {
        await mh.store.setMeta('db_incarnation', 'dbB');
        final handle = await claimed();
        final before = (await h.l.snapshotControl())['reset_state'];
        validAuth();
        final cnt = _Count();
        CampaignSliceWiring.units.add(_CountingUnit('U-M2', cnt));
        final r = await CampaignSliceWiring.runSliceFromTrigger(
          mh.store,
          'wake',
          claimedHandle: handle,
        );
        expect(r!.reason, 'DbMismatch');
        expect(cnt.runs, 0);
        final st = await h.pstate(handle);
        expect(st, isNot('reserved'));
        expect(st, isNot('running'));
        expect(
          (await h.l.snapshotControl())['reset_state'],
          isNot(before),
          reason: 'reset 복구가 시작된다',
        );
      },
    );

    test('입장 거절(Stop)된 claimed handle도 종료된다', () async {
      final handle = await claimed();
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      await c.acquireStop(ownerId: 'acct', ttlMs: 5000);
      validAuth();
      final r = await CampaignSliceWiring.runSliceFromTrigger(
        mh.store,
        'wake',
        claimedHandle: handle,
      );
      expect(r!.status, SliceStatus.waiting);
      expect(await h.pstate(handle), 'ended');
    });
  });

  test(
    'C1 networkAllowed=false: 최종 계획도 같은 gate로 평가, inner due 호출 0·NoWake',
    () async {
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      var innerDue = 0;
      final inner = ClosureUnit(
        name: 'U-R',
        runFn: (ctx, f, ch) async =>
            const UnitRunResult(UnitResultKind.progress),
        dueFn: (ctx) async {
          innerDue++;
          return OwnerDue.runnableAt(ctx.sampleNowMs);
        },
      );
      var gate = 0;
      final r = await nativeControlRunner(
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
    },
  );

  group('R2-P2-E 실행 identity 결합', () {
    Future<CampaignSliceRunner> runnerWith({
      required M2Unit unit,
      AuthFencePort? fence,
    }) async {
      final c = CampaignControlClient(native.invoke, newRequestId: h.req);
      await c.status();
      return nativeControlRunner(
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

    M2Unit m2unit({Future<void> Function()? beforeGate}) => _HookedM2(
      beforeGate,
      engine: mh.engine(
        tuning: const CatchupTuning(batchSize: 1, maxBatches: 10),
      ),
      protocol: () async => CatchupProtocol.v3,
      directive: () async => m2.directive(),
      verify: () async => true,
    );

    Future<int> journalG1() async => (await mh.rows(
      "SELECT 1 FROM source_journal WHERE consent_grant_id='g1'",
    )).length;

    test(
      'A1 slice가 g1을 고정한 뒤 g2 재로그인: M2는 g1로만 검증되어 거절, 새 journal 0',
      () async {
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
      },
    );

    test(
      'A2 withAuthWrite: ticket DB·fence DB·실제 DB 중 하나라도 다르면 쓰기 0',
      () async {
        final c = CampaignControlClient(native.invoke, newRequestId: h.req);
        await c.status();
        final ex = ControlExecutor(control: c, newRequestId: h.req);
        final parent = await startDriver(c, h.req);
        OwnershipBroker.engine.debugAdoptRunning(
          parent,
          'dbA',
          kind: OpKind.driver,
        );
        var wrote = false;
        await runFixtureAuthUnit<void>(
          client: c,
          executor: ex,
          store: mh.store,
          authority: mh.fence,
          reader: mh.reader,
          parent: parent,
          dbUuid: 'dbA',
          scope: await mh.engine().requestedAuthScope(),
          body: (good, execution, unit) async {
            final foreign = TestAuthTicket(
              dbUuid: 'dbB',
              authGeneration: good.authGeneration,
              ownerId: good.ownerId,
              loginInstance: good.loginInstance,
            );
            Future<void> sql(tx, wc) async {
              wrote = true;
              await tx.insert('meta', {'key': 'foreign', 'value': '1'});
            }

            await expectLater(
              ex.withAuthWrite<void>(
                fence: unit,
                store: mh.store,
                authFence: mh.fence,
                ticket: foreign,
                execution: execution,
                body: sql,
              ),
              throwsA(isA<AuthStale>()),
            );
            expect(wrote, isFalse);
            await mh.store.setMeta('db_incarnation', 'dbB');
            await expectLater(
              ex.withAuthWrite<void>(
                fence: unit,
                store: mh.store,
                authFence: mh.fence,
                ticket: good,
                execution: execution,
                body: sql,
              ),
              throwsA(isA<AuthStale>()),
            );
          },
        );
        expect(wrote, isFalse);
        expect(await mh.store.meta('foreign'), isNull);
      },
    );

    test(
      'A3 사전 UUID 읽기(dbA) 뒤 auth capture 때 DB가 dbB: DB 불일치 처리, 새 journal 0',
      () async {
        await mh.schedule();
        await mh.journal('r-1', 1, grant: 'g0');
        final run = await runnerWith(
          unit: m2unit(),
          fence: _PreHookFence(
            mh.fence,
            () => mh.store.setMeta('db_incarnation', 'dbB'),
          ),
        );
        final r = await run.runSlice('foreground');
        expect(r.reason, 'DbMismatch');
        expect(await journalG1(), 0);
      },
    );

    test('A3b ticket은 dbA인데 이후 실제 DB가 dbB: M2 tx 안 identity 검사로 거절', () async {
      await mh.schedule();
      await mh.journal('r-1', 1, grant: 'g0');
      final run = await runnerWith(
        unit: m2unit(
          beforeGate: () => mh.store.setMeta('db_incarnation', 'dbB'),
        ),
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
  r3Tests(() => h, () => native, () => mh, validAuth);
  r4Tests(() => h, () => native, () => mh, validAuth);
  r5Tests(() => h, () => native, () => mh.store);
  r3ContractTests(() => h, () => native, () => mh);
  r6Tests(() => h, () => native);
  boundCacheTest();
}

/// [fail]이 true를 돌려주는 호출을 native 처리 **전에** 일회성(또는 계속) 실패시킨다.
ControlInvoker _flaky(FakeNative native, bool Function(String method) fail) =>
    (String method, Map<String, Object?> args) async {
      if (fail(method)) {
        throw PlatformException(code: 'Unavailable', message: 'injected');
      }
      return native.invoke(method, args);
    };

void r3Tests(
  CH Function() hh,
  FakeNative Function() nn,
  m2.Harness Function() mm,
  void Function() validAuth,
) {
  group('R3-P2-A 입장 전 예외의 상태 정리', () {
    Future<String> claimedHandle() async {
      final c = CampaignControlClient(nn().invoke, newRequestId: hh().req);
      await c.status();
      return (await c.enterOrCoalesceDriver('dbA')).data['handle'] as String;
    }

    Future<String> nextEnter() async {
      final c = CampaignControlClient(nn().invoke, newRequestId: hh().req);
      await c.status();
      return (await c.enterOrCoalesceDriver('dbA')).code;
    }

    test(
      'foreground 신규 예약의 enterUnit 예외: 예약이 ended, 다음 입장은 Reserved',
      () async {
        var fired = false;
        CampaignSliceWiring.invoker = _flaky(nn(), (m) {
          if (m == 'enterUnit' && !fired) {
            fired = true;
            return true;
          }
          return false;
        });
        validAuth();
        final r = await CampaignSliceWiring.runSliceFromTrigger(
          mm().store,
          'foreground',
        );
        expect(
          r!.status,
          SliceStatus.ran,
          reason: '같은 requestId로 재시도한 입장이 최초 grant를 받아 정상 진행한다',
        );
        expect(await hh().count('participant', where: "state!='ended'"), 0);
        CampaignSliceWiring.invoker = nn().invoke;
        expect(await nextEnter(), 'Reserved', reason: 'Coalesced로 합쳐지지 않는다');
      },
    );

    test('claimed 예약의 enterUnit 예외: 예약이 ended, 다음 입장은 Reserved', () async {
      final handle = await claimedHandle();
      var fired = false;
      CampaignSliceWiring.invoker = _flaky(nn(), (m) {
        if (m == 'enterUnit' && !fired) {
          fired = true;
          return true;
        }
        return false;
      });
      validAuth();
      final r = await CampaignSliceWiring.runSliceFromTrigger(
        mm().store,
        'wake',
        claimedHandle: handle,
      );
      expect(r!.status, SliceStatus.ran, reason: '같은 requestId 재시도로 입장해 진행');
      expect(await hh().pstate(handle), 'ended');
      CampaignSliceWiring.invoker = nn().invoke;
      expect(await nextEnter(), 'Reserved');
    });

    test('foreground 신규 예약: enterUnit이 계속 실패하면 이 호출이 만든 예약을 End한다', () async {
      CampaignSliceWiring.invoker = _flaky(nn(), (m) => m == 'enterUnit');
      validAuth();
      final r = await CampaignSliceWiring.runSliceFromTrigger(
        mm().store,
        'foreground',
      );
      expect(r!.status, SliceStatus.unavailable);
      expect(await hh().count('participant', where: "state!='ended'"), 0);
      CampaignSliceWiring.invoker = nn().invoke;
      expect(await nextEnter(), 'Reserved');
    });

    test(
      'claimed handle: enterUnit이 계속 실패하면 End하지 않고 의무를 보존(cleanup_pending)',
      () async {
        final handle = await claimedHandle();
        CampaignSliceWiring.invoker = _flaky(nn(), (m) => m == 'enterUnit');
        validAuth();
        final r = await CampaignSliceWiring.runSliceFromTrigger(
          mm().store,
          'wake',
          claimedHandle: handle,
        );
        expect(r!.reason, 'cleanup_pending');
        expect(
          await hh().pstate(handle),
          'reserved',
          reason: '받은 handle의 원 실행 여부를 모른다',
        );
      },
    );

    test(
      'claimed 예약을 받은 새 client의 첫 status 실패: status를 재시도해 epoch를 얻은 뒤 정리',
      () async {
        final handle = await claimedHandle();
        var statusCalls = 0;
        CampaignSliceWiring.invoker = _flaky(
          nn(),
          (m) => m == 'status' && statusCalls++ == 0,
        );
        // auth 공급 없음 → 입장 뒤 auth_fence_unavailable로 대기, driver는 종료된다.
        final r = await CampaignSliceWiring.runSliceFromTrigger(
          mm().store,
          'wake',
          claimedHandle: handle,
        );
        expect(r!.reason, 'auth_fence_unavailable');
        expect(await hh().pstate(handle), 'ended');
        CampaignSliceWiring.invoker = nn().invoke;
        expect(await nextEnter(), 'Reserved');
      },
    );

    test('status가 끝내 실패하면 cleanup_pending을 알리고 예약은 그대로(종료 의무 유지)', () async {
      final handle = await claimedHandle();
      CampaignSliceWiring.invoker = _flaky(nn(), (m) => m == 'status');
      final r = await CampaignSliceWiring.runSliceFromTrigger(
        mm().store,
        'wake',
        claimedHandle: handle,
      );
      expect(r!.reason, 'cleanup_pending');
      expect(r.trace, contains('cleanup_pending:$handle'));
      expect(await hh().pstate(handle), 'reserved', reason: '거짓 종료를 꾸미지 않는다');
    });

    test('입장 예외 뒤 end도 계속 실패: cleanup_pending(숨기지 않음)', () async {
      final handle = await claimedHandle();
      CampaignSliceWiring.invoker = _flaky(
        nn(),
        (m) => m == 'enterUnit' || m == 'end',
      );
      validAuth();
      final r = await CampaignSliceWiring.runSliceFromTrigger(
        mm().store,
        'wake',
        claimedHandle: handle,
      );
      expect(r!.reason, 'cleanup_pending');
      expect(r.trace, contains('cleanup_pending:$handle'));
      // 채널이 회복되면 같은 handle을 다시 끝낼 수 있다(의무 보존).
      CampaignSliceWiring.invoker = nn().invoke;
      final c = CampaignControlClient(nn().invoke, newRequestId: hh().req);
      await c.status();
      expect((await c.end(handle, hh().req())).status, anyOf('Ok', 'Ended'));
      expect(await nextEnter(), 'Reserved');
    });
  });

  group('R3-P2-B 로컬 UUID 소실 = DbResetObserved(null)', () {
    Future<Object?> resetState() async =>
        (await hh().l.snapshotControl())['reset_state'];

    test(
      'bound dbA/Ready에서 meta.db_incarnation 행 소실: Running handle로 null 통지, 입장 차단',
      () async {
        validAuth();
        await mm().store.db.rawDelete(
          "DELETE FROM meta WHERE key='db_incarnation'",
        );
        final before = await resetState();
        final cnt = _Count();
        CampaignSliceWiring.units.add(_CountingUnit('U-M2', cnt));
        final r = await CampaignSliceWiring.runSliceFromTrigger(
          mm().store,
          'foreground',
        );
        expect(r!.reason, 'db_unidentified');
        expect(r.trace, contains('db_lost'));
        expect(cnt.runs, 0);
        expect(await resetState(), isNot(before), reason: 'reset 복구가 시작된다');
        final c = CampaignControlClient(nn().invoke, newRequestId: hh().req);
        await c.status();
        expect(
          (await c.enterOrCoalesceDriver('dbA')).code,
          isNot('Reserved'),
          reason: '원장이 DB 정체성을 다시 확인할 때까지 admission이 닫힌다',
        );
        expect(
          await CampaignSliceWiring.readDbIncarnation(mm().store),
          isNull,
          reason: '정상 경로가 새 UUID를 만들지 않는다',
        );
      },
    );

    test('UUID 읽기 예외는 소실이 아니다(Unknown): reset 통지 없음, 업무 0, 다음 입장 가능', () async {
      final c = CampaignControlClient(nn().invoke, newRequestId: hh().req);
      await c.status();
      final before = await resetState();
      final r = await nativeControlRunner(
        client: c,
        units: const [],
        dbUuid: () async => 'dbA',
        localDbUuid: () async => throw StateError('disk'),
        wallMs: () => hh().wall,
        newId: hh().req,
      ).runSlice('foreground');
      expect(r.reason, 'db_unreadable');
      expect(await resetState(), before);
      expect(await hh().count('participant', where: "state!='ended'"), 0);
      expect((await c.enterOrCoalesceDriver('dbA')).code, 'Reserved');
    });

    test('유닛 tx 안에서 UUID 소실 발견: 진행 중 tx가 끝난 뒤 null 통지, 업무 쓰기 0', () async {
      await mm().schedule();
      await mm().journal('r-1', 1, grant: 'g0');
      validAuth();
      final before = await resetState();
      final unit = _HookedM2(
        () => mm().store.db.rawDelete(
          "DELETE FROM meta WHERE key='db_incarnation'",
        ),
        engine: mm().engine(),
        protocol: () async => CatchupProtocol.v3,
        directive: () async => m2.directive(),
        verify: () async => true,
      );
      CampaignSliceWiring.units.add(unit);
      final r = await CampaignSliceWiring.runSliceFromTrigger(
        mm().store,
        'foreground',
      );
      expect(r!.trace, containsAll(['stop:U-M2', 'db_lost']));
      expect(await resetState(), isNot(before));
      expect(
        await mm().rows(
          "SELECT 1 FROM source_journal WHERE consent_grant_id='g1'",
        ),
        isEmpty,
      );
    });
  });
}

/// 호출별 대본: 'throw' → PlatformException(Unavailable), 'busy' → code Busy(정상 대기 응답), null → 통과.
ControlInvoker _scripted(
  FakeNative native,
  Map<String, List<String?>> script, {
  Map<String, int>? calls,
}) => (String method, Map<String, Object?> args) async {
  calls?[method] = (calls[method] ?? 0) + 1;
  final q = script[method];
  final step = (q == null || q.isEmpty) ? null : q.removeAt(0);
  if (step == 'throw') {
    throw PlatformException(code: 'Unavailable', message: 'injected');
  }
  if (step == 'busy') {
    return {'protocol': 1, 'code': 'Busy', 'grant': false, 'replayed': false};
  }
  return native.invoke(method, args);
};

void r4Tests(
  CH Function() hh,
  FakeNative Function() nn,
  m2.Harness Function() mm,
  void Function() validAuth,
) {
  group('R4-P2-A 종료 응답 code별 처리 (Busy는 성공이 아니다)', () {
    ({CampaignControlClient c, ControlExecutor ex}) rig(
      Map<String, List<String?>> script,
      Map<String, int> calls,
    ) {
      final c = CampaignControlClient(
        _scripted(nn(), script, calls: calls),
        newRequestId: hh().req,
      );
      return (c: c, ex: ControlExecutor(control: c, newRequestId: hh().req));
    }

    test('child end가 Busy를 한 번 돌려주면 재시도해 Ended를 확인한다', () async {
      final calls = <String, int>{};
      final r = rig({
        'end': ['busy'],
      }, calls);
      await r.c.status();
      final parent = await startDriver(r.c, hh().req);
      final out = await r.ex.withUnit<int>(
        unit: 'U-M2',
        dbUuid: 'dbA',
        scope: null,
        parent: parent,
        body: (f, ch) async => 7,
      );
      expect(out.value, 7);
      expect(calls['end'], 2);
      expect(
        await hh().count(
          'participant',
          where: "state!='ended' AND handle!='$parent'",
        ),
        0,
      );
    });

    test('Busy가 계속되면 UnitCleanupPending (participant는 running으로 보존)', () async {
      final r = rig({
        'end': ['busy', 'busy', 'busy'],
      }, {});
      await r.c.status();
      final parent = await startDriver(r.c, hh().req);
      await expectLater(
        r.ex.withUnit<int>(
          unit: 'U-M2',
          dbUuid: 'dbA',
          scope: null,
          parent: parent,
          body: (f, ch) async => 1,
        ),
        throwsA(isA<UnitCleanupPending>()),
      );
      expect(
        await hh().count(
          'participant',
          where: "state='running' AND handle!='$parent'",
        ),
        1,
        reason: '거짓 Ended를 꾸미지 않는다',
      );
    });

    test('driver finish가 Busy: 재시도해 확인한다', () async {
      final calls = <String, int>{};
      final r = rig({
        'finishDriverWithoutPlan': ['busy'],
      }, calls);
      await r.c.status();
      final e = await r.c.enterOrCoalesceDriver('dbA');
      final handle = e.data['handle'] as String;
      final out = await r.ex.withReservedUnit<int>(
        handle: handle,
        dbUuid: 'dbA',
        scope: null,
        isDriver: true,
        body: (f, ch) async => 3,
      );
      expect(out.value, 3);
      expect(calls['finishDriverWithoutPlan'], 2);
      expect(await hh().pstate(handle), 'ended');
    });

    test('actualTxnEnd가 한 번 실패해도 permit 종료 통지를 재시도해 Closed', () async {
      final r = rig({
        'actualTxnEnd': ['throw'],
      }, {});
      await r.c.status();
      final parent = await startDriver(r.c, hh().req);
      await r.ex.withUnit<void>(
        unit: 'U-M2',
        dbUuid: 'dbA',
        scope: null,
        parent: parent,
        body: (f, ch) async {
          final w = await r.ex.withWrite<int>(f, () async => 5);
          expect(w.value, 5);
        },
      );
      expect(await hh().count('permit', where: "state!='closed'"), 0);
    });

    test(
      '실제 write Future는 끝났는데 actualTxnEnd가 계속 실패: 열린 permit 의무를 UnitCleanupPending으로',
      () async {
        final r = rig({
          'actualTxnEnd': ['throw', 'throw', 'throw'],
        }, {});
        await r.c.status();
        final parent = await startDriver(r.c, hh().req);
        Object? caught;
        try {
          await r.ex.withUnit<void>(
            unit: 'U-M2',
            dbUuid: 'dbA',
            scope: null,
            parent: parent,
            body: (f, ch) async {
              await r.ex.withWrite<int>(f, () async => 5);
            },
          );
        } catch (e) {
          caught = e;
        }
        expect(caught, isA<UnitCleanupPending>());
        expect(await hh().count('permit', where: "state='inUse'"), 1);
      },
    );

    test('enterWrite 예외: tx 없이 permit을 abandon해 닫는다', () async {
      final r = rig({
        'enterWrite': ['throw', 'throw', 'throw'],
      }, {});
      await r.c.status();
      final parent = await startDriver(r.c, hh().req);
      await r.ex.withUnit<void>(
        unit: 'U-M2',
        dbUuid: 'dbA',
        scope: null,
        parent: parent,
        body: (f, ch) async {
          await expectLater(
            r.ex.withWrite<int>(f, () async => 1),
            throwsA(isA<ControlError>()),
          );
        },
      );
      expect(await hh().count('permit', where: "state!='closed'"), 0);
    });

    test('unitRetry 조회 실패는 하한 없음이 아니다: 유닛을 실행하지 않고, 계획도 확정하지 않는다', () async {
      final calls = <String, int>{};
      final c = CampaignControlClient(
        _scripted(nn(), {
          'unitRetry': List<String?>.filled(20, 'throw', growable: true),
        }, calls: calls),
        newRequestId: hh().req,
      );
      await c.status();
      final cnt = _Count();
      final r = await nativeControlRunner(
        client: c,
        units: [_CountingUnit('U-M2', cnt)],
        dbUuid: () async => 'dbA',
        wallMs: () => hh().wall,
        newId: hh().req,
      ).runSlice('foreground');
      expect(cnt.runs, 0, reason: '$r');
      expect(r.trace, contains('gate:U-M2:bound_unknown'), reason: '$r');
      expect(r.reason, 'due_unknown');
      expect(await hh().count('participant', where: "state!='ended'"), 0);
    });

    test('#23 closeProtected가 계속 실패하면 CleanupPending (완료로 위장하지 않음)', () async {
      final c = CampaignControlClient(
        _scripted(nn(), {
          'closeProtected': ['throw', 'throw', 'throw'],
        }),
        newRequestId: hh().req,
      );
      await c.status();
      var ran = 0;
      final res = await CampaignLifecycle(c).stopAndPrepare<int>(
        ownerId: 'acct',
        kind: ProtectedKind.communityPrepare,
        dbUuid: 'dbA',
        body: () async => ++ran,
      );
      expect(ran, 1);
      expect(res.status, 'CleanupPending');
    });
  });
}

void r5Tests(
  CH Function() hh,
  FakeNative Function() nn,
  CommunityStore Function() mm0,
) {
  group('R5-P2-A AlreadyEntered 관찰은 미사용 증거가 아니다', () {
    test(
      '같은 permit을 보는 두 번째 withWrite는 body 0이고 원 Future 종료 전에 permit을 닫지 않는다',
      () async {
        String? replayPermit;
        final c = CampaignControlClient((
          String m,
          Map<String, Object?> a,
        ) async {
          if (m == 'beginWrite' && replayPermit != null) {
            // 같은 beginWrite requestId 재생: 기존 permit을 그대로 돌려준다(grant:false).
            return {
              'protocol': 1,
              'code': 'Granted',
              'grant': false,
              'permitId': replayPermit,
            };
          }
          return nn().invoke(m, a);
        }, newRequestId: hh().req);
        await c.status();
        final ex = ControlExecutor(control: c, newRequestId: hh().req);
        final gate = Completer<void>();
        var secondBody = 0;
        final parent = await startDriver(c, hh().req);
        await ex.withUnit<void>(
          unit: 'U-M2',
          dbUuid: 'dbA',
          scope: null,
          parent: parent,
          body: (f, ch) async {
            final first = ex.withWrite<int>(f, () async {
              await gate.future;
              return 1;
            });
            // 원 실행이 permit을 InUse로 만들 때까지 기다린다.
            for (
              var i = 0;
              i < 200 &&
                  await hh().count('permit', where: "state='inUse'") == 0;
              i++
            ) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
            expect(await hh().count('permit', where: "state='inUse'"), 1);
            replayPermit =
                (await hh().l.rows(
                      'permit',
                      where: "state='inUse'",
                    )).single['id']
                    as String;
            final second = await ex.withWrite<int>(f, () async {
              secondBody++;
              return 2;
            });
            expect(second.didRun, isFalse);
            expect(
              second.grant,
              'Observer',
              reason: '같은 permit의 활성 owner가 있으면 관찰자',
            );
            expect(secondBody, 0);
            // 같은 engine이 아닌 호출(독립 broker): native가 AlreadyEntered를 돌려주는 경로
            final other = OwnershipBroker();
            other.debugAdoptRunning(f.handle, 'dbA');
            final third =
                await ControlExecutor(
                  control: c,
                  newRequestId: hh().req,
                  broker: other,
                ).withWrite<int>(f, () async {
                  secondBody++;
                  return 3;
                });
            expect(third.grant, 'AlreadyEntered');
            expect(secondBody, 0);
            // 원 Future가 아직 끝나지 않았다: InUse가 유지되어야 하고 drain도 닫힌 것으로 보면 안 된다.
            expect(await hh().count('permit', where: "state='inUse'"), 1);
            replayPermit = null;
            gate.complete();
            expect((await first).value, 1);
            expect(
              await hh().count('permit', where: "state!='closed'"),
              0,
              reason: '원 Future가 끝난 뒤 그 호출의 actualTxnEnd로만 닫힌다',
            );
          },
        );
      },
    );

    test(
      'claimed handle의 enterUnit이 AlreadyEntered: End하지 않고 관찰만 보고',
      () async {
        final c0 = CampaignControlClient(nn().invoke, newRequestId: hh().req);
        await c0.status();
        final handle =
            (await c0.enterOrCoalesceDriver('dbA')).data['handle'] as String;
        expect(
          (await c0.enterUnit(handle, hh().req())).data['grant'],
          isTrue,
        ); // 다른 실행이 이미 들어왔다
        final cnt = _Count();
        CampaignSliceWiring.units.add(_CountingUnit('U-M2', cnt));
        final r = await CampaignSliceWiring.runSliceFromTrigger(
          mm0(),
          'wake',
          claimedHandle: handle,
        );
        expect(r!.reason, 'AlreadyEntered');
        expect(r.trace, contains('observation_only:$handle'));
        expect(cnt.runs, 0);
        expect(await hh().pstate(handle), 'running', reason: '남의 실행을 끝내지 않는다');
      },
    );

    test(
      '#23 enterProtected 비grant(AlreadyEntered): 다른 실행의 보호 permit을 닫지 않는다',
      () async {
        var closeCalls = 0;
        final spy = CampaignControlClient((
          String m,
          Map<String, Object?> a,
        ) async {
          if (m == 'closeProtected') closeCalls++;
          if (m == 'enterProtected') {
            return {
              'protocol': 1,
              'code': 'AlreadyEntered',
              'grant': false,
              'replayed': false,
            };
          }
          return nn().invoke(m, a);
        }, newRequestId: hh().req);
        await spy.status();
        var ran = 0;
        final res = await CampaignLifecycle(spy).stopAndPrepare<int>(
          ownerId: 'acct',
          kind: ProtectedKind.communityPrepare,
          dbUuid: 'dbA',
          body: () async => ++ran,
        );
        expect(res.status, 'Denied');
        expect(res.detail, 'AlreadyEntered');
        expect(ran, 0);
        expect(closeCalls, 0, reason: '관찰을 미사용 증거로 승격하지 않는다');
      },
    );
  });
}

void r3ContractTests(
  CH Function() hh,
  FakeNative Function() nn,
  m2.Harness Function() mm,
) {
  group('native 계약 r3', () {
    test('reserveUnit parentHandle은 필수: null/빈 값은 Invalid, 참가자 생성 0', () async {
      final c = CampaignControlClient(nn().invoke, newRequestId: hh().req);
      await c.status();
      for (final parent in <String?>[null, '']) {
        await expectLater(
          c.reserveUnit(
            requestId: hh().req(),
            unit: 'U-M2',
            dbUuid: 'dbA',
            parentHandle: parent,
          ),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Invalid')),
        );
      }
      // native를 직접 불러도 같은 거절(참가자 0)
      await expectLater(
        nn().invoke('reserveUnit', {
          'protocol': 1,
          'requestId': hh().req(),
          'dbUuid': 'dbA',
          'unit': 'U-M2',
          'ledgerEpoch': (await c.status()).data['ledgerEpoch'],
          'processEpoch': (await c.status()).data['processEpoch'],
        }),
        throwsA(
          isA<PlatformException>().having((e) => e.code, 'code', 'Invalid'),
        ),
      );
      expect(await hh().count('participant'), 0);
    });

    test('공통 bootstrap: 실제 확인 뒤 Ready, grant 없는 관찰은 업무 DB open0', () async {
      final h2 = await CH.createUnbound();
      final n2 = FakeNative(h2);
      CampaignSliceWiring.invoker = n2.invoke;
      var opens = 0;
      Future<CommunityStore?> open() async {
        opens++;
        return mm().store;
      }

      await mm().store.db.rawDelete(
        "DELETE FROM meta WHERE key='db_incarnation'",
      );
      final b = OwnershipBroker.engine;
      final firstSession = b.bindWorkerSession(WorkerMode.bootstrap)!;
      AuthControlBootstrap bootstrap() => AuthControlBootstrap(
        client: CampaignControlClient(n2.invoke, newRequestId: h2.req),
        bootstrapDb: () async =>
            AuthControlWiring.ensureDbIncarnation((await open())!),
        newId: h2.req,
      );
      final first = await bootstrap().run(session: firstSession);
      expect(first.status, ControlBootstrapStatus.ran);
      expect(b.consumeFinish(firstSession, first.completion!), isTrue);
      expect(opens, 1);
      final secondSession = b.bindWorkerSession(WorkerMode.bootstrap)!;
      final second = await bootstrap().run(session: secondSession);
      expect(second.status, ControlBootstrapStatus.waiting);
      expect(second.reason, 'bootstrap_no_grant');
      expect(opens, 1);
      await h2.dispose();
    });
  });
}

void r6Tests(CH Function() hh, FakeNative Function() nn) {
  group('R6-P2-A 다른 실행의 Running/Fenced driver를 End하지 않는다', () {
    // 첫 runSlice가 claimed handle로 입장해 DB 접근(localDbUuid)에서 멈춘 상태를 만든다.
    Future<
      ({
        CampaignControlClient c,
        String handle,
        Completer<String?> gate,
        Future<SliceResult> first,
        void Function(bool) failEnter,
      })
    >
    startFirst() async {
      var failEnterOnce = false;
      final c = CampaignControlClient((String m, Map<String, Object?> a) async {
        if (m == 'enterUnit' && failEnterOnce) {
          failEnterOnce = false;
          throw PlatformException(code: 'Unavailable', message: 'injected');
        }
        return nn().invoke(m, a);
      }, newRequestId: hh().req);
      await c.status();
      final handle =
          (await c.enterOrCoalesceDriver('dbA')).data['handle'] as String;
      final gate = Completer<String?>();
      CampaignSliceRunner runner() => nativeControlRunner(
        client: c,
        units: const [],
        dbUuid: () async => 'dbA',
        localDbUuid: () => gate.future,
        wallMs: () => hh().wall,
        newId: hh().req,
      );
      final first = runner().runSlice('wake', claimedHandle: handle);
      for (var i = 0; i < 200 && await hh().pstate(handle) != 'running'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(await hh().pstate(handle), 'running');
      return (
        c: c,
        handle: handle,
        gate: gate,
        first: first,
        failEnter: (v) => failEnterOnce = v,
      );
    }

    CampaignSliceRunner second(
      CampaignControlClient c,
      Completer<String?> gate,
    ) => nativeControlRunner(
      client: c,
      units: const [],
      dbUuid: () async => 'dbA',
      localDbUuid: () async => throw StateError('second must not touch the DB'),
      wallMs: () => hh().wall,
      newId: hh().req,
    );

    test(
      'stop으로 Fenced된 원 driver: 두 번째 입장이 Stopped여도 End·Drained 만들기 없음',
      () async {
        final f = await startFirst();
        final stop = await f.c.acquireStop(ownerId: 'acct', ttlMs: 5000);
        expect(stop.code, 'Held');
        final r = await second(
          f.c,
          f.gate,
        ).runSlice('wake', claimedHandle: f.handle);
        expect(r.status, SliceStatus.waiting);
        expect(r.trace, contains('observation_only:${f.handle}'));
        // 원 Future(DB 조회)는 아직 끝나지 않았다.
        expect(f.gate.isCompleted, isFalse);
        expect(await hh().pstate(f.handle), isNot('ended'));
        final d = await f.c.drain(
          barrierId: stop.data['barrierId'] as String,
          ownerId: 'acct',
          generation: stop.data['generation'] as int,
        );
        expect(
          d.code,
          isNot('Drained'),
          reason: '원 실행이 살아 있는데 quiescence를 관찰하면 안 된다',
        );
        f.gate.complete('dbA');
        await f.first;
        expect(await hh().pstate(f.handle), 'ended');
      },
    );

    test('두 번째 enterUnit 호출의 일회성 채널 예외: 원 Running driver를 End하지 않는다', () async {
      final f = await startFirst();
      f.failEnter(true);
      final r = await second(
        f.c,
        f.gate,
      ).runSlice('wake', claimedHandle: f.handle);
      expect(
        r.status,
        SliceStatus.waiting,
        reason: '같은 requestId 재시도 결과(AlreadyEntered)는 관찰',
      );
      expect(f.gate.isCompleted, isFalse);
      expect(await hh().pstate(f.handle), 'running');
      final stop = await f.c.acquireStop(ownerId: 'acct', ttlMs: 5000);
      final d = await f.c.drain(
        barrierId: stop.data['barrierId'] as String,
        ownerId: 'acct',
        generation: stop.data['generation'] as int,
      );
      expect(d.code, isNot('Drained'));
      f.gate.complete('dbA');
      await f.first;
    });

    test(
      '입장 응답 유실(첫 시도는 native에서 처리됨): 같은 requestId 재생이 소유를 입증해 End',
      () async {
        // enterUnit을 native에서 처리한 뒤 응답을 잃는 호출을 한 번 흉내 낸다.
        var lose = true;
        final c = CampaignControlClient((
          String m,
          Map<String, Object?> a,
        ) async {
          final r = await nn().invoke(m, a);
          if (m == 'enterUnit' && lose) {
            lose = false;
            throw PlatformException(code: 'Unavailable', message: 'reply lost');
          }
          return r;
        }, newRequestId: hh().req);
        await c.status();
        final ex = ControlExecutor(control: c, newRequestId: hh().req);
        final handle =
            (await c.enterOrCoalesceDriver('dbA')).data['handle'] as String;
        var ran = 0;
        final out = await ex.withReservedUnit<int>(
          handle: handle,
          dbUuid: 'dbA',
          scope: null,
          isDriver: true,
          body: (f, ch) async => ++ran,
        );
        expect(ran, 0, reason: '우리 body는 시작되지 않았다');
        expect(out.grant, 'EnterLost');
        expect(await hh().pstate(handle), 'ended');
      },
    );
  });
}

void boundCacheTest() {
  test(
    'beginWrite는 캐시가 아니라 native 현재 bound dbUuid를 보낸다 (DB reset 뒤 같은 client)',
    () async {
      var bound = 'dbA';
      final sent = <String?>[];
      final c = CampaignControlClient((String m, Map<String, Object?> a) async {
        switch (m) {
          case 'status':
            return {
              'protocol': 1,
              'code': 'Ready',
              'grant': false,
              'ledgerEpoch': 'l1',
              'processEpoch': 'p1',
              'boundDbUuid': bound,
            };
          case 'beginWrite':
            sent.add(a['dbUuid'] as String?);
            return {
              'protocol': 1,
              'code': 'Granted',
              'grant': false,
              'permitId': 'pm-${sent.length}',
            };
        }
        return {'protocol': 1, 'code': 'Ready', 'grant': false};
      }, newRequestId: () => 'r-${DateTime.now().microsecondsSinceEpoch}');
      await c.status();
      await c.beginWrite('h1', 'q1');
      bound = 'dbB'; // dbResetComplete 뒤 native가 새 UUID로 bound
      await c.beginWrite('h2', 'q2');
      expect(sent, ['dbA', 'dbB']);
    },
  );
}

class _HookedM2 extends M2Unit {
  _HookedM2(
    this.before, {
    required super.engine,
    required super.protocol,
    required super.directive,
    required super.verify,
  });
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
