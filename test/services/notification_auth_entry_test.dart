import '../support/sharing_fixture.dart';
// Fresh Flutter test isolate: foreground main is never invoked. This exercises
// the actual notification entry's callback wiring and real protected retirement.
// Ported from the retired v1 FakeNative/CampaignSliceWiring harness onto the
// actual typed Kotlin host (AuthProductHostFixture): every native request the
// Dart side issues is recorded at the transport, never fabricated.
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
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/services/app_version.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/notification_background.dart';
import '../community/auth/auth_fence_fixture.dart';
import '../support/auth_product_host_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.fentanest.mysafetyreport/permissions');
  final storage = FlutterSecureStorage();
  late FenceFixture f;
  late AuthProductHostFixture control;
  // Transport-level record of actual requests: method names plus the business
  // method of every staged request (enterProtected, closeProtected, ...).
  final calls = <String>[];
  var httpCalls = 0;
  setUp(() async {
    bindSelectedSharingFixture();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    OwnershipBroker.resetEngineForTest();
    f = FenceFixture();
    await f.open();
    const db = AuthProductHostFixture.dbUuid;
    await f.store.setMeta('db_incarnation', db);
    await f.store.db.update('auth_authority', {
      'db_incarnation': db,
    }, where: 'id=1');
    f.fence = AuthCommitFence(store: f.store, dbUuid: db);
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(f.dir.path);
    control = await AuthProductHostFixture.create();
    calls.clear();
    control.beforeCall = (method, args) {
      calls.add(method);
      if (method == 'stageRequest') {
        calls.add((args['command'] as Map)['businessMethod'] as String);
      }
    };
    AuthControlWiring.invoker = control.invoke;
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
  // 원래 순서(아래 정리 → fixture 검증·DB 닫기 → 폴더 삭제)를 지키고, 아래 정리가
  // 던져도 fixture를 닫고 폴더를 지운다.
  tearDown(
    () => closeFenceAfter(() => f, () async {
      AuthCommitFenceBindings.productBootstrap = null;
      AuthCommitFenceBindings.businessUnits = null;
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthControlWiring.invoker = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await control.dispose();
    }),
  );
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
        expect(calls, isEmpty);
        httpCalls = 0;
        await runNotificationBackground();
        expect(AuthCommitFenceBindings.productBootstrap, isNotNull);
        // The retired campaign activation policy is no longer registered by
        // any entry (D185; retired_ap21_registration_test asserts the entry
        // registers only the retained product).
        expect(AuthCommitFenceBindings.sessionTransitions, isNull);
        expect(
          calls,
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
        expect(calls, contains('enterProtected'));
        expect(calls, contains('closeProtected'));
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
      expect(calls, isEmpty);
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
      expect(calls, isEmpty);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      auth.state.dispose();
      rotating.state.dispose();
    },
  );
}
