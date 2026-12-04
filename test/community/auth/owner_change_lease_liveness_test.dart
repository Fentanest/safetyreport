// 이슈 137: 강제 종료한 프로세스가 남긴 임대가, 같은 기기의 새 프로세스가
// 자료 주인을 바꾸는 것을 만료(5분)까지 막지 않아야 한다. 살아 있는 소유자와
// 판정할 수 없는(unknown) 소유자의 임대는 지금처럼 막는다.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/lease_liveness.dart';

import '../status_lease_dead_owner_test.dart' show statLine;
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const dead = 'p1:999999:12345:11111111-1111-4111-8111-111111111111';
  const reusedPid = 'p1:200:12344:11111111-1111-4111-8111-111111111111';
  const liveOther = 'p1:200:12345:11111111-1111-4111-8111-111111111111';
  const unknown = 'p1:999998:12345:11111111-1111-4111-8111-111111111111';
  const legacy = 'run:11111111-1111-4111-8111-111111111111:manual';
  const duration = Duration(minutes: 5);
  final liveness = LeaseLiveness(
    ownPid: 100,
    ownStart: '45678',
    platform: LeasePlatform.proc,
    readProcStat: (pid) => pid == 200 ? statLine(200, '12345') : null,
    procDirExists: (pid) => pid == 200 || pid == 999998,
  );
  late FenceFixture fixture;
  late CommunityStore store;

  setUp(() async {
    fixture = FenceFixture();
    await fixture.open(seed: false);
    store = CommunityStore.attached(fixture.store.db, liveness: liveness);
  });
  tearDown(() => fixture.close());

  Future<void> requireScope({String? ownLease}) => store.transaction(
    (tx) => requirePrivateOwnerChangeScope(store, tx, ownLease: ownLease),
  );

  test('임대 판정 기준을 먼저 확인한다', () {
    expect(liveness.judge(dead), LeaseOwnerLiveness.dead);
    expect(liveness.judge(reusedPid), LeaseOwnerLiveness.dead);
    expect(liveness.judge(liveOther), LeaseOwnerLiveness.alive);
    expect(liveness.judge(unknown), LeaseOwnerLiveness.unknown);
    expect(liveness.judge(legacy), LeaseOwnerLiveness.unknown);
  });

  for (final name in ['personal_sync', 'upload', 'rebuild', 'v3-attestation']) {
    test('죽은 소유자가 남긴 $name 임대는 주인 변경을 막지 않는다', () async {
      await store.acquireLease(name, dead, duration);
      await requireScope();
      // 판정만으로 빼고, 다른 곳에서 쓰는 정리 규칙 없이 추정 삭제하지 않는다.
      expect((await store.leaseRow(name))?['owner'], dead);
    });
  }

  test('pid가 재사용된(표식이 다른) 죽은 소유자의 임대도 막지 않는다', () async {
    await store.acquireLease('personal_sync', reusedPid, duration);
    await requireScope();
  });

  test('살아 있는 소유자의 임대는 지금처럼 막는다', () async {
    await store.acquireLease('personal_sync', liveOther, duration);
    await expectLater(requireScope(), throwsA(waitCode('owner_change_busy')));
  });

  test('unknown 소유자의 임대는 지금처럼 막는다', () async {
    await store.acquireLease('personal_sync', unknown, duration);
    await expectLater(requireScope(), throwsA(waitCode('owner_change_busy')));
  });

  test('옛 형식(uuid만) 소유자의 임대는 unknown이므로 막는다', () async {
    await store.acquireLease('personal_sync', legacy, duration);
    await expectLater(requireScope(), throwsA(waitCode('owner_change_busy')));
  });

  test('자기 personal_sync 임대는 막지 않는다', () async {
    final own = liveness.mint();
    await store.acquireLease('personal_sync', own, duration);
    await requireScope(ownLease: own);
  });

  test('죽은 임대가 있어도 살아 있는 다른 임대는 막는다', () async {
    await store.acquireLease('personal_sync', dead, duration);
    await store.acquireLease('upload', liveOther, duration);
    await expectLater(requireScope(), throwsA(waitCode('owner_change_busy')));
  });
}
