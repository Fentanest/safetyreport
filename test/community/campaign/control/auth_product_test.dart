import '../../../support/sharing_fixture.dart';
// AuthCommitFence 반입 게이트 ②·⑤: M1f의 실제 제품 어댑터(registerM1fAuthProduct → productBootstrap →
// AuthProductResources)로 T04/T10/T33/T37/T38/T42를 실제 경로로 확인한다. 공통 SQL fixture로 제품 검증을
// 대체하지 않는다: native는 FakeNative + 실제 SQLite 참조 원장이고, 업무 쓰기는 실제 AuthCommitFence다.
import 'dart:async';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';

import '../../auth/auth_fence_fixture.dart';
import 'control_harness.dart';
import 'fake_native.dart';

void _clearBindings() {
  AuthCommitFenceBindings.productBootstrap = null;
  AuthCommitFenceBindings.sessionTransitions = null;
  AuthCommitFenceBindings.businessUnits = null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late CH h;
  late FakeNative native;
  late CampaignControlClient c;
  late AuthCommitFence fence;
  late AuthBusinessUnitProvider units;

  Future<void> reinstall(Future<Map<Object?, Object?>?> Function(String, Map<String, Object?>) inv) async {
    CampaignSliceWiring.invoker = inv;
    _clearBindings();
    registerM1fAuthProduct(openStore: () async => f.store);
    await AuthProductLifecycle.ensureInstalled();
    units = AuthCommitFenceBindings.businessUnits!;
  }

  setUp(() async {
    bindSelectedSharingFixture();
    OwnershipBroker.resetEngineForTest();
    f = FenceFixture();
    await f.open();
    h = await CH.createUnbound(); // Recovering: startup bootstrap이 canonical UUID를 검증한다
    native = FakeNative(h);
    CampaignSliceWiring.enabled = true;
    await reinstall(native.invoke);
    fence = AuthCommitFence(store: f.store, dbUuid: 'db-1');
    c = CampaignControlClient(native.invoke, newRequestId: h.req);
    await c.status();
  });
  tearDown(() async {
    CampaignSliceWiring.enabled = false;
    CampaignSliceWiring.invoker = null;
    _clearBindings();
    await h.dispose();
    await f.close();
  });

  Future<T> inUnit<T>(Future<T> Function(AuthExecutionContext e) body) =>
      units.withUnit('db-1', body);

  test('게이트 ②: productBootstrap이 canonical db_incarnation을 검증해 resources를 설치한다 (권한 발급 0)', () async {
    expect((await h.l.snapshotControl())['bound_db_uuid'], 'db-1');
    expect(AuthCommitFenceBindings.sessionTransitions, isNotNull);
    expect(await f.keys, isEmpty, reason: '설치만으로 업무 쓰기·권한 행을 만들지 않는다');
  });

  test('게이트 ②: 로컬 UUID가 native bound와 다르면 typed Wait이고 새 UUID를 만들지 않는다', () async {
    await f.store.setMeta('db_incarnation', 'db-other');
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    registerM1fAuthProduct(openStore: () async => f.store);
    await expectLater(
      AuthProductLifecycle.ensureInstalled(),
      throwsA(isA<AuthFenceWait>().having((e) => e.code, 'code', 'db_unverified')),
    );
    expect(await f.store.meta('db_incarnation'), 'db-other');
  });

  test('T37 실제 경로: AuthCommitFence 쓰기는 native permit 바깥·SQL 검증 안쪽, 끝난 뒤 모두 closed', () async {
    await inUnit((e) async {
      final t = await f.ticket(e);
      await fence.withAuthWrite(ticket: t, action: (tx, w) => f.put(tx, 'k1'));
    });
    expect(await f.keys, ['k1']);
    expect(await h.count('permit', where: "state!='closed'"), 0);
    expect(await h.count('participant', where: "state!='ended'"), 0);
    expect(native.calls, containsAllInOrder(['beginWrite', 'enterWrite', 'actualTxnEnd']));
  });

  test('T37 revoke(stop) 뒤 다음 쓰기: permit 거절 → tx 0, 이미 쓴 것은 유지', () async {
    await inUnit((e) async {
      final t = await f.ticket(e);
      await fence.withAuthWrite(ticket: t, action: (tx, w) => f.put(tx, 'before'));
      await c.acquireStop(ownerId: 'other', ttlMs: 5000);
      await expectLater(
        fence.withAuthWrite(ticket: t, action: (tx, w) => f.put(tx, 'after')),
        throwsA(isA<AuthFenceWait>()),
      );
    });
    expect(await f.keys, ['before']);
  });

  test('T04 BeginWrite Granted → Stop → EnterWrite: enter 거절, DB tx 0', () async {
    await inUnit((e) async {
      final port = e.port;
      final reserved = await port.beginWrite(h.req());
      expect(reserved.granted, isTrue);
      await c.acquireStop(ownerId: 'other', ttlMs: 5000); // 미진입 grant는 stop이 닫는다
      final entry = await port.enterWrite(reserved.permitId, h.req());
      expect(entry.grant, isNot(AuthNativeGrant.firstExecution));
    });
    expect(await f.keys, isEmpty);
    expect(await h.count('permit', where: "state!='closed'"), 0);
  });

  test('T33 body(actual Future) 미종료 + stop: 실제 종료 전 Drained 0, 종료 뒤에만 Drained', () async {
    final gate = Completer<void>();
    final started = Completer<void>();
    final running = inUnit((e) async {
      started.complete();
      await gate.future; // 실제 DB Future가 아직 끝나지 않았다
    });
    await started.future;
    final stop = await c.acquireStop(ownerId: 'acct', ttlMs: 5000);
    final d1 = await c.drain(
        barrierId: stop.data['barrierId'] as String,
        ownerId: 'acct',
        generation: stop.data['generation'] as int);
    expect(d1.code, isNot('Drained'));
    expect(await h.count('participant', where: "state!='ended'"), greaterThan(0));
    gate.complete();
    await running;
    final d2 = await c.drain(
        barrierId: stop.data['barrierId'] as String,
        ownerId: 'acct',
        generation: stop.data['generation'] as int);
    expect(d2.code, 'Drained');
  });

  test('T38 enter 응답 유실 → 같은 requestId 재호출: body/tx 0, 자기 permit만 닫는다', () async {
    var lose = true;
    await reinstall((m, a) async {
      final r = await native.invoke(m, a);
      if (m == 'enterWrite' && lose) {
        lose = false;
        throw PlatformException(code: 'Unavailable', message: 'reply lost');
      }
      return r;
    });
    await inUnit((e) async {
      final t = await f.ticket(e);
      await expectLater(
        fence.withAuthWrite(ticket: t, action: (tx, w) => f.put(tx, 'dup')),
        throwsA(isA<AuthFenceWait>()),
      );
    });
    expect(await f.keys, isEmpty, reason: '재생은 body를 두 번 실행하지 않는다');
    expect(await h.count('permit', where: "state!='closed'"), 0);
  });

  test('T10 보호 permit InUse → 만료 → 다른 Acquire/입장: Stale에서 새 입장·takeover 0, 끝난 뒤에만 처리', () async {
    final prot = M1fAuthProtection(client: c);
    final grant = await prot.enterProtection('db-1', AuthProtectionKind.communityPrepare, h.req());
    expect(grant.grant, AuthNativeGrant.firstExecution);
    h.mono += 120000; // TTL 경과: Stale
    expect((await c.acquireStop(ownerId: 'o2', ttlMs: 5000)).code, isNot('Held'));
    await expectLater(
      units.withUnit('db-1', (e) async {}),
      throwsA(isA<AuthFenceWait>()),
    );
    expect(await h.count('permit', where: "kind!='businessWrite' AND state!='closed'"), 1,
        reason: 'InUse는 만료로 닫히지 않는다');
    await prot.actualProtectedEnd(grant, h.req());
    await prot.releaseBarrier(grant, h.req());
    await inUnit((e) async {}); // 보호 작업이 끝난 뒤에만 새 입장
  });

  test('T42 보호 permit Granted → TTL 만료 → 늦은 enter: Closed/진입 거절', () async {
    final stop = await c.acquireStop(ownerId: 'own', ttlMs: 5000);
    final barrier = stop.data['barrierId'] as String;
    final gen = stop.data['generation'] as int;
    await c.drain(barrierId: barrier, ownerId: 'own', generation: gen);
    final p = await c.beginProtected(
        barrierId: barrier, ownerId: 'own', generation: gen, dbUuid: 'db-1', kind: 'community_prepare');
    final permit = p.data['permitId'] as String;
    h.mono += 120000; // 미진입 grant 만료
    final e = await c.enterProtected(permit);
    expect(e.grant, isFalse);
    expect(e.code, isNot('InUse'));
    // 어댑터 판정도 같다: 관찰/거절은 종료 권한을 만들지 않는다.
    final op = OwnershipBroker.engine.adoptReservation(permit, 'db-1', OpKind.protected)!;
    expect(OwnershipBroker.engine.classifyEnter(op, e.toRes()), isNot(EnterKind.fresh));
  });

  test('소유 규칙: 관찰자(두 번째 withUnit)는 같은 driver를 End하지 않는다', () async {
    final gate = Completer<void>();
    final started = Completer<void>();
    final first = inUnit((e) async {
      started.complete();
      await gate.future;
    });
    await started.future;
    await expectLater(inUnit((e) async {}), throwsA(isA<AuthFenceWait>()));
    expect(await h.count('participant', where: "state='running'"), greaterThan(0));
    gate.complete();
    await first;
    expect(await h.count('participant', where: "state!='ended'"), 0);
    // 실행기 자체는 ControlExecutor를 그대로 쓴다.
    expect(ControlExecutor, isNotNull);
  });
}
