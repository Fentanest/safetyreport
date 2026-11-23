import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import '../../support/auth_product_host_fixture.dart';
import '../../community/auth/auth_fence_fixture.dart';
import '../../support/fixture_first_bind.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'bootstrap loser observes Ready after cancelling its rejected original intent',
    () async {
      OwnershipBroker.resetEngineForTest();
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: jsonEncode({
          'user_id': 'A',
          'login_instance': 'A-1',
          'access_token': 'synthetic',
          'refresh_token': 'synthetic',
          'expires_at': 4102444800,
          'state': 'active',
          'display_name': 'fixture',
          'connected_at': '2026-10-01T00:00:00Z',
        }),
      });
      final f = FenceFixture();
      await f.open();
      await f.store.setMeta('db_incarnation', AuthProductHostFixture.dbUuid);
      await f.store.db.update('auth_authority', {
        'db_incarnation': AuthProductHostFixture.dbUuid,
      }, where: 'id=1');
      final host = await AuthProductHostFixture.createUnbound();
      final a =
          ((await host.host.command({'op': 'currentSession'}))['currentSession']
              as Map)['sessionId'];
      final held = Completer<void>(), resume = Completer<void>();
      var statusCalls = 0;
      AuthControlSharing.bind(
        service: Object(),
        mayQueryServer: () async => true,
        isSharingActive: () async => true,
      );
      AuthControlWiring.invoker = (method, args) async {
        await host.host.command({'op': 'use_session', 'sessionId': a});
        final reply = await host.host.invoke(method, args);
        if (method == 'status' && ++statusCalls == 2) {
          held.complete();
          await resume.future;
        }
        return reply;
      };
      registerM1fAuthProduct(openStore: () async => f.store);
      final auth = CommunityAuthService(
        config: CommunityAuthConfig.validate(
          url: 'https://proj.supabase.test',
          key: 'sb_publishable_test',
        ),
      );
      try {
        final loading = auth.load();
        await held.future.timeout(const Duration(seconds: 20));
        final b =
            ((await host.host.command({
                  'op': 'new_session',
                  'kind': 'engine',
                }))['currentSession']
                as Map)['sessionId'];
        final clientB = CampaignControlClient(
          (m, args) async {
            await host.host.command({'op': 'use_session', 'sessionId': b});
            return host.host.invoke(m, args);
          },
          broker: OwnershipBroker(),
          newRequestId: controlV2NewNonce,
        );
        final boot = await AuthControlBootstrap(
          firstBind: FixtureFirstBind(),
          client: clientB,
          newId: controlV2NewNonce,
          bootstrapDb: () async => (await f.store.meta('db_incarnation'))!,
        ).run(endCapabilityOnFailure: true);
        expect(boot.status, ControlBootstrapStatus.ran);
        resume.complete();
        await loading;
        final phases = [auth.state.value.phase.name];
        for (var i = 0; i < 2; i++) {
          await auth.load();
          phases.add(auth.state.value.phase.name);
        }
        await host.host.command({'op': 'use_session', 'sessionId': a});
        final snapshot = await host.host.command({'op': 'snapshot'});
        expect((snapshot['rows'] as Map)['request_head'], 0);
        expect(phases, everyElement('connected'));
        expect(OwnershipBroker.engine.bootstrapCleanupPending, false);
        expect(OwnershipBroker.engine.controlTransport().pendingCount, 0);
      } finally {
        if (!resume.isCompleted) resume.complete();
        auth.invalidatePreparation();
        auth.state.dispose();
        AuthControlWiring.invoker = null;
        AuthControlSharing.unbind();
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
        AuthCommitFenceBindings.productBootstrap = null;
        await host.dispose();
        await f.close();
      }
    },
  );
  test(
    'local DB mismatch remains the primary cause when cleanup also fails',
    () async {
      OwnershipBroker.resetEngineForTest();
      AuthCommitFenceBindings.sessionTransitions = null;
      // The product's creation reader opens the store file through the global factory (the plugin's on a phone).
      databaseFactory = databaseFactoryFfi;
      final f = FenceFixture();
      await f.open();
      // The product's first bind binds native to the store's genesis D from its creation record (CREATION-SCOPE:
      // D = meta.db_incarnation); FenceFixture.open wrote a placeholder, so restore the genesis D here.
      final genesisD = (await FileCreationIdentityReader(
        logicalStore: f.store.path,
        scopeRoot: f.store.creationScopeRoot,
      ).readCurrent() as CreationIdentityPresent).dbUuid;
      await f.store.setMeta('db_incarnation', genesisD);
      await f.store.db.update('auth_authority', {
        'db_incarnation': genesisD,
      }, where: 'id=1');
      final host = await AuthProductHostFixture.createUnbound();
      AuthControlSharing.bind(
        service: Object(),
        mayQueryServer: () async => true,
        isSharingActive: () async => true,
      );
      AuthControlWiring.invoker = host.invoke;
      registerM1fAuthProduct(openStore: () async => f.store);
      try {
        await AuthCommitFenceBindings.productBootstrap!();
        await f.store.setMeta('db_incarnation', 'other-local-uuid');
        OwnershipBroker.resetEngineForTest();
        registerM1fAuthProduct(openStore: () async => f.store);
        Object? rejected;
        try {
          await AuthCommitFenceBindings.productBootstrap!();
        } catch (error) {
          rejected = error;
        }
        expect(
          rejected,
          isA<AuthControlInstallationWait>().having(
            (e) => e.code,
            'primary fence error',
            'db_unverified',
          ),
        );
        final chain = <Object>[];
        void inspect(Object? error) {
          if (error == null || chain.contains(error)) return;
          chain.add(error);
          if (error is UnitCleanupPending) {
            inspect(error.primaryCause);
            inspect(error.cause);
          }
          if (error is AuthControlInstallationWait) inspect(error.cause);
          if (error is AuthDbObservedMismatch) {
            inspect(error.notificationFailure);
          }
        }

        inspect(rejected);
        expect(chain.whereType<UnitCleanupPending>(), isNotEmpty);
        expect(
          chain.whereType<AuthDbObservedMismatch>().single.notificationFailure,
          isNotNull,
        );
        expect(await f.store.meta('db_incarnation'), 'other-local-uuid');
        expect(OwnershipBroker.engine.pendingCleanups, isNotEmpty);
      } finally {
        AuthControlWiring.invoker = null;
        AuthControlSharing.unbind();
        AuthCommitFenceBindings.productBootstrap = null;
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
        await host.dispose();
        await f.close();
      }
    },
  );
}
