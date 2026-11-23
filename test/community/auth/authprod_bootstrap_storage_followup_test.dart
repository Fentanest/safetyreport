import '../../support/sharing_fixture.dart';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import '../../support/auth_product_host_fixture.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late AuthProductHostFixture control;
  late CommunityAuthService auth;
  var requests = 0;
  final credential = jsonEncode({
    'user_id': 'A',
    'login_instance': 'A-1',
    'access_token': 'synthetic',
    'refresh_token': 'synthetic-refresh',
    'expires_at': 4102444800,
    'state': 'active',
    'display_name': 'synthetic',
    'connected_at': '2026-10-01T00:00:00Z',
  });
  final storage = FlutterSecureStorage();

  setUp(() async {
    bindSelectedSharingFixture();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    OwnershipBroker.resetEngineForTest();
    f = FenceFixture();
    await f.open();
    await f.store.setMeta('db_incarnation', AuthProductHostFixture.dbUuid);
    await f.store.db.update('auth_authority', {
      'db_incarnation': AuthProductHostFixture.dbUuid,
    }, where: 'id=1');
    f.fence = AuthCommitFence(
      store: f.store,
      dbUuid: AuthProductHostFixture.dbUuid,
    );
    control = await AuthProductHostFixture.create();
    AuthControlWiring.invoker = control.invoke;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: credential,
    });
    requests = 0;
    auth = CommunityAuthService(
      storage: storage,
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
      client: MockClient((_) async {
        requests++;
        return http.Response('', 204);
      }),
    );
  });
  // 원래 순서(아래 정리 → fixture 검증·DB 닫기 → 폴더 삭제)를 지키고, 아래 정리가
  // 던져도 fixture를 닫고 폴더를 지운다.
  tearDown(
    () => closeFenceAfter(() => f, () async {
      auth.state.dispose();
      AuthCommitFenceBindings.productBootstrap = null;
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      AuthControlWiring.invoker = null;
      await control.dispose();
    }),
  );

  test(
    'P3-1 actual product bound-DB read failure waits without effects; reopen retries',
    () async {
      final authority = await f.store.db.query('auth_authority');
      final before = await storage.readAll();
      final path = f.store.db.path;
      var opens = 0;
      registerM1fAuthProduct(
        openStore: () async {
          opens++;
          return f.store;
        },
      );
      await CommunityStore.closeForTest(path);
      // The product adapter acquires a unit through the actual typed Kotlin transport, then
      // attempts readDbIncarnation on the closed SQLite store, not a fake Wait.
      await expectLater(
        AuthProductLifecycle.start(readSession: auth.externalAuthSession),
        throwsA(isA<AuthStorageWait>()),
      );
      await Future.wait<void>([Future<void>.value(), auth.load()]);
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      expect(await storage.readAll(), before);
      expect(requests, 0);
      expect(opens, 2);
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);

      f.store = await CommunityStore.open(scopeRoot: '$path.scope', 
        path: path,
        factory: databaseFactoryFfi,
      );
      f.fence = AuthCommitFence(
        store: f.store,
        dbUuid: AuthProductHostFixture.dbUuid,
      );
      expect(await f.store.db.query('auth_authority'), authority);
      await auth.load();
      expect(opens, 3);
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect(
        AuthCommitFenceBindings.sessionTransitions,
        isA<ControllerSessionTransitions>(),
      );
      expect(await storage.readAll(), before);
      expect(await f.store.db.query('auth_authority'), authority);
      expect(requests, 0);
    },
  );
}
