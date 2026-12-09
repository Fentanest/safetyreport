// 공유를 고르지 않았고 카카오 세션도 없는 폰의 시작(내부 219 실측: 매 실행 authInstall 대기 →
// 30초마다 community-cloud-recovery). 실제 제품 설치(registerM1fAuthProduct)·실제
// CommunityAuthService.load()·실제 CommunityGate(공용 저장소 포함)를 쓴다.
//
// 설치 대기는 보관된 카카오 자격을 지키려는 것이다. 세션이 없으면 지킬 것이 없으므로 시작 상태는
// "연결 안 됨"이어야 한다. "준비 중"이면 게이트가 이를 살아 있는 세션으로 읽어(sessionStatus
// 'valid') 공유 미선택 판정을 건너뛰고, 토큰이 없어 cloud_unavailable로 가며 30초마다 다시
// 예약한다(D204 위반).
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/auth_product_host_fixture.dart';
import '../../support/sharing_fixture.dart';
import '../fake_account.dart';
import 'auth_fence_fixture.dart';

List<Map<String, Object?>> _records(List<String> lines, String event) => lines
    .map(
      (line) =>
          (jsonDecode(line.substring('SR_U2 '.length)) as Map)
              .cast<String, Object?>(),
    )
    .where((row) => row['event'] == event)
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture fixture;
  late AuthProductHostFixture control;
  late List<String> scheduled;
  late CommunityAuthService? previousInstance;
  final config = CommunityAuthConfig.validate(
    url: 'https://proj.supabase.test',
    key: 'sb_publishable_test',
  );

  setUp(() async {
    previousInstance = CommunityAuthService.instance;
    OwnershipBroker.resetEngineForTest();
    AuthControlSharing.unbind();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    databaseFactory = databaseFactoryFfi;
    fixture = FenceFixture();
    // A phone that never logged in to Kakao has no auth authority row yet.
    await fixture.open(seed: false);
    await databaseFactory.setDatabasesPath(fixture.dir.path);
    // 제품 첫 bind는 저장소 생성 기록의 D에 묶는다(auth_control_sharing_test와 같은 준비).
    final dbUuid =
        (await FileCreationIdentityReader(
                  logicalStore: fixture.store.path,
                  scopeRoot: fixture.store.creationScopeRoot,
                ).readCurrent()
                as CreationIdentityPresent)
            .dbUuid;
    await fixture.store.setMeta('db_incarnation', dbUuid);
    control = await AuthProductHostFixture.createUnbound();
    AuthControlWiring.invoker = control.invoke;
    registerM1fAuthProduct(openStore: () async => fixture.store);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    scheduled = [];
    // The work scheduler shares the attestation channel with the session
    // writer latch FenceFixture mocks; keep the fixture's latch semantics and
    // record scheduleWork on the same handler.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeWorkScheduler.channel, (call) async {
          if (call.method == 'scheduleWork') {
            scheduled.add((call.arguments as Map)['unique'] as String);
            return {'unique': (call.arguments as Map)['unique']};
          }
          final id = (call.arguments as Map?)?['lease_id'] as String?;
          if (call.method == 'authLockSessionAcquire' && id != null) {
            if (fixture.latch != null && fixture.latch != id) return false;
            fixture.latch = id;
            return true;
          }
          if (call.method == 'authLockSessionRelease' && id != null) {
            if (fixture.latch == id) fixture.latch = null;
            return null;
          }
          throw MissingPluginException();
        });
  });

  tearDown(() async {
    await LocalDbService.closeDb();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeWorkScheduler.channel, null);
    if (previousInstance != null) {
      CommunityAuthService.instance = previousInstance!;
    }
    AuthControlSharing.unbind();
    AuthControlWiring.invoker = null;
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    await control.dispose();
    await fixture.close();
  });

  ({CommunityGate gate, FakeAccountServer server}) gateFor(
    CommunityAuthService auth,
  ) {
    final server = FakeAccountServer();
    final gate = CommunityGate(
      config: config,
      auth: auth,
      store: fixture.store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'user1',
    );
    addTearDown(gate.dispose);
    return (gate: gate, server: server);
  }

  void bindUnselected() => AuthControlSharing.bind(
    service: Object(),
    mayQueryServer: () async => false,
    isSharingActive: () async => false,
  );

  // main.dart 순서(load가 공유 조립보다 먼저)에서는 sharing_status_unavailable,
  // 판정이 묶인 뒤의 미선택은 sharing_not_allowed로 설치가 대기한다.
  for (final waitCode in ['sharing_status_unavailable', 'sharing_not_allowed']) {
    test(
      'no Kakao session + install wait ($waitCode): signed out, sharing unselected, no cloud retry',
      () async {
        if (waitCode == 'sharing_not_allowed') bindUnselected();
        final lines = <String>[];
        final previousSink = RuntimeDiagnostics.sink;
        RuntimeDiagnostics.sink = (line) {
          previousSink?.call(line);
          lines.add(line);
        };
        addTearDown(() => RuntimeDiagnostics.sink = previousSink);
        final auth = CommunityAuthService(config: config);
        addTearDown(auth.state.dispose);
        CommunityAuthService.instance = auth;
        await auth.load();
        expect(AuthCommitFenceBindings.sessionTransitions, isNull,
            reason: 'installation really waited ($waitCode)');
        final install = _records(lines, 'authInstall');
        expect(install, isNotEmpty);
        expect(install.last['stage'], 'observed');
        expect(install.last['code'], waitCode);
        expect(install.last.containsKey('error'), isFalse,
            reason: 'the expected startup wait is not an install error');
        final (:gate, :server) = gateFor(auth);
        await gate.refreshNow();
        expect(gate.nextCloudAttempt, isNull,
            reason: 'the gate keeps no 30-second retry of its own');
        expect(server.requests, isEmpty, reason: 'no HTTP for the wait');
        expect(scheduled, isNot(contains(communityRecoveryUniqueName)));
        expect(gate.sessionStatus(), 'none');
        expect(await gate.mayQuerySharingResult(), MayQueryResult.no);
        // No Kakao session: the gate's ordinary signed-out answer, decided before any
        // sharing query (no token, no server read).
        expect(gate.state.state, 'kakao_required');
        expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
      },
    );
  }

  test(
    'a foreground initial-bind wait installs on the next trigger after bind',
    () async {
      final lines = <String>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = (line) {
        previousSink?.call(line);
        lines.add(line);
      };
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);
      final auth = CommunityAuthService(config: config);
      addTearDown(auth.state.dispose);
      CommunityAuthService.instance = auth;
      await auth.load();
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      expect(_records(lines, 'authInstall').last['stage'], 'observed');

      // FLOW now binds the assembled selected-sharing service.
      AuthControlSharing.bind(
        service: Object(),
        mayQueryServer: () async => true,
        isSharingActive: () async => true,
      );
      await AuthProductLifecycle.ensureInstalled();
      expect(
        AuthCommitFenceBindings.sessionTransitions,
        isA<ControllerSessionTransitions>(),
        reason: 'the wait must not stop installation forever',
      );
      expect(
        _records(lines, 'authInstall')
            .where((row) => row['code'] == 'installed'),
        hasLength(1),
      );
    },
  );

  test(
    'stored Kakao session + install wait stays preparing (credential is kept)',
    () async {
      bindUnselected();
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: jsonEncode({
          'user_id': 'A',
          'login_instance': 'A-1',
          'access_token': 'synthetic',
          'refresh_token': 'synthetic-refresh',
          'expires_at': 4102444800,
          'state': 'active',
          'display_name': 'synthetic',
          'kakao_id': '910001',
          'connected_at': '2026-10-01T00:00:00Z',
        }),
      });
      final auth = CommunityAuthService(config: config);
      addTearDown(auth.state.dispose);
      await auth.load();
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(auth.state.value.account, isNotNull);
    },
  );

  test(
    'after a signed-out start, choosing sharing and logging in with Kakao installs and connects',
    () async {
      bindUnselected();
      final auth = CommunityAuthService(
        config: config,
        launcher: (_) async => true,
        client: MockClient((r) async {
          if (r.url.path.endsWith('/token')) {
            return http.Response(
              jsonEncode({
                'access_token': 'synthetic-access',
                'refresh_token': 'synthetic-refresh',
                'expires_in': 3600,
              }),
              200,
            );
          }
          if (r.url.path.endsWith('/user')) {
            return http.Response(
              jsonEncode({
                'id': 'fixture-owner',
                'user_metadata': {'nickname': 'synthetic'},
                'identities': [
                  {
                    'provider': 'kakao',
                    'identity_data': {'provider_id': '1234567'},
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('', 204);
        }),
      );
      addTearDown(auth.state.dispose);
      CommunityAuthService.instance = auth;
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      // The user chooses sharing: the assembled judge now allows preparation and
      // sharing work (the same selected-sharing binding the product-path tests use).
      bindSelectedSharingFixture();
      await auth.startLogin();
      expect(
        await auth.handleCallbackLink(
          'com.fentanest.mysafetyreport://auth/callback?code=synthetic',
        ),
        CommunityLinkOutcome.confirmRequired,
      );
      expect(await auth.confirmCandidate(), isTrue);
      expect(
        AuthCommitFenceBindings.sessionTransitions,
        isA<ControllerSessionTransitions>(),
        reason: 'the login entrance installed on its own',
      );
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect(await auth.sessionUserId(), 'fixture-owner');
      expect((await fixture.fence.readAuthority())!.ownerId, 'fixture-owner');
    },
  );
}
