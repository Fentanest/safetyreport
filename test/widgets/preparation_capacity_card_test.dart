import '../support/sharing_fixture.dart';
// The phone's observed CapacityWait entrance, with real Dart bootstrap/ownership
// and local SQLite. Native transport is injected; no device/server is touched.
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import '../support/auth_product_host_fixture.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import '../community/auth/auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late AuthProductHostFixture control;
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
    await f.store.setMeta('db_incarnation', AuthProductHostFixture.dbUuid);
    await f.store.db.update('auth_authority', {
      'db_incarnation': AuthProductHostFixture.dbUuid,
    }, where: 'id=1');
    control = await AuthProductHostFixture.create();
    blocked = true;
    denied = 0;
    // Typed negative transport error drives presentation only. Native grants
    // after unblocking still come from the actual Kotlin host.
    control.beforeCall = (method, args) {
      if (method == 'status' && blocked) {
        denied++;
        throw PlatformException(
          code: 'CapacityWait',
          details: {
            'code': 'CapacityWait',
            'accepted': false,
            'retryable': true,
          },
        );
      }
    };
    AuthControlWiring.invoker = control.invoke;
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
    AuthControlWiring.invoker = null;
    await control.dispose();
    await f.close();
  });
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
      expect(denied, greaterThan(0));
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
