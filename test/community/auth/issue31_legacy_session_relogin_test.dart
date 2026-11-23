// Issue 31 (public repo): same-account official relogin after a password
// change failed in 2.7.5 with the raw text "AuthFenceWait(auth_session_unavailable)".
// Cause (2.7.5): a Kakao sharing session saved by <= 2.6.4 has no
// `login_instance`. The identity gate accepted it, then the account change
// always ran `officialScope`, whose session check requires a login instance.
// This file pins the integration behaviour with the REAL strict session reader
// (CommunityAuthService on the stored JSON), the real assessment, the real
// lifecycle/producer and local SQLite. Synthetic values only.
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'auth_fence_fixture.dart';

class _Units implements AuthBusinessUnitProvider {
  _Units(this.f);
  final FenceFixture f;
  @override
  Future<T> withUnit<T>(
    String uuid,
    Future<T> Function(AuthExecutionContext) body,
  ) => AuthExecutionContext.run(f.native, body);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late CommunityAuthService auth;
  final realKakao = LocalDbService.currentKakaoId;
  final realIdentity = LocalDbService.accountChangeIdentity;

  // Exact shape written by 2.6.4 `_StoredSession.encode` (no login_instance).
  String session({required bool legacy}) => jsonEncode({
    'v': 1,
    'access_token': 'synthetic',
    'refresh_token': 'synthetic-refresh',
    'expires_at': 4102444800,
    'user_id': 'A',
    if (!legacy) 'login_instance': 'A-1',
    'display_name': 'synthetic',
    'has_email': false,
    'connected_at': '2026-10-01T00:00:00.000Z',
    'state': 'active',
    'kakao_id': '910001',
  });

  SharedScopeReader reader(CommunityStore store) => SharedScopeReader(
    store: store,
    sessions: auth,
    readLocal: LocalDbService.readLocalSharedEvidence,
    readSelection: () async => const SharedSelectionEvidence(
      mayQueryServer: false,
      hadValidConsent: false,
    ),
    readOwnedActivity: () async => SharedOwnedActivity.none,
  );

  Future<void> setUpWith({required bool legacy, required bool seed}) async {
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    f = FenceFixture();
    await f.open(seed: seed);
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(f.dir.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: session(legacy: legacy),
    });
    auth = CommunityAuthService(
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
      client: MockClient((_) async => http.Response('', 204)),
    );
    CommunityAuthService.instance = auth;
    // Direct Kakao owner confirmation (not the sharing session).
    LocalDbService.currentKakaoId = () async => '910001';
    final units = _Units(f);
    AuthCommitFenceBindings.productBootstrap = () async => AuthProductResources(
      store: f.store,
      dbUuid: 'db-1',
      protection: f.protection,
      businessUnits: units,
    );
    await AuthProductLifecycle.ensureInstalled();
    await auth.load();
  }

  // 원래 순서(아래 정리 → fixture 검증·DB 닫기 → 폴더 삭제)를 지키고, 아래 정리가
  // 던져도 fixture를 닫고 폴더를 지운다.
  tearDown(
    () => closeFenceAfter(() => f, () async {
      auth.state.dispose();
      AuthCommitFenceBindings.productBootstrap = null;
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      LocalDbService.currentKakaoId = realKakao;
      LocalDbService.accountChangeIdentity = realIdentity;
      await LocalDbService.closeDb();
    }),
  );

  Future<bool> relogin() => LocalDbService.prepareOfficialAccountChange(
    resetRequired: false,
    targetUsername: 'synthetic-a',
    scopeReader: reader,
    scopeRoot: '${f.dir.path}/community.db.scope',
  );

  for (final seed in [false, true]) {
    test(
      'legacy (2.6.4) sharing session, authority ${seed ? 'stable' : 'absent'}: '
      'same-account relogin completes as a personal change',
      () async {
        await setUpWith(legacy: true, seed: seed);
        final inspected = await auth.inspectSharedSessionStrict();
        expect(inspected.kind, SharedSessionKind.legacy);
        final assessed = await reader(f.store).assess();
        expect(assessed.authenticatedScopeMatches, isFalse);
        final stamp = (await f.fence.readAuthority())?.stamp;

        expect(await relogin(), isFalse);

        expect(
          await LocalDbService.getMeta(LocalDbService.kakaoMemberMetaKey),
          '910001',
        );
        expect(
          await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
          isNull,
        );
        // officialScope (the 2.7.5 failure point) was not entered: no
        // protected transition ran. A stable authority the legacy session can
        // not prove is closed by the local revocation (D213), never kept
        // stable for a session without a login instance.
        expect(f.protection.enters, 0);
        final after = await f.fence.readAuthority();
        if (seed) {
          expect(after!.phase, AuthPhase.reauthRequired);
          expect(after.ownerId, 'A');
        } else {
          expect(after?.stamp, stamp);
        }
        // Repeated relogin also completes (not a one-off pass).
        expect(await relogin(), isFalse);
      },
    );
  }

  test(
    'control: usable session bound to the stable authority still runs officialScope',
    () async {
      await setUpWith(legacy: false, seed: true);
      final assessed = await reader(f.store).assess();
      expect(assessed.authenticatedScopeMatches, isTrue);
      final before = (await f.fence.readAuthority())!;
      expect(await relogin(), isFalse);
      final after = (await f.fence.readAuthority())!;
      expect(after.phase, AuthPhase.stable);
      expect(after.generation, greaterThan(before.generation));
      expect(f.protection.enters, greaterThan(0));
    },
  );
}
