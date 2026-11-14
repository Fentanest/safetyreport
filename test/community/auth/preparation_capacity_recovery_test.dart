import '../../support/sharing_fixture.dart';
// The phone's observed CapacityWait entrance, with real Dart bootstrap/ownership
// and local SQLite. Native transport is injected; no device/server is touched.
import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import '../campaign/control/control_harness.dart';
import '../campaign/control/fake_native.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late CH control;
  late CommunityAuthService auth;
  var blocked = true;
  var denied = 0;
  final storage = FlutterSecureStorage();
  final credential = jsonEncode({
    'user_id': 'A',
    'login_instance': 'A-1',
    'access_token': 'synthetic',
    'refresh_token': 'synthetic-refresh',
    'expires_at': 4102444800,
    'state': 'active',
    'display_name': '합성 계정',
    'connected_at': '2026-10-01T00:00:00Z',
  });
  setUp(() async {
    bindSelectedSharingFixture();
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
    control = await CH.create();
    final native = FakeNative(control);
    blocked = true;
    denied = 0;
    CampaignSliceWiring.invoker = (method, args) async {
      if (method == 'enterOrCoalesceDriver' && blocked) {
        denied++;
        throw PlatformException(code: 'CapacityWait');
      }
      return native.invoke(method, args);
    };
    registerM1fAuthProduct(openStore: () async => f.store);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: credential,
    });
    auth = CommunityAuthService(
      storage: storage,
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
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
  test(
    'CapacityWait preserves preparing/session; later real installation updates observed state without another load',
    () async {
      final connected = Completer<void>();
      void observe() {
        if (auth.state.value.phase == CommunityAccountPhase.connected &&
            !connected.isCompleted) {
          connected.complete();
        }
      }

      auth.state.addListener(observe);
      await auth.load();
      expect(denied, 1);
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      expect(
        await storage.read(key: CommunityAuthService.sessionKey),
        credential,
      );
      blocked = false;
      await AuthProductLifecycle.ensureInstalled();
      // No service.load(), token fetch, timer or user action after the real install.
      await connected.future.timeout(const Duration(seconds: 3));
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect(
        await storage.read(key: CommunityAuthService.sessionKey),
        credential,
      );
      auth.state.removeListener(observe);
    },
  );
  test(
    'single-flight recovery rejects a late result after DB/mode scope invalidation',
    () async {
      void observe() {}
      auth.state.addListener(observe);
      addTearDown(() => auth.state.removeListener(observe));
      await auth.load();
      final actualBootstrap = AuthCommitFenceBindings.productBootstrap!;
      final gate = Completer<void>();
      final entered = Completer<void>();
      var installs = 0;
      blocked = false;
      AuthCommitFenceBindings.productBootstrap = () async {
        installs++;
        entered.complete();
        await gate.future;
        return actualBootstrap();
      };
      final first = auth.load();
      final second = auth.load();
      expect(identical(first, second), isTrue);
      await entered.future;
      auth.invalidatePreparation();
      gate.complete();
      await first;
      expect(installs, 1);
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect(
        await storage.read(key: CommunityAuthService.sessionKey),
        credential,
      );
    },
  );
  test(
    'a real later install and load preserve an interactive browser/candidate flow',
    () async {
      await auth.load();
      auth.state.value = const CommunityAuthState(
        CommunityAccountPhase.awaitingBrowser,
      );
      blocked = false;
      await AuthProductLifecycle.ensureInstalled();
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.awaitingBrowser);
      auth.state.value = const CommunityAuthState(
        CommunityAccountPhase.confirmRequired,
      );
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.confirmRequired);
      expect(
        await storage.read(key: CommunityAuthService.sessionKey),
        credential,
      );
    },
  );
  testWidgets(
    'CapacityWait card offers retry; persistent denial stays preparing, then verified retry connects',
    (tester) async {
      await tester.runAsync(() async {
        final loading = auth.load();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: CommunityAccountCard(service: auth),
              ),
            ),
          ),
        );
        await loading;
      });
      await tester.pump();
      expect(find.text('연결 준비 중'), findsOneWidget);
      expect(find.text('연결됨'), findsNothing);
      expect(find.text('다시 확인'), findsOneWidget);
      await tester.runAsync(() async {
        tester
            .widget<OutlinedButton>(
              find.byKey(const Key('communityPreparationRecheck')),
            )
            .onPressed!();
        await auth.load();
      });
      await tester.pump();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(find.text('연결 준비를 확인하지 못했어요. 다시 확인해 주세요.'), findsOneWidget);
      blocked = false;
      await tester.runAsync(() async {
        tester
            .widget<OutlinedButton>(
              find.byKey(const Key('communityPreparationRecheck')),
            )
            .onPressed!();
        await auth.load();
      });
      await tester.pump();
      expect(find.text('연결됨'), findsOneWidget);
      expect(find.text('다시 확인'), findsNothing);
      expect(
        await tester.runAsync(
          () => storage.read(key: CommunityAuthService.sessionKey),
        ),
        credential,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
