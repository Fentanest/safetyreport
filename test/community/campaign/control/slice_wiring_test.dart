import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';

import '../../catchup/catchup_harness.dart' as m2;
import 'package:safetyreport/services/background_login_check.dart'
    show dispatchCampaignWake;
import 'package:safetyreport/community/community_store.dart';
import 'control_harness.dart';
import 'fake_native.dart';

void main() {
  setUp(OwnershipBroker.resetEngineForTest);
  tearDown(() {
    CampaignSliceWiring.enabled = false;
    CampaignSliceWiring.units.clear();
    CampaignSliceWiring.invoker = null;
    ConsentCatchup.authFenceFactory = null;
    ConsentCatchup.authSessionReader = null;
  });

  test('기본 비활성: 호출해도 아무 일도 하지 않는다 (기존 동작 불변)', () async {
    final h = await m2.Harness.create();
    expect(await CampaignSliceWiring.runSliceFromTrigger(h.store, 'foreground'), isNull);
    await h.dispose();
  });

  test('db_incarnation은 한 번 만들고 이후 그대로 읽는다', () async {
    final h = await m2.Harness.create();
    final a = await CampaignSliceWiring.ensureDbIncarnation(h.store);
    final b = await CampaignSliceWiring.ensureDbIncarnation(h.store);
    expect(a, b);
    expect(a, isNotEmpty);
    await h.dispose();
  });

  test('활성화 + 가짜 native: 등록된 유닛이 실제 slice로 실행된다, 인증 서비스가 없으면 대기', () async {
    final h = await CH.create(); // 가짜 native의 바운드 DB = 'dbA'
    final native = FakeNative(h);
    final store = await m2.Harness.create();
    CampaignSliceWiring.enabled = true;
    CampaignSliceWiring.invoker = native.invoke;
    var ran = 0;
    CampaignSliceWiring.units.add(ClosureUnit(
      name: 'U-M2',
      runFn: (c, f, ch) async {
        ran++;
        return const UnitRunResult(UnitResultKind.progress);
      },
      dueFn: (_) async => const OwnerDue.noWake(),
    ));
    await store.bindDbUuid('dbA');
    // 같은 incarnation이어도 공통 인증 세대 서비스가 없으면 쓰기 전에 대기한다
    var r = await CampaignSliceWiring.runSliceFromTrigger(store.store, 'foreground');
    expect(r!.reason, 'auth_fence_unavailable');
    expect(ran, 0);
    expect(await h.count('participant', where: "state!='ended'"), 0,
        reason: '입장했던 driver도 대기 뒤 종료된다');
    // 서비스가 공급되면 실행
    ConsentCatchup.authFenceFactory = (_, _) => store.fence;
    ConsentCatchup.authSessionReader = store.reader;
    r = await CampaignSliceWiring.runSliceFromTrigger(store.store, 'foreground');
    expect(r!.status, SliceStatus.ran);
    expect(ran, 1);
    await store.dispose();
    await h.dispose();
  });

  test('M2Unit: 게이트(protocol), 결과 매핑, due(rate 대기 시각)', () async {
    final h = await m2.Harness.create();
    await h.bindDbUuid('x');
    await h.schedule();
    var proto = CatchupProtocol.v2;
    final unit = M2Unit(
      engine: h.engine(),
      protocol: () async => proto,
      directive: () async => m2.directive(),
      verify: () async => true,
    );
    final ctx = SliceContext(dbUuid: 'x', sampleNowMs: h.now.millisecondsSinceEpoch, scope: null);
    expect(await unit.gateAllows(ctx), isFalse);
    proto = CatchupProtocol.v3;
    expect(await unit.gateAllows(ctx), isTrue);
    expect((await unit.due(ctx)).kind, 'runnable', reason: '영속 상태: Pass를 만들 일이 남음');
    final r = await h.runUnit(unit, ctx);
    expect(r.kind, UnitResultKind.progress, reason: 'X1~X3로 실제 일을 했다');
    final again = await h.runUnit(unit, ctx);
    expect(again.kind, UnitResultKind.waitExternal, reason: '할 일 없는 handed');
    expect((await unit.due(ctx)).kind, 'none', reason: 'handed·남은 일 없음');
    await h.dispose();
  });

  test('P2-D 새 어댑터도 영속 상태로 due를 재발견한다 (budget yield 뒤 resume, last=null)', () async {
    final h = await m2.Harness.create();
    await h.bindDbUuid('x');
    await h.schedule();
    for (var i = 0; i < 4; i++) {
      await h.journal('r-$i', i + 1, grant: 'g0');
    }
    M2Unit make() => M2Unit(
      engine: h.engine(tuning: const CatchupTuning(batchSize: 1, maxBatches: 1)),
      protocol: () async => CatchupProtocol.v3,
      directive: () async => m2.directive(),
      verify: () async => true,
    );
    final ctx = SliceContext(dbUuid: 'x', sampleNowMs: h.now.millisecondsSinceEpoch, scope: null);
    final first = make();
    final r = await h.runUnit(first, ctx);
    expect(r.kind, UnitResultKind.yieldProgress);
    final fresh = make(); // 어댑터 재생성: last == null
    expect(fresh.last, isNull);
    final due = await fresh.due(ctx);
    expect(due.kind, 'runnable', reason: '남은 rebind를 영속 상태에서 재발견');
    await h.dispose();
  });

  group('P2-B bootstrap·wake 제품 진입', () {
    Future<void> noIncarnation(m2.Harness st) =>
        st.store.db.rawDelete("DELETE FROM meta WHERE key='db_incarnation'");

    Future<(CH, FakeNative, m2.Harness)> unbound() async {
      final h = await CH.createUnbound();
      final native = FakeNative(h);
      final store = await m2.Harness.create();
      await noIncarnation(store);
      CampaignSliceWiring.enabled = true;
      CampaignSliceWiring.invoker = native.invoke;
      return (h, native, store);
    }

    test('Recovering이면 bootstrap 흐름이 DB UUID를 만들고 BootstrapDbVerified, 업무 유닛은 이번엔 안 돈다', () async {
      final (h, _, store) = await unbound();
      var ran = 0;
      CampaignSliceWiring.units.add(ClosureUnit(
        name: 'U-M2',
        runFn: (c, f, ch) async {
          ran++;
          return const UnitRunResult(UnitResultKind.progress);
        },
        dueFn: (_) async => const OwnerDue.noWake(),
      ));
      expect(await CampaignSliceWiring.readDbIncarnation(store.store), isNull);
      final r = await CampaignSliceWiring.runBootstrapOnly(() async => store.store);
      final inc = await CampaignSliceWiring.readDbIncarnation(store.store);
      expect(inc, isNotNull, reason: 'bootstrap 안에서만 생성');
      expect((await h.l.snapshotControl())['bound_db_uuid'], inc);
      expect(r!.trace, contains('bootstrap:ready'));
      expect(await h.count('participant'), 0, reason: 'bootstrap은 driver를 입장시키지 않는다');
      expect(ran, 0, reason: 'bootstrap 자체는 업무 body를 열지 않는다');
      await store.dispose();
      await h.dispose();
    });

    test('정상 경로는 db_incarnation을 만들지 않는다 (없으면 대기)', () async {
      final h = await CH.create();
      final native = FakeNative(h);
      final store = await m2.Harness.create();
      await noIncarnation(store);
      CampaignSliceWiring.enabled = true;
      CampaignSliceWiring.invoker = native.invoke;
      final r = await CampaignSliceWiring.runSliceFromTrigger(store.store, 'foreground');
      expect(r!.reason, 'db_unidentified');
      expect(await CampaignSliceWiring.readDbIncarnation(store.store), isNull);
      await store.dispose();
      await h.dispose();
    });

    test('로컬 UUID가 바인딩과 다르면 업무 body 0, 입장한 driver로 DbResetObserved 통지 (DbMismatch)', () async {
      final h = await CH.create();
      final native = FakeNative(h);
      final store = await m2.Harness.create();
      await store.store.setMeta('db_incarnation', 'other');
      CampaignSliceWiring.enabled = true;
      CampaignSliceWiring.invoker = native.invoke;
      var ranUnits = 0;
      CampaignSliceWiring.units.add(ClosureUnit(
        name: 'U-M2',
        runFn: (c, f, ch) async {
          ranUnits++;
          return const UnitRunResult(UnitResultKind.progress);
        },
        dueFn: (_) async => const OwnerDue.noWake(),
      ));
      final r = await CampaignSliceWiring.runSliceFromTrigger(store.store, 'foreground');
      expect(r!.reason, 'DbMismatch');
      expect(await h.count('participant', where: "state='running'"), 0,
          reason: '입장했더라도 업무 body는 0이고 DbResetObserved로 멈춘다');
      expect(ranUnits, 0);
      await store.dispose();
      await h.dispose();
    });

    test('wake 입력: campaignBootstrap은 bootstrap, campaignControl.handle은 claim된 driver로 실행', () async {
      final (h, _, store) = await unbound();
      Future<CommunityStore?> open() async => store.store;
      Future<DispatchResult> dispatch(Map<String, dynamic> input) async {
        final b = OwnershipBroker.engine;
        final ctrl = input['campaignControl'];
        final s = b.bindWorkerSession(input['campaignBootstrap'] == true
            ? WorkerMode.bootstrap : (ctrl == null ? WorkerMode.legacy : WorkerMode.claimed),
            claimedHandle: ctrl == null ? null : (ctrl as Map)['handle'] as String?)!;
        final result = await dispatchCampaignWake(input, openStore: open, session: s);
        expect(result, isA<OwnedTerminal>());
        expect(b.consumeFinish(s, (result as OwnedTerminal).proof), isTrue);
        return result;
      }
      String outcomeOf(DispatchResult r) => (r as OwnedTerminal).outcome;
      expect(outcomeOf(await dispatch({'campaignBootstrap': true})),
          'executed');
      final inc = await CampaignSliceWiring.readDbIncarnation(store.store);
      expect(inc, isNotNull);
      // Explicit fresh fixture authority provisioning after bootstrap; no old
      // ticket was issued and product code never ports authority across UUIDs.
      await store.bindDbUuid(inc!);
      // 이제 Ready: claim된 Reserved driver handle로 wake
      var ran = 0;
      CampaignSliceWiring.units.add(ClosureUnit(
        name: 'U-M2',
        runFn: (c, f, ch) async {
          ran++;
          return const UnitRunResult(UnitResultKind.progress);
        },
        dueFn: (_) async => const OwnerDue.noWake(),
      ));
      ConsentCatchup.authFenceFactory = (_, _) => store.fence;
      ConsentCatchup.authSessionReader = store.reader;
      final entry = await h.l.enterOrCoalesceDriver(h.req(), inc);
      final handle = entry.data['handle'] as String;
      expect(
          outcomeOf(await dispatch({
            'task': 'community-campaign-wake',
            'campaignControl': {'handle': handle}
          })),
          'executed');
      expect(ran, 1);
      // 옛 token(handle 없음): 업무 유닛 0, 재평가만
      expect(outcomeOf(await dispatch({'task': 'community-campaign-wake'})),
          'deferred');
      expect(ran, 1);
      await store.dispose();
      await h.dispose();
    });
  });
}

class UnitFenceFake {
  static final f = UnitFence(handle: 'h', dbUuid: 'x', scope: null);
}
