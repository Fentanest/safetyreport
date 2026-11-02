import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';

import '../../catchup/catchup_harness.dart' as m2;
import 'control_harness.dart';
import 'fake_native.dart';

void main() {
  tearDown(() {
    CampaignSliceWiring.enabled = false;
    CampaignSliceWiring.units.clear();
    CampaignSliceWiring.invoker = null;
    ConsentCatchup.authFence = null;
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

  test('활성화 + 가짜 native: 등록된 유닛이 실제 slice로 실행된다, bound UUID 불일치면 입장 0', () async {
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
    // incarnation이 native 바운드 값과 다르면 입장하지 않는다 (참가자는 새 DB를 따라 바꾸지 않는다)
    var r = await CampaignSliceWiring.runSliceFromTrigger(store.store, 'foreground');
    expect(r, isNotNull);
    expect(ran, 0);
    // 같은 incarnation이어도 공통 인증 세대 서비스가 없으면 쓰기 전에 대기한다
    await store.store.setMeta('db_incarnation', 'dbA');
    r = await CampaignSliceWiring.runSliceFromTrigger(store.store, 'foreground');
    expect(r!.reason, 'auth_fence_unavailable');
    expect(ran, 0);
    // 서비스가 공급되면 실행
    ConsentCatchup.authFence = store.fence;
    ConsentCatchup.authSessionReader = store.reader;
    r = await CampaignSliceWiring.runSliceFromTrigger(store.store, 'foreground');
    expect(r!.status, SliceStatus.ran);
    expect(ran, 1);
    await store.dispose();
    await h.dispose();
  });

  test('M2Unit: 게이트(protocol), 결과 매핑, due(rate 대기 시각)', () async {
    final h = await m2.Harness.create();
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
    expect((await unit.due(ctx)).kind, 'none');
    final r = await unit.run(ctx, UnitFenceFake.f, []);
    expect(r.kind, UnitResultKind.progress, reason: 'X1~X3로 실제 일을 했다');
    final again = await unit.run(ctx, UnitFenceFake.f, []);
    expect(again.kind, UnitResultKind.waitExternal, reason: '할 일 없는 handed');
    await h.dispose();
  });
}

class UnitFenceFake {
  static final f = UnitFence(handle: 'h', dbUuid: 'x', scope: null);
}
