// FIX-CONSENT-CONFIRM B: 앱 업데이트·강제 종료로 죽은 프로세스가 status 요청 중에 잡은 45초 확인 잠금이 남아 있어도,
// 소유자가 **확실히 죽었으면** 새 프로세스의 첫 status가 기다리지 않고 서버로 간다. 살아 있거나 판정 못 하면 지금처럼 막는다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:http/http.dart' as http;

import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/lease_liveness.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import 'fake_account.dart';

String statLine(int pid, String start, {String comm = 'app'}) =>
    '$pid ($comm) S 1 1 1 0 -1 4194560 100 0 0 0 1 1 0 0 20 0 10 0 $start 100000 100 18446744073709551615 0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('LeaseLiveness.judge 판정표', () {
    LeaseLiveness me({Map<int, String?> procs = const {}, Set<int> dirs = const {}, LeasePlatform p = LeasePlatform.proc, String? start}) =>
        LeaseLiveness(
          ownPid: 100,
          ownStart: start ?? '5000',
          platform: p,
          readProcStat: (pid) => procs[pid],
          procDirExists: (pid) => dirs.contains(pid) || procs[pid] != null,
        );

    test('옛 형식(uuid만)은 판정하지 않는다', () {
      expect(me().judge('0f8fad5b-d9cb-469f-a165-70867728950e'), LeaseOwnerLiveness.unknown);
      expect(me().judge('p1:abc:5000:u'), LeaseOwnerLiveness.unknown);
    });
    test('같은 pid·같은 표식 = alive, 같은 pid·다른 표식 = dead(pid 재사용), 표식 모름 = unknown', () {
      expect(me().judge('p1:100:5000:u'), LeaseOwnerLiveness.alive);
      expect(me().judge('p1:100:4000:u'), LeaseOwnerLiveness.dead);
      expect(me().judge('p1:100:x:u'), LeaseOwnerLiveness.unknown);
      expect(me(start: 'x').judge('p1:100:5000:u'), LeaseOwnerLiveness.unknown);
    });
    test('proc: 다른 pid가 없으면 dead', () {
      expect(me().judge('p1:200:5000:u'), LeaseOwnerLiveness.dead);
    });
    test('proc: 다른 pid가 보이고 표식이 같으면 alive, 다르면 dead(pid 재사용)', () {
      final l = me(procs: {200: statLine(200, '5000')});
      expect(l.judge('p1:200:5000:u'), LeaseOwnerLiveness.alive);
      expect(l.judge('p1:200:4999:u'), LeaseOwnerLiveness.dead);
    });
    test('proc: 읽을 수 없으면(디렉터리는 있음) unknown, 해석 못 하면 unknown, 소유자 표식 x면 unknown', () {
      expect(me(dirs: {200}).judge('p1:200:5000:u'), LeaseOwnerLiveness.unknown);
      expect(me(procs: {200: 'garbage'}).judge('p1:200:5000:u'), LeaseOwnerLiveness.unknown);
      expect(me(procs: {200: statLine(200, '5000')}).judge('p1:200:x:u'), LeaseOwnerLiveness.unknown);
    });
    test('proc: 내 표식을 못 읽으면(procfs 사용 불가) 모두 unknown', () {
      expect(me(start: 'x').judge('p1:200:5000:u'), LeaseOwnerLiveness.unknown);
    });
    test('stat 의 실행 파일 이름에 공백·괄호가 있어도 22번째 값을 읽는다', () {
      final l = me(procs: {200: statLine(200, '7777', comm: 'a b) (c')});
      expect(l.judge('p1:200:7777:u'), LeaseOwnerLiveness.alive);
    });
    test('iOS: 다른 pid는 dead, 같은 pid는 alive', () {
      final l = me(p: LeasePlatform.ios, start: 'ios');
      expect(l.judge('p1:200:ios:u'), LeaseOwnerLiveness.dead);
      expect(l.judge('p1:100:ios:u'), LeaseOwnerLiveness.alive);
    });
    test('그 밖의 플랫폼: 다른 pid는 unknown', () {
      expect(me(p: LeasePlatform.other, start: 'x').judge('p1:200:x:u'), LeaseOwnerLiveness.unknown);
    });
    test('판정은 벽시계를 쓰지 않는다(시계가 뒤로 가도 같은 답)', () {
      // judge 는 시계 값을 받지 않는다. 같은 입력은 어느 시각에도 같은 답이다.
      final l = me(procs: {200: statLine(200, '5000')});
      expect(l.judge('p1:200:5000:u'), l.judge('p1:200:5000:u'));
      expect(l.judge('p1:300:5000:u'), LeaseOwnerLiveness.dead);
    });
    test('이 PC 에서 실제 /proc 으로: 방금 끝난 자식 프로세스의 pid 는 dead, 나 자신은 alive', () async {
      if (!Platform.isLinux) return;
      final real = LeaseLiveness();
      expect(real.ownStart, isNot('x'), reason: '/proc/self/stat 을 읽을 수 있어야 한다');
      final child = await Process.start('true', const []);
      await child.exitCode;
      expect(real.judge('p1:${child.pid}:123:u'), LeaseOwnerLiveness.dead);
      expect(real.judge(real.mint()), LeaseOwnerLiveness.alive);
      // pid 1(init)은 보이면 시작 표식을 비교한다 — 틀린 표식이면 dead, 못 읽으면 unknown, 절대 alive 가 아니다.
      expect(real.judge('p1:1:1:u'), isNot(LeaseOwnerLiveness.alive));
    });
  });

  group('확인 잠금 가로채기', () {
    late Directory tmp;
    late String dbPath;
    late CommunityStore store;

    setUp(() async {
      setUpSecureStorage();
      SharedPreferences.setMockInitialValues({});
      tmp = await Directory.systemTemp.createTemp('status_lease_');
      dbPath = '${tmp.path}/community.db';
      store = await CommunityStore.open(scopeRoot: '$dbPath.scope', path: dbPath, factory: databaseFactoryFfi);
    });
    tearDown(() async {
      CloudAvailability.shared = null;
      await CommunityStore.closeForTest(dbPath);
      await tmp.delete(recursive: true);
    });

    final cfgUrl = testAuthConfig().supabaseUrl;

    Future<({CommunityGate gate, FakeAccountServer server})> gateWith(CloudAvailability cloud) async {
      CloudAvailability.shared = cloud;
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      final server = FakeAccountServer();
      final gate = CommunityGate(
        checkDataOwner: ownerOk,
        config: testAuthConfig(),
        auth: auth,
        store: store,
        accountClient: server.accountClient(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'official',
      );
      addTearDown(gate.dispose);
      return (gate: gate, server: server);
    }

    // 이 프로세스 기준으로 "다른 프로세스" 흉내: 죽은 pid / 살아 있는 pid.
    LeaseLiveness liveness({Set<int> alive = const {}}) => LeaseLiveness(
          ownPid: 100,
          ownStart: '5000',
          platform: LeasePlatform.proc,
          readProcStat: (pid) => alive.contains(pid) ? statLine(pid, '9000') : null,
          procDirExists: (pid) => alive.contains(pid),
        );

    test('죽은 소유자의 잠금은 치워지고 첫 status 가 서버로 간다(수리를 빼면 0건)', () async {
      final cloud = CloudAvailability(store, cfgUrl, liveness: liveness());
      final name = '${cloud.key}:probe';
      expect(await store.acquireLease(name, 'p1:777:9000:dead', const Duration(seconds: 45)), isTrue);
      final s = await gateWith(cloud);
      final state = await s.gate.refreshNow();
      expect(s.server.statusCalls, 1, reason: '죽은 소유자의 잠금은 기다리지 않는다');
      expect(state.state, 'ok');
      expect(await cloud.deadline(), isNull);
    });

    test('살아 있는 소유자의 잠금은 가로채지 않는다(서버 요청 0건, 합성 503)', () async {
      final cloud = CloudAvailability(store, cfgUrl, liveness: liveness(alive: {777}));
      final name = '${cloud.key}:probe';
      expect(await store.acquireLease(name, 'p1:777:9000:alive', const Duration(seconds: 45)), isTrue);
      final s = await gateWith(cloud);
      final state = await s.gate.refreshNow();
      expect(state.state, 'cloud_unavailable');
      expect(s.server.statusCalls, 0);
      expect((await store.leaseRow(name))!['owner'], 'p1:777:9000:alive');
    });

    test('pid 는 보이는데 시작 표식이 다르면(pid 재사용) 죽은 것으로 보고 치운다', () async {
      final cloud = CloudAvailability(store, cfgUrl, liveness: liveness(alive: {777}));
      final name = '${cloud.key}:probe';
      expect(await store.acquireLease(name, 'p1:777:8000:reused', const Duration(seconds: 45)), isTrue);
      final s = await gateWith(cloud);
      await s.gate.refreshNow();
      expect(s.server.statusCalls, 1);
    });

    test('옛 형식(uuid만) 잠금은 지금처럼 45초를 기다린다', () async {
      final cloud = CloudAvailability(store, cfgUrl, liveness: liveness());
      final name = '${cloud.key}:probe';
      expect(await store.acquireLease(name, '0f8fad5b-d9cb-469f-a165-70867728950e', const Duration(seconds: 45)), isTrue);
      final s = await gateWith(cloud);
      final state = await s.gate.refreshNow();
      expect(state.state, 'cloud_unavailable');
      expect(s.server.statusCalls, 0);
    });

    test('판정할 수 없는 소유자(procfs 사용 불가)는 건드리지 않는다', () async {
      final cloud = CloudAvailability(
        store,
        cfgUrl,
        liveness: LeaseLiveness(ownPid: 100, ownStart: 'x', platform: LeasePlatform.proc, readProcStat: (_) => null, procDirExists: (_) => false),
      );
      final name = '${cloud.key}:probe';
      expect(await store.acquireLease(name, 'p1:777:9000:dead', const Duration(seconds: 45)), isTrue);
      final s = await gateWith(cloud);
      await s.gate.refreshNow();
      expect(s.server.statusCalls, 0);
    });

    test('두 isolate 가 동시에 죽은 잠금을 치우고 잡으려 하면 하나만 통과한다', () async {
      final a = CloudAvailability(store, cfgUrl, liveness: liveness());
      final b = CloudAvailability(store, cfgUrl, liveness: liveness());
      final name = '${a.key}:probe';
      expect(await store.acquireLease(name, 'p1:777:9000:dead', const Duration(seconds: 45)), isTrue);
      final url = Uri.parse('$cfgUrl/functions/v1/community-account/status');
      final passes = await Future.wait([
        a.admit(http.Request('POST', url)),
        b.admit(http.Request('POST', url)),
      ]);
      final admitted = passes.where((p) => p.refusal == null).length;
      expect(admitted, 1, reason: '한 번에 하나의 status 만 나간다');
    });

    test('서버 대기(deadline) 중에는 소유자가 죽었어도 대기를 지킨다', () async {
      final cloud = CloudAvailability(store, cfgUrl, liveness: liveness());
      await cloud.failed(statusCode: 429, retryAfterSeconds: 120);
      final s = await gateWith(cloud);
      final state = await s.gate.refreshNow();
      expect(state.state, 'cloud_unavailable');
      expect(s.server.statusCalls, 0);
    });
  });
}
