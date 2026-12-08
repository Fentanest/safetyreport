// §9.2-1: 연동을 선택하지 않은 폰은 206 요청 0 — 처음 실행·동기화·알림 확인·
// 재시작·오래된 예약. 실제 DB·실제 저장소를 쓴다(일반 async 시험).
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';
import '../support/auth_protocol_adapter.dart';

Future<void> _resetPersonalDb() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm', '-journal']) {
    final f = File('$path$ext');
    if (f.existsSync()) await f.delete();
  }
}

/// 개인 DB 파일을 이 묶음 전용 임시 폴더로 둔다. 기본 DB 경로는 다른 시험
/// 파일과 함께 쓰면 OS 파일 잠금이 걸려 실패한다.
Future<Directory> _isolatePersonalDb() async {
  final dir = await Directory.systemTemp.createTemp('personal-db-');
  await databaseFactory.setDatabasesPath(dir.path);
  return dir;
}

Future<void> _configureOfficial({String username = 'user1'}) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(AppPrefsKeys.appMode, 'standalone');
  await prefs.setString(AppPrefsKeys.standaloneUsername, username);
  await prefs.setString('official_session_epoch', 'e1');
  const storage = FlutterSecureStorage();
  await storage.write(
    key: 'official_session_v1',
    value: const OfficialSession(
      token: 't',
      username: 'user1',
      epoch: 'e1',
      cookies: {'JSESSIONID': 'j'},
    ).encode(),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late StubAuthService auth;
  late FakeAccountServer server;
  late Directory dir;
  late CommunityStore store;
  late Directory personalDir;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    personalDir = await _isolatePersonalDb();
    await _resetPersonalDb();
    auth = StubAuthService()..setPhase(CommunityAccountPhase.disconnected);
    server = FakeAccountServer(status: () => statusJson());
    dir = await Directory.systemTemp.createTemp('unselected-206-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
    await _resetPersonalDb();
    try {
      await personalDir.delete(recursive: true);
    } catch (_) {}
  });

  CommunityGate gate() {
    final g = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'user1',
    );
    addTearDown(g.dispose);
    return g;
  }

  test('unselected phone: personal allowed, zero 206 requests', () async {
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    final g = gate();
    // 세션 없음 → kakao_required(서버 상태 읽기 전). 어느 쪽도 206을 부르지 않는다.
    final state = await g.refreshNow();
    expect(state.state, 'kakao_required');
    expect(state.canEnter, isFalse);
    expect(server.statusCalls, 0, reason: '미선택 폰의 206 요청 0');
    expect(g.personalAllowed, isTrue);
    expect(g.canBrowse, isTrue);
    expect(await g.requireLocalAccess(), isTrue);
    // 공유 서버의 명시적 거부가 있어도 개인 수집 입장은 통과한다.
    await store.setMeta('access_explicit_denial_v1', 'consent_required');
    expect(
      await SyncOperationAdmission.runPersonal(
        () async => 'personal-ok',
        'busy',
        openStore: () async => store,
      ),
      'personal-ok',
    );
    expect(
      SyncOperationAdmission.run(
        () async => 'x',
        'busy',
        openStore: () async => store,
      ),
      throwsA(isA<SyncAdmissionDenied>()),
    );
  });

  test('selected phone queries the server once', () async {
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    auth.setPhase(CommunityAccountPhase.connected);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    final g = gate();
    final state = await g.refreshNow();
    expect(state.state, isNot('sharing_unselected'));
    expect(server.statusCalls, greaterThan(0));
  });

  test('legacy install with past selection may query the server', () async {
    // v2.6.4 이하·owner 없는 기존 DB와 달리, 과거 선택이 입증된 설치는
    // 서버 재확인으로 이어진다(전부 ok migration 없음).
    installAuthProtocolAdapter();
    addTearDown(clearAuthProtocolAdapter);
    await _configureOfficial();
    await LocalDbService.adoptOwnerIfEmpty('12345');
    auth.setPhase(CommunityAccountPhase.connected);
    auth.kakaoId = '12345';
    await ConsentHistory(store).event(
      'fp-32hex',
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
      },
      grant: 'grant-1',
    );
    final g = gate();
    final state = await g.refreshNow();
    expect(state.canEnter, isTrue);
    expect(server.statusCalls, greaterThan(0));
    expect(await g.requireLocalAccess(), isTrue);
  });

  test('fresh install with nothing configured queries nothing', () async {
    final g = gate();
    final state = await g.refreshNow();
    // 세션·설정 없음 → kakao_required(서버 상태 읽기 전). 206 요청 0.
    expect(state.state, 'kakao_required');
    expect(server.statusCalls, 0);
    expect(g.personalAllowed, isFalse);
    expect(g.canBrowse, isFalse);
  });

  test('mayQuerySharing is the 206 choke point', () async {
    // 신선 설치: 묻지 않는다.
    expect(await gate().mayQuerySharing(), isFalse);
    // 선택: 묻는다.
    var prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    expect(await gate().mayQuerySharing(), isTrue);
    // 연결된 세션: 묻는다(기록이 없어도 현재 연결의 상태를 읽는다).
    SharedPreferences.setMockInitialValues({});
    auth.setPhase(CommunityAccountPhase.connected);
    expect(await gate().mayQuerySharing(), isTrue);
    // 과거 동의 기록 증거는 조립 단위 시험이 맡는다
    // (sharing_assembly_test: recorded grant is evidence).
  });

  test('login refresh fails closed if the sharing database is closed', () async {
    await CommunityStore.closeForTest(store.path);
    final g = gate();
    auth.setPhase(CommunityAccountPhase.connected);
    final state = await g.refreshNow();
    expect(state.canEnter, isFalse);
    expect(state.reasons, contains('local_db_unavailable'));
    expect(server.requests, isEmpty);
  });

  test('M2: gate denial is enforced, not bypassed', () async {
    // 변이 M2(게이트의 mayQuerySharing 차단을 지움)를 죽인다.
    // 유효 세션 + 명시적 거부 → sharing_unselected에서 멈춘다.
    auth.setPhase(CommunityAccountPhase.connected);
    final g = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'user1',
      mayQuerySharingOverride: () async => false,
    );
    addTearDown(g.dispose);
    final state = await g.refreshNow();
    expect(state.state, 'sharing_unselected');
    expect(server.requests, isEmpty);
  });

  test('mayQuerySharingResult distinguishes unknown from no', () async {
    // P2-5: 판정 실패는 "확인 못 함"이다. 연동 안 함과 합치지 않는다.
    final throwing = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'user1',
      mayQuerySharingOverride: () async => throw StateError('disk'),
    );
    addTearDown(throwing.dispose);
    expect(
      await throwing.mayQuerySharingResult(),
      MayQueryResult.unknown,
    );
    expect(await gate().mayQuerySharingResult(), MayQueryResult.no);
  });

  test('unreadable gate verdict does not become unselected', () async {
    // P2-5: 확인 못 함 → 다음 확인에 맡긴다. sharing_unselected로 바꾸지 않는다.
    auth.setPhase(CommunityAccountPhase.connected);
    final g = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'user1',
      mayQuerySharingOverride: () async => throw StateError('disk'),
    );
    addTearDown(g.dispose);
    final state = await g.refreshNow();
    expect(state.state, isNot('sharing_unselected'));
    expect(state.state, 'cloud_unavailable');
  });

  test('D216: server no-consent releases a dormant session and clears marks', () async {
    // 옛 세션 + 서버 "동의 없음" + 로컬 동의 흔적 없음 → 세션 정리 + 표시 지움.
    // 그 뒤로는 지도 탭 버튼 전까지 206 요청 0.
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    auth.setPhase(CommunityAccountPhase.connected);
    auth.connectedAt = '2026-10-21T01:00:00.000Z'; // 묵은 세션으로 둔다.
    server = FakeAccountServer(
      status: () => statusJson(
        consentState: 'none',
        consentPolicy: null,
        grantId: null,
      ),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    await prefs.setBool(AppPrefsKeys.sharingHadValidConsent, true);
    final g = gate();
    final state = await g.refreshNow();
    expect(state.state, 'consent_required');
    expect(server.requests, isNotEmpty);
    expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
    expect(prefs.getBool(AppPrefsKeys.sharingSelected), isNot(true));
    expect(prefs.getBool(AppPrefsKeys.sharingHadValidConsent), isNot(true));
    final before = server.requests.length;
    final again = await g.refreshNow();
    expect(again.state, 'kakao_required');
    expect(server.requests.length, before, reason: '정리 뒤 206 요청 0');
  });
}
