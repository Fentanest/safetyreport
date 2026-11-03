// M2 호출처 교체: dispatch 라우팅 (기본 v2=동결된 기존 run, v3=campaign branch만).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/consent_catchup.dart';

import 'catchup_harness.dart';

void main() {
  late Harness h;
  setUp(() async {
    h = await Harness.create();
    await h.installStandaloneAuth();
  });
  tearDown(() async {
    ConsentCatchup.protocolResolver = null;
    ConsentCatchup.directiveProvider = null;
    ConsentCatchup.authFenceFactory = null;
    ConsentCatchup.authSessionReader = null;
    await h.dispose();
  });

  Future<List<String>> call(ConsentCatchup c) async {
    final calls = <String>[];
    await c.dispatch(
      verify: () async {
        calls.add('verify');
        return true;
      },
      manifest: () async {
        calls.add('manifest');
        return true;
      },
      collectAll: () async {
        calls.add('collectAll');
        return true;
      },
    );
    return calls;
  }

  test('기본(주입 없음)은 v2: 기존 run 이 verify→manifest→collectAll 을 그대로 호출', () async {
    await h.schedule();
    final calls = await call(ConsentCatchup(h.store));
    expect(calls, ['verify', 'manifest', 'collectAll']);
    expect(await h.passOf(), isNull, reason: 'v2 에서는 v3 상태를 만들지 않는다');
  });

  test('protocol v3: v2 클로저·rawV2Ready·outbox 호출 0, Pass 생성', () async {
    await h.schedule();
    await h.journal('r-1', 1, grant: 'g0');
    ConsentCatchup.protocolResolver = (_) async => CatchupProtocol.v3;
    ConsentCatchup.directiveProvider = (_) async => directive();
    ConsentCatchup.authFenceFactory = (_, _) => h.fence;
    ConsentCatchup.authSessionReader = h.reader;
    final calls = await call(ConsentCatchup(h.store));
    expect(calls, ['verify'], reason: 'collectAll·manifest 호출 0');
    expect(await h.count('outbox'), 0);
    expect((await h.passOf())!['phase'], 'handed');
    expect(await h.store.meta('raw_backfill'), isNull);
  });

  test(
    'protocol v3 + directive 없음: collectAll·reshare 0, wait(campaign)',
    () async {
      await h.schedule();
      ConsentCatchup.protocolResolver = (_) async => CatchupProtocol.v3;
      ConsentCatchup.authFenceFactory = (_, _) => h.fence;
      ConsentCatchup.authSessionReader = h.reader;
      final calls = await call(ConsentCatchup(h.store));
      expect(calls, ['verify']);
      expect(await h.passOf(), isNull);
    },
  );

  test('protocol undetermined: 어떤 호출도 없다 (K10)', () async {
    await h.schedule();
    ConsentCatchup.protocolResolver = (_) async => CatchupProtocol.undetermined;
    expect(await call(ConsentCatchup(h.store)), isEmpty);
  });
}
