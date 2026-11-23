import '../support/sharing_fixture.dart';
// F1 product path: the staging entry installs the same canonical protected
// producer as the app before login. Ported from the retired v1
// FakeNative/CampaignSliceWiring/ConsentCatchup harness onto the actual typed
// Kotlin host (AuthProductHostFixture): failures are typed transport errors or
// a lost reply after the actual native commit, never a fabricated grant.
// Run with `flutter test --flavor staging` for the F1/P2-2 cases.
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/staging/staging_auth_service.dart';
import 'package:safetyreport/staging_main.dart' show registerStagingAuthProduct;
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import '../community/auth/auth_fence_fixture.dart';
import '../support/auth_product_host_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (!isStagingBuild) {
    test('production rejects the staging-only auth installer', () {
      expect(() => registerStagingAuthProduct(), throwsStateError);
    });
    return;
  }
  late FenceFixture f;
  late AuthProductHostFixture control;
  // intentNonce -> staged business method, from the actual stageRequest.
  final staged = <String, String>{};
  // Optional per-test transport hook; the default forwards to the real host.
  void Function(String, Map<String, Object?>)? fault;
  Future<Map<String, Object?>> rows() async =>
      ((await control.host.command({'op': 'snapshot'}))['rows'] as Map)
          .cast<String, Object?>();
  late StagingAuthService auth;
  late String dbUuid;
  late CommunityAuthService previous;
  int httpCalls = 0;
  void clearBindings() {
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
  }

  setUp(() async {
    bindSelectedSharingFixture();
    OwnershipBroker.resetEngineForTest();
    clearBindings();
    f = FenceFixture();
    await f.open(seed: false);
    // The store's own genesis D from its creation record (CREATION-SCOPE: D = meta.db_incarnation, written with the
    // creation receipt). FenceFixture.open overwrote meta.db_incarnation with a placeholder ('db-1'); the product's
    // first bind binds native to exactly the record's D, so the test restores it (same as the product-path tests).
    // OWNER's reader and activation port open the store through the app's global sqflite factory.
    databaseFactory = databaseFactoryFfi;
    final identity = await FileCreationIdentityReader(
      logicalStore: f.store.path,
      scopeRoot: f.store.creationScopeRoot,
    ).readCurrent();
    if (identity is CreationIdentityUnreadable) fail('creation record unreadable: ${identity.cause}');
    dbUuid = (identity as CreationIdentityPresent).dbUuid;
    await f.store.setMeta('db_incarnation', dbUuid);
    control = await AuthProductHostFixture.createUnbound();
    staged.clear();
    fault = null;
    control.beforeCall = (method, args) {
      if (method == 'stageRequest') {
        staged[(args['ticket'] as Map)['intentNonce'] as String] =
            (args['command'] as Map)['businessMethod'] as String;
      }
      fault?.call(method, args);
    };
    AuthControlWiring.invoker = control.invoke;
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
  // 원래 순서(아래 정리 → fixture 검증·DB 닫기 → 폴더 삭제)를 지키고, 아래 정리가
  // 던져도 fixture를 닫고 폴더를 지운다.
  tearDown(
    () => closeFenceAfter(() => f, () async {
      clearBindings();
      AuthControlWiring.invoker = null;
      CommunityAuthService.instance = previous;
      auth.state.dispose();
      await control.dispose();
    }),
  );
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
      expect(staged, isEmpty, reason: 'registration issues no native request');
      expect(AuthCommitFenceBindings.productBootstrap, isNotNull);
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
      final left = await rows();
      expect(left['permit'], 0, reason: 'no open or unconfirmed permit');
      expect(left['participant'], 0, reason: 'no live participant');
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
      // No Kakao session is stored: a waiting install leaves the signed-out view
      // (FIRST-RUN-FINDINGS 2). The install itself still waited (asserted below).
      expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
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
      fault = (method, args) => throw PlatformException(
        code: 'Unavailable',
        details: {'code': 'Unavailable', 'accepted': false, 'retryable': true},
      );
      registerStagingAuthProduct(openStore: () async => f.store);
      await auth.load();
      // No Kakao session is stored: a waiting install leaves the signed-out view
      // (FIRST-RUN-FINDINGS 2). The install itself still waited (asserted below).
      expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      expect(await f.fence.readAuthority(), isNull);
      expect(httpCalls, 0);
      fault = null;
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
      // v2 form of the v1 'end -> Busy' uncertainty: the installer's original
      // bootstrap confirmation is committed natively but its reply is lost.
      var lose = true;
      fault = (method, args) {
        final handle = args['handle'];
        if (lose &&
            method == 'executeRequest' &&
            handle is Map &&
            staged[handle['intentNonce']] == 'bootstrapDbVerified') {
          lose = false;
          control.host.dropReply = 'executeRequest';
        }
      };
      registerStagingAuthProduct(openStore: () async => f.store);
      await auth.load();
      // No Kakao session is stored: a waiting install leaves the signed-out view
      // (FIRST-RUN-FINDINGS 2). The install itself still waited (asserted below).
      expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      expect(await f.fence.readAuthority(), isNull);
      expect(lose, isFalse, reason: 'the confirmation reply was really lost');
      // v2 truth of the uncertainty: the original confirmation committed
      // natively (this DB is bound), yet Dart did not adopt an unconfirmed
      // result — startup waits instead of guessing.
      final status = await control.host.command({
        'method': 'status',
        'args': {'protocol': 2},
      });
      expect(status['code'], 'Ready');
      expect(status['boundDbUuid'], dbUuid);
      expect(staged.values, ['beginBootstrap', 'bootstrapDbVerified']);
      expect(httpCalls, 0);
      await auth.load();
      expect(
        AuthCommitFenceBindings.sessionTransitions,
        isA<ControllerSessionTransitions>(),
      );
      expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
      expect(
        staged.values.where((m) => m == 'beginBootstrap'),
        hasLength(1),
        reason: 'the retry re-observes the original result, never re-runs it',
      );
      final done = await rows();
      expect(done['request_head'], 0);
      expect(done['operation_receipt'], 0);
    },
  );
}
