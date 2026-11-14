import '../support/sharing_fixture.dart';
// F1 product path: the staging entry installs the same canonical protected
// producer as the app before login; native is a reference transport only.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart'
    show ControlError;
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/staging/staging_auth_service.dart';
import 'package:safetyreport/staging_main.dart' show registerStagingAuthProduct;
import '../community/auth/auth_fence_fixture.dart';
import '../community/campaign/control/control_harness.dart';
import '../community/campaign/control/fake_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (!isStagingBuild) {
    test('production rejects the staging-only auth installer', () {
      expect(() => registerStagingAuthProduct(), throwsStateError);
    });
    return;
  }
  late FenceFixture f;
  late CH control;
  late FakeNative native;
  late StagingAuthService auth;
  late CommunityAuthService previous;
  int httpCalls = 0;
  void clearBindings() {
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    ConsentCatchup.authFenceFactory = null;
    ConsentCatchup.authSessionReader = null;
    ConsentCatchup.standaloneAuthEntry = null;
  }

  setUp(() async {
    bindSelectedSharingFixture();
    OwnershipBroker.resetEngineForTest();
    clearBindings();
    f = FenceFixture();
    await f.open(seed: false);
    await f.store.setMeta('db_incarnation', 'dbA');
    control = await CH.create();
    native = FakeNative(control);
    CampaignSliceWiring.invoker = native.invoke;
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    httpCalls = 0;
    auth = StagingAuthService(
      config: CommunityAuthConfig.validate(
        url: 'https://v3-staging.worklazy.net',
        key: 'sb_publishable_test',
      ),
      launcher: (_) async => true,
      client: MockClient((r) async {
        AuthCommitFence.requireOutsideSql();
        httpCalls++;
        if (r.url.path.endsWith('/token')) {
          expect(r.url.queryParameters['grant_type'], 'pkce');
          expect(jsonDecode(r.body)['code_verifier'], isNotEmpty);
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
    previous = CommunityAuthService.instance;
    CommunityAuthService.instance = auth;
  });
  tearDown(() async {
    clearBindings();
    CampaignSliceWiring.invoker = null;
    CommunityAuthService.instance = previous;
    auth.state.dispose();
    await control.dispose();
    await f.close();
  });
  test(
    'F1 staging entry registration is lazy and installs real controller before PKCE confirmation',
    () async {
      var opens = 0;
      registerStagingAuthProduct(
        openStore: () async {
          opens++;
          return f.store;
        },
      );
      expect(opens, 0);
      expect(native.calls, isEmpty);
      expect(ConsentCatchup.authFenceFactory, isNotNull);
      await auth.load();
      expect(
        AuthCommitFenceBindings.sessionTransitions,
        isA<ControllerSessionTransitions>(),
      );
      expect(opens, 1);
      expect(await f.fence.readAuthority(), isNull);
      expect(httpCalls, 0);
      expect(await auth.startLogin(), CommunityStartOutcome.launched);
      expect(
        await auth.handleCallbackLink(
          '${CommunityAuthConfig.redirectUri}?code=synthetic-code',
        ),
        CommunityLinkOutcome.confirmRequired,
      );
      expect(auth.state.value.phase, CommunityAccountPhase.confirmRequired);
      expect(await auth.sessionUserId(), isNull);
      expect(await auth.confirmCandidate(), isTrue);
      expect(await auth.sessionUserId(), 'fixture-owner');
      expect((await f.fence.readAuthority())!.phase, AuthPhase.stable);
      expect((await f.fence.readAuthority())!.ownerId, 'fixture-owner');
      expect(await control.count('permit', where: "state!='closed'"), 0);
      expect(await control.count('participant', where: "state!='ended'"), 0);
    },
  );
  test(
    'F1 failed staging installation completes load and PKCE confirmation retries safely',
    () async {
      var available = false, opens = 0;
      registerStagingAuthProduct(
        openStore: () async {
          opens++;
          return available ? f.store : null;
        },
      );
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      expect(
        await const FlutterSecureStorage().read(
          key: CommunityAuthService.sessionKey,
        ),
        isNull,
      );
      expect(await f.fence.readAuthority(), isNull);
      expect(httpCalls, 0);
      available = true;
      expect(await auth.startLogin(), CommunityStartOutcome.launched);
      expect(
        await auth.handleCallbackLink(
          '${CommunityAuthConfig.redirectUri}?code=synthetic-code',
        ),
        CommunityLinkOutcome.confirmRequired,
      );
      expect(await auth.confirmCandidate(), isTrue);
      expect(opens, greaterThanOrEqualTo(2));
      expect(
        AuthCommitFenceBindings.sessionTransitions,
        isA<ControllerSessionTransitions>(),
      );
      expect(await auth.sessionUserId(), 'fixture-owner');
    },
  );
  test(
    'F1 all staging entries register protection before handing off to app/login',
    () {
      final source = File('lib/staging_main.dart').readAsStringSync();
      expect(source.split('registerStagingAuthProduct();').length - 1, 3);
      expect(
        source.indexOf(
          'registerStagingAuthProduct();',
          source.indexOf('Future<void> main()'),
        ),
        lessThan(source.indexOf('await auth.load()')),
      );
    },
  );
  test(
    'P2-2 native availability failure waits at load then retries real installer',
    () async {
      CampaignSliceWiring.invoker = (_, _) async =>
          throw ControlError('Unavailable');
      registerStagingAuthProduct(openStore: () async => f.store);
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      expect(await f.fence.readAuthority(), isNull);
      expect(httpCalls, 0);
      CampaignSliceWiring.invoker = native.invoke;
      await auth.load();
      expect(
        AuthCommitFenceBindings.sessionTransitions,
        isA<ControllerSessionTransitions>(),
      );
      expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
    },
  );
  test(
    'P2-2 installer cleanup uncertainty keeps owned Pending and startup waits; original cleanup retry succeeds',
    () async {
      var acknowledge = false;
      CampaignSliceWiring.invoker = (method, args) async {
        if (method == 'end' && !acknowledge) {
          return <Object?, Object?>{
            'protocol': 1,
            'code': 'Busy',
            'grant': false,
          };
        }
        return native.invoke(method, args);
      };
      registerStagingAuthProduct(openStore: () async => f.store);
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      expect(await f.fence.readAuthority(), isNull);
      expect(
        await control.count('participant', where: "state!='ended'"),
        greaterThan(0),
      );
      expect(httpCalls, 0);
      acknowledge = true;
      await auth.load();
      expect(
        AuthCommitFenceBindings.sessionTransitions,
        isA<ControllerSessionTransitions>(),
      );
      expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
      expect(await control.count('participant', where: "state!='ended'"), 0);
    },
  );
}
