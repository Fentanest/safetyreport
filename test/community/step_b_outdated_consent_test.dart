// Step B(consent_outdated) 회귀 시험.
//
// 결함 A: 서버가 동의문 갱신(outdated)을 알려 준 기존 기여자의 세션·선택 표시를
//   D216 미동의 정리가 잘못 지워 「확인하고 있어요」에 영구 교착되던 문제.
// 결함 B: 이미 결함 A를 맞은 폰(세션은 없지만 문맥 행에 기여자 지문과 outdated
//   동의 이력이 남음)이 공유 동의 증거를 잃어 서버 확인을 영영 못 하던 문제.
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart'
    show AuthCommitFenceBindings, AuthFenceWait;
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/widgets/device_sharing_status.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

const _fingerprint = 'fp-32hex';
const _member = '12345';

/// 실제 앱처럼 로그아웃(세션 없음)이면 `verifiedGateSession`이 null이다.
/// base 스텁은 disconnected인데도 기록을 돌려줘, 실제로는 일어나지 않는
/// 로그아웃 무효화(문맥 비활성화) 경로를 시험 중에 만들 수 있다.
class _DisconnectNullAuth extends StubAuthService {
  @override
  ({CommunityAccountPhase phase, bool restored, bool storageOnly})?
  get verifiedGateSession {
    final phase = state.value.phase;
    if (phase == CommunityAccountPhase.disconnected) return null;
    return (phase: phase, restored: false, storageOnly: false);
  }
}

Future<void> _resetPersonalDb() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm', '-journal']) {
    final f = File('$path$ext');
    if (f.existsSync()) await f.delete();
  }
}

Future<Directory> _isolatePersonalDb() async {
  final dir = await Directory.systemTemp.createTemp('personal-db-step-b-');
  await databaseFactory.setDatabasesPath(dir.path);
  return dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late Directory personalDir;
  late CommunityStore store;
  late StubAuthService auth;
  late FakeAccountServer server;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    personalDir = await _isolatePersonalDb();
    await _resetPersonalDb();
    dir = await Directory.systemTemp.createTemp('step-b-');
    store = await CommunityStore.open(
      scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    auth.kakaoId = _member;
    server = FakeAccountServer(status: statusJson);
  });

  tearDown(() async {
    SharingScope.resetForTest();
    AuthControlSharing.unbind();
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

  CommunityGate makeGate() {
    final gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'User@Example.com',
      checkDataOwner: ownerOk,
    );
    addTearDown(gate.dispose);
    return gate;
  }

  SharingStatusService assembleEvidence({
    Future<String?> Function()? dbOwner,
    Future<String?> Function()? sessionFingerprint,
  }) => assembleSharingStatus(
    requireFreshSharing: () async =>
        const GateState(state: 'kakao_required', canEnter: false),
    store: store,
    dbOwner: dbOwner ?? () async => _member,
    sessionFingerprint:
        sessionFingerprint ?? () async => _fingerprint,
  );

  /// 공유 중이던 기존 기여자: active 문맥 + 과거 명시 동의 전환 + G1.
  Future<void> seedLegacyContributor() async {
    final history = ConsentHistory(store);
    await history.event(
      _fingerprint,
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
        'contributor': {'status': 'active'},
      },
      grant: 'grant-1',
    );
    await history.acceptedExplicitly(_fingerprint);
    await history.event(
      _fingerprint,
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
        'contributor': {'status': 'active'},
      },
      grant: 'grant-2',
    );
    await history.markG1(
      _fingerprint,
      _member,
      'dataset-key',
      session: 'sess-old',
    );
    await store.setContext({
      'contributor_fingerprint': _fingerprint,
      'consent_grant_id': 'grant-2',
      'dataset_key': 'dataset-key',
      'policy_version': '2026-09-28.1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    await prefs.setBool(AppPrefsKeys.sharingHadValidConsent, true);
  }

  test('결함 A: Step B outdated는 기존 기여자의 세션·표시를 지우지 않는다',
      () async {
    await seedLegacyContributor();
    // 과거 ok 전환을 거쳤으므로 명시 동의 플래그는 false다(전제 확인).
    final before = await ConsentHistory(store).latest(_fingerprint);
    expect(before?['accepted_explicitly'], isFalse);
    expect(before?['last_g1'], isA<Map>());

    server = FakeAccountServer(
      status: () => statusJson(
        consentState: 'outdated',
        grantId: 'grant-new',
        consentPolicy: '2026-10-21.1',
      ),
    );
    final gate = makeGate();
    final state = await gate.refreshNow();
    expect(state.state, 'consent_required');
    expect(state.canEnter, isFalse);
    expect(deviceSharingChecking(await gate.deviceSharingVerdict), isFalse);
    // 카카오 세션·선택 표시 유지.
    expect(auth.state.value.phase, CommunityAccountPhase.connected);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(AppPrefsKeys.sharingSelected), isTrue);
    expect(prefs.getBool(AppPrefsKeys.sharingHadValidConsent), isTrue);
    // 문맥도 남아 있다(사전 공유 문맥을 지우지 않음).
    expect((await store.context())?['contributor_fingerprint'], _fingerprint);

    // 재시작 시뮬레이션: 같은 저장소로 새 게이트.
    final restarted = makeGate();
    expect(await restarted.mayQuerySharing(), isTrue);
    // Step B 시작 경로: 증거 서비스가 서버 확인을 허용하고 준비 단계를 통과한다.
    final restartedService = assembleEvidence();
    expect(await restartedService.mayQueryServer(), isTrue);
    AuthControlSharing.bind(
      service: restartedService,
      mayQueryServer: restartedService.mayQueryServer,
      isSharingActive: restartedService.isSharingActive,
    );
    await AuthControlSharing.requirePreparation();
    final again = await restarted.refreshNow();
    expect(again.state, 'consent_required');
    expect(deviceSharingChecking(await restarted.deviceSharingVerdict), isFalse);
    expect(auth.state.value.phase, CommunityAccountPhase.connected);
    expect(prefs.getBool(AppPrefsKeys.sharingSelected), isTrue);
  });

  test('결함 A: revoked(사전 이력)도 D216 정리로 세션·표시를 지우지 않는다',
      () async {
    // G1 없이, 과거 ok 전환을 거쳐 accepted_explicitly == false인 기존 기여자.
    // (명시 동의 플래그가 남아 있으면 수리 전 기존 가드에도 걸리므로 전제를 고정한다.)
    final history = ConsentHistory(store);
    await history.event(
      _fingerprint,
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
        'contributor': {'status': 'active'},
      },
      grant: 'grant-1',
    );
    await history.acceptedExplicitly(_fingerprint);
    await history.event(
      _fingerprint,
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
        'contributor': {'status': 'active'},
      },
      grant: 'grant-2',
    );
    final before = await history.latest(_fingerprint);
    expect(before?['accepted_explicitly'], isFalse);
    expect(before?['last_g1'], isNull);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);

    server = FakeAccountServer(
      status: () => statusJson(consentState: 'revoked', consentPolicy: null),
    );
    final gate = makeGate();
    final state = await gate.refreshNow();
    expect(state.state, 'consent_required');
    // revoked는 consentState != none이므로 미동의 세션 정리를 부르지 않는다.
    // (G1이 없어 soft_reset이 아니라 consent_required로 끝난다.)
    expect(auth.state.value.phase, CommunityAccountPhase.connected);
    expect(prefs.getBool(AppPrefsKeys.sharingSelected), isTrue);
  });

  test('결함 B: 이미 맞은 폰은 문맥 지문의 outdated 동의로 다시 서버를 묻는다',
      () async {
    // 세션 없음. 문맥 행에 기여자 지문이 남고, ConsentHistory는 outdated + G1.
    auth.setPhase(CommunityAccountPhase.disconnected);
    final history = ConsentHistory(store);
    await history.event(
      _fingerprint,
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
        'contributor': {'status': 'active'},
      },
      grant: 'grant-old',
    );
    await history.markG1(_fingerprint, _member, 'dataset-key', session: 'sess-old');
    await history.event(
      _fingerprint,
      'consent_required',
      'server-status',
      status: {
        'consent': {'state': 'outdated'},
      },
      grant: 'grant-outdated',
    );
    await store.setContext({
      'contributor_fingerprint': _fingerprint,
      'consent_grant_id': 'grant-outdated',
      'dataset_key': 'dataset-key',
      'policy_version': '2026-09-28.1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    await store.deactivateContext('gate:consent_required');

    final latest = await ConsentHistory(store).latest(_fingerprint);
    expect(latest?['consent_state'], 'outdated');
    expect(latest?['local_revoke'], isFalse);
    expect(latest?['suspended'], isFalse);
    expect((await store.context())?['contributor_fingerprint'], _fingerprint);

    // 증거 판정과 실제 바인딩된 준비 통과.
    expect(
      await sharingConsentEvidence(
        store: store,
        dbOwner: () async => _member,
        sessionFingerprint: () async => null,
      ),
      isTrue,
    );
    final service = assembleEvidence(sessionFingerprint: () async => null);
    expect(await service.mayQueryServer(), isTrue);
    AuthControlSharing.bind(
      service: service,
      mayQueryServer: service.mayQueryServer,
      isSharingActive: service.isSharingActive,
    );
    await AuthControlSharing.requirePreparation();

    final gate = makeGate();
    final first = await gate.refreshNow();
    expect(first.state, 'kakao_required');
    expect(deviceSharingChecking(await gate.deviceSharingVerdict), isFalse);
    expect(server.statusCalls, 0, reason: '세션 없는 폰은 206을 부르지 않는다');

    // 첫 실행 뒤 inactive_reason이 바뀐 상태에서 2차 재시작.
    expect(
      (await store.context())?['inactive_reason'],
      'gate:kakao_required',
    );
    final restartedService = assembleEvidence(sessionFingerprint: () async => null);
    expect(await restartedService.mayQueryServer(), isTrue);
    final restarted = makeGate();
    final second = await restarted.refreshNow();
    expect(second.state, 'kakao_required');
    expect(deviceSharingChecking(await restarted.deviceSharingVerdict), isFalse);
    expect(server.statusCalls, 0);
  });

  test('순수 D216 미동의: 정리 뒤 재시작해도 교착 없이 kakao_required', () async {
    auth = _DisconnectNullAuth()..setPhase(CommunityAccountPhase.connected);
    auth.kakaoId = _member;
    auth.connectedAt = '2026-10-21T01:00:00.000Z';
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

    final gate = makeGate();
    final state = await gate.refreshNow();
    expect(state.state, 'consent_required');
    expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
    expect(prefs.getBool(AppPrefsKeys.sharingSelected), isNot(true));
    expect(prefs.getBool(AppPrefsKeys.sharingHadValidConsent), isNot(true));
    // 미공유 폰에는 빈 비활성 문맥 행을 새로 만들지 않는다.
    expect(await store.context(), isNull);

    final beforeRestart = server.statusCalls;
    final oldBootstrap = AuthCommitFenceBindings.productBootstrap;
    AuthCommitFenceBindings.productBootstrap = () async =>
        throw const AuthFenceWait('sharing_not_allowed');
    addTearDown(
      () => AuthCommitFenceBindings.productBootstrap = oldBootstrap,
    );
    final service = CommunityAuthService(
      config: testAuthConfig(),
      storage: const FlutterSecureStorage(),
    );
    addTearDown(service.state.dispose);
    await service.load();
    expect(service.verifiedGateSession?.storageOnly, isTrue);
    final restarted = CommunityGate(
      config: testAuthConfig(),
      auth: service,
      store: store,
      accountClient: server.accountClient(),
      appMode: () => 'standalone',
    );
    addTearDown(restarted.dispose);
    final restartState = await restarted.refreshNow();
    expect(restartState.state, 'kakao_required');
    expect(deviceSharingChecking(await restarted.deviceSharingVerdict), isFalse);
    expect(server.statusCalls, beforeRestart, reason: '재시작 206 요청 0');
  });

  test('미선택·철회·정지·타 계정은 공유 동의 증거가 아니다', () async {
    Future<bool> evidence() => sharingConsentEvidence(
      store: store,
      dbOwner: () async => _member,
      sessionFingerprint: () async => null,
    );

    Future<void> seedContext(String fingerprint) => store.setContext({
      'contributor_fingerprint': fingerprint,
      'dataset_key': 'dataset-key',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });

    // 문맥 없음.
    expect(await evidence(), isFalse);

    // 빈 중립 문맥(기여자 지문 없음).
    await store.deactivateContext('gate:kakao_required');
    expect(await evidence(), isFalse);

    // 로컬 철회: 서로 다른 지문으로 앞단 조건이 섞이지 않게 한다.
    await seedContext('fp-revoked');
    await ConsentHistory(store).event(
      'fp-revoked',
      'consent_required',
      'local-revoke',
      localRevoke: true,
    );
    expect(await evidence(), isFalse);

    // 서버 정지.
    await seedContext('fp-suspended');
    await ConsentHistory(store).event(
      'fp-suspended',
      'suspended',
      'server-status',
    );
    expect(await evidence(), isFalse);

    // 다른 주인의 G1: active grant가 있어도 타 주인 G1이면 근거가 아니다.
    await seedContext('fp-other-owner');
    await ConsentHistory(store).event(
      'fp-other-owner',
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
        'contributor': {'status': 'active'},
      },
      grant: 'grant-other',
    );
    await ConsentHistory(
      store,
    ).markG1('fp-other-owner', 'other-member', 'dataset-key');
    final other = await ConsentHistory(store).latest('fp-other-owner');
    expect(other?['consent_state'], 'active');
    expect(other?['grant_id'], 'grant-other');
    expect((other?['last_g1'] as Map?)?['member'], 'other-member');
    expect(await evidence(), isFalse);
  });

  test('개인 DB를 열지 못해도 이력 없음·철회·정지는 false로 끝난다', () async {
    // 개인 DB를 여는 호출 자체가 실패로 드러나게 한다. 이 세 경우에는 G1 비교가
    // 없으므로 dbOwner를 부를 이유가 없다(미선택 폰·개인 DB 미초기화 환경).
    Future<bool> evidence() => sharingConsentEvidence(
      store: store,
      dbOwner: () async => throw StateError('must not open personal db'),
      sessionFingerprint: () async => null,
    );

    Future<void> seedContext(String fingerprint) => store.setContext({
      'contributor_fingerprint': fingerprint,
      'dataset_key': 'dataset-key',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });

    // 이력 없음: 세션은 없고 문맥 행에 기여자 지문만 남은 폰.
    await seedContext('fp-no-history');
    expect(await ConsentHistory(store).latest('fp-no-history'), isNull);
    expect(await evidence(), isFalse);

    // 로컬 철회.
    await seedContext('fp-db-revoked');
    await ConsentHistory(store).event(
      'fp-db-revoked',
      'consent_required',
      'local-revoke',
      localRevoke: true,
    );
    expect((await ConsentHistory(store).latest('fp-db-revoked'))?['local_revoke'],
        isTrue);
    expect(await evidence(), isFalse);

    // 서버 정지.
    await seedContext('fp-db-suspended');
    await ConsentHistory(store).event(
      'fp-db-suspended',
      'suspended',
      'server-status',
    );
    expect((await ConsentHistory(store).latest('fp-db-suspended'))?['suspended'],
        isTrue);
    expect(await evidence(), isFalse);
  });
}
