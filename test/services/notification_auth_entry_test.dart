import '../support/sharing_fixture.dart';
// Fresh Flutter test isolate: foreground main is never invoked. This exercises
// the actual notification entry's callback wiring and real protected retirement.
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/services/app_version.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/notification_background.dart';
import '../community/auth/auth_fence_fixture.dart';
import '../community/campaign/control/control_harness.dart';
import '../community/campaign/control/fake_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.fentanest.mysafetyreport/permissions');
  final storage = FlutterSecureStorage();
  late FenceFixture f;
  late CH control;
  late FakeNative native;
  var httpCalls = 0;
  setUp(() async {
    bindSelectedSharingFixture();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    CampaignSliceWiring.activationPolicy = null;
    OwnershipBroker.resetEngineForTest();
    f = FenceFixture();
    await f.open();
    await f.store.setMeta('db_incarnation', 'dbA');
    await f.store.db.update('auth_authority', {
      'db_incarnation': 'dbA',
    }, where: 'id=1');
    f.fence = AuthCommitFence(store: f.store, dbUuid: 'dbA');
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(f.dir.path);
    control = await CH.create();
    native = FakeNative(control);
    CampaignSliceWiring.invoker = native.invoke;
    SharedPreferences.setMockInitialValues(
      {},
    ); // Early return after callback setup, before any DB/auth access.
    AppVersion.value = '2.7.5';
    httpCalls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'notificationWorkFinish');
          expect((call.arguments as Map)['success'], isFalse);
          return null;
        });
  });
  tearDown(() async {
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    CampaignSliceWiring.activationPolicy = null;
    CampaignSliceWiring.invoker = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await control.dispose();
    await f.close();
  });
  CommunityAuthService service(String mode) {
    final foreign =
        'x.${base64Url.encode(utf8.encode('{"iss":"https://other.test/auth/v1"}'))}.x';
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode({
        'user_id': 'A',
        'login_instance': 'A-1',
        'access_token': mode == 'foreign' ? foreign : 'synthetic',
        'refresh_token': 'synthetic-refresh',
        'expires_at': mode == 'invalid_grant' ? 1 : 4102444800,
        'state': 'active',
        'display_name': '합성 계정',
        'connected_at': '2026-10-01T00:00:00Z',
      }),
    });
    return CommunityAuthService(
      storage: storage,
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
      client: MockClient((request) async {
        httpCalls++;
        if (mode == 'rotation') {
          return http.Response(
            jsonEncode({
              'access_token': 'rotated',
              'refresh_token': 'rotated-refresh',
              'expires_in': 3600,
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'error': 'invalid_grant'}), 400);
      }),
    );
  }

  for (final mode in ['invalid_grant', 'foreign']) {
    test(
      '$mode retirement: missing notification registration fails; actual entry installs callbacks and protected retirement succeeds',
      () async {
        final auth = service(mode);
        final before = await storage.read(key: CommunityAuthService.sessionKey);
        // Regression control: independent isolate with no provider is not a normal reauth success.
        await expectLater(
          auth.getAccessTokenResult(),
          throwsA(waitCode('transition_provider_unavailable')),
        );
        expect(
          await storage.read(key: CommunityAuthService.sessionKey),
          before,
        );
        expect(native.calls, isEmpty);
        httpCalls = 0;
        await runNotificationBackground();
        expect(AuthCommitFenceBindings.productBootstrap, isNotNull);
        expect(CampaignSliceWiring.activationPolicy, isNotNull);
        expect(AuthCommitFenceBindings.sessionTransitions, isNull);
        expect(
          native.calls,
          isEmpty,
          reason: 'registering callbacks never opens/grants',
        );
        expect(httpCalls, 0);
        final result = await auth.getAccessTokenResult();
        expect(result.status, CommunityTokenStatus.reauthRequired);
        final saved =
            jsonDecode(
                  (await storage.read(key: CommunityAuthService.sessionKey))!,
                )
                as Map;
        expect(saved['state'], 'reauth_required');
        expect(saved['user_id'], 'A');
        expect(
          (await f.fence.readAuthority())!.phase,
          AuthPhase.reauthRequired,
        );
        expect(native.calls, contains('enterProtected'));
        expect(native.calls, contains('closeProtected'));
        expect(httpCalls, mode == 'invalid_grant' ? 1 : 0);
        auth.state.dispose();
      },
    );
  }
  test(
    'fresh token and normal rotation need no identity retirement or fabricated grant',
    () async {
      final broker = OwnershipBroker.engine;
      final v2 = broker.controlTransport();
      await runNotificationBackground();
      expect(identical(OwnershipBroker.engine, broker), isTrue);
      expect(
        identical(OwnershipBroker.engine.controlTransport(), v2),
        isTrue,
        reason: 'entry registration must retain the engine-shared v2 broker',
      );
      final auth = service('fresh');
      expect(
        (await auth.getAccessTokenResult()).status,
        CommunityTokenStatus.ok,
      );
      expect(httpCalls, 0);
      expect(native.calls, isEmpty);
      // Same identity, actual successful token rotation through the physical latch.
      final rotating = service('rotation');
      final saved =
          jsonDecode(
                (await storage.read(key: CommunityAuthService.sessionKey))!,
              )
              as Map;
      saved['expires_at'] = 1;
      await storage.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode(saved),
      );
      expect(
        (await rotating.getAccessTokenResult()).status,
        CommunityTokenStatus.ok,
      );
      expect(httpCalls, 1);
      expect(native.calls, isEmpty);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      auth.state.dispose();
      rotating.state.dispose();
    },
  );
}
