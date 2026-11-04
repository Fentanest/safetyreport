import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import '../campaign/control/control_harness.dart';
import '../campaign/control/fake_native.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late CH control;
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
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    OwnershipBroker.resetEngineForTest();
    f = FenceFixture();
    await f.open();
    await f.store.setMeta('db_incarnation', 'dbA');
    await f.store.db.update('auth_authority', {
      'db_incarnation': 'dbA',
    }, where: 'id=1');
    f.fence = AuthCommitFence(store: f.store, dbUuid: 'dbA');
    control = await CH.create();
    CampaignSliceWiring.invoker = FakeNative(control).invoke;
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
  tearDown(() async {
    auth.state.dispose();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    CampaignSliceWiring.invoker = null;
    await control.dispose();
    await f.close();
  });

  CampaignControlClient statusClient() => CampaignControlClient(
    FakeNative(control).invoke,
    newRequestId: newUuidV4,
  );

  test(
    'U2: restart with a bound DB (native Recovering) re-bootstraps, installs and keeps the stored session',
    () async {
      final before = await storage.readAll();
      registerM1fAuthProduct(
        openStore: () async {
          return f.store;
        },
      );
      // process death: same ledger file, new process, health=Recovering, boundDbUuid kept
      await control.restart(recoverBoundOnBoot: true);
      CampaignSliceWiring.invoker = FakeNative(control).invoke;
      final st = await statusClient().status();
      expect(st.data['boundDbUuid'], 'dbA');
      expect(st.code, isNot('Ready'));

      await AuthProductLifecycle.start(readSession: auth.externalAuthSession);
      await auth.load();
      expect(
        auth.state.value.phase,
        CommunityAccountPhase.connected,
        reason:
            'a stored healthy session must not ask for a new login after restart',
      );
      expect((await statusClient().status()).code, 'Ready');
      expect((await statusClient().status()).data['boundDbUuid'], 'dbA');
      expect(await storage.readAll(), before);
      expect(requests, 0);
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    },
  );

  test(
    'U2: restart with a DIFFERENT local incarnation never re-binds native; startup shows preparing, session untouched',
    () async {
      final before = await storage.readAll();
      await f.store.setMeta('db_incarnation', 'dbOther');
      registerM1fAuthProduct(openStore: () async => f.store);
      await control.restart(recoverBoundOnBoot: true);
      CampaignSliceWiring.invoker = FakeNative(control).invoke;
      await auth.load();
      final st = await statusClient().status();
      expect(
        st.data['boundDbUuid'],
        'dbA',
        reason: 'native binding is never replaced',
      );
      expect(st.code, 'Recovering');
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(auth.state.value.notice, contains('준비'));
      expect(await storage.readAll(), before);
      expect(requests, 0);
    },
  );

  test(
    'U2: repeated restarts keep recovering and keep the session (no re-login request)',
    () async {
      final before = await storage.readAll();
      registerM1fAuthProduct(openStore: () async => f.store);
      for (var n = 0; n < 3; n++) {
        await control.restart(recoverBoundOnBoot: true);
        CampaignSliceWiring.invoker = FakeNative(control).invoke;
        AuthCommitFenceBindings.productBootstrap = null;
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
        registerM1fAuthProduct(openStore: () async => f.store);
        await auth.load();
        expect(
          auth.state.value.phase,
          CommunityAccountPhase.connected,
          reason: 'restart #$n',
        );
        expect((await statusClient().status()).code, 'Ready');
      }
      expect(await storage.readAll(), before);
      expect(requests, 0);
    },
  );

  test(
    'AUTH-REC-P2-A: transient openStore failure during bootstrap releases the capability; same-process retry reaches connected',
    () async {
      final before = await storage.readAll();
      var failing = true;
      registerM1fAuthProduct(openStore: () async => failing ? null : f.store);
      await control.restart(recoverBoundOnBoot: true);
      CampaignSliceWiring.invoker = FakeNative(control).invoke;

      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(
        control.bootstrapCapability,
        isNull,
        reason: 'the failed bootstrap released its native capability',
      );
      expect((await statusClient().status()).code, 'Recovering');

      failing = false; // the store is healthy again, SAME process (no restart)
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect((await statusClient().status()).code, 'Ready');
      expect((await statusClient().status()).data['boundDbUuid'], 'dbA');
      expect(await storage.readAll(), before);
      expect(requests, 0);
    },
  );

  test(
    'FakeNative models the Kotlin capability lifetime: Granted -> Busy until the owner ends it',
    () async {
      await control.restart(recoverBoundOnBoot: true);
      final owner = FakeNative(control, engineId: 'engine-a');
      final other = FakeNative(control, engineId: 'engine-b');
      CampaignControlClient clientOf(FakeNative n) =>
          CampaignControlClient(n.invoke, newRequestId: newUuidV4);
      final a = clientOf(owner), b = clientOf(other);
      await a.status();
      await b.status();
      expect((await a.beginBootstrap()).code, 'Granted');
      expect((await a.beginBootstrap()).code, 'Busy');
      expect((await b.beginBootstrap()).code, 'Busy');
      await b.bootstrapActualEnd(); // not the owner: no effect
      expect((await b.beginBootstrap()).code, 'Busy');
      await a.bootstrapActualEnd();
      expect((await b.beginBootstrap()).code, 'Granted');
    },
  );
}
