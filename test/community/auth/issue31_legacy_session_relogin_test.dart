// Issue 31 (public repo): same-account official relogin after a password
// change failed in 2.7.5 with the raw text "AuthFenceWait(auth_session_unavailable)".
// Cause (2.7.5): a Kakao sharing session saved by <= 2.6.4 has no
// `login_instance`. The identity gate accepted it, then the account change
// always ran `officialScope`, whose session check requires a login instance.
// This file pins the integration behaviour with the REAL strict session reader
// (CommunityAuthService on the stored JSON), the real assessment, the real
// lifecycle/producer and local SQLite. Synthetic values only.
import 'dart:async';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import '../fake_account.dart';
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

class _PausedConsentHistory extends TestFlutterSecureStoragePlatform {
  _PausedConsentHistory(super.data, this.historyKey);

  final String historyKey;
  final started = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    if (key == historyKey && !started.isCompleted) {
      started.complete();
      await resume.future;
    }
    await super.write(key: key, value: value, options: options);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late CommunityAuthService auth;
  final realKakao = LocalDbService.currentKakaoId;
  final realIdentity = LocalDbService.accountChangeIdentity;

  // Exact shape written by 2.6.4 `_StoredSession.encode` (no login_instance).
  String session({required bool legacy, required bool nearExpiry}) =>
      jsonEncode({
        'v': 1,
        'access_token': 'synthetic',
        'refresh_token': 'synthetic-refresh',
        'expires_at': nearExpiry ? 1795564860 : 4102444800,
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

  Future<void> setUpWith({
    required bool legacy,
    required bool seed,
    bool nearExpiry = false,
    Future<http.Response> Function(http.Request)? authResponse,
  }) async {
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    f = FenceFixture();
    await f.open(seed: seed);
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(f.dir.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: session(
        legacy: legacy,
        nearExpiry: nearExpiry,
      ),
    });
    auth = CommunityAuthService(
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
      now: () =>
          DateTime.fromMillisecondsSinceEpoch(1795564800000, isUtc: true),
      client: MockClient(authResponse ?? (_) async => http.Response('', 204)),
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

  tearDown(() async {
    auth.state.dispose();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    LocalDbService.currentKakaoId = realKakao;
    LocalDbService.accountChangeIdentity = realIdentity;
    await LocalDbService.closeDb();
    await f.close();
  });

  Future<bool> relogin({
    Future<bool> Function()? remoteResetRequired,
    Future<bool> Function()? confirmReset,
  }) => LocalDbService.prepareOfficialAccountChange(
    resetRequired: false,
    targetUsername: 'synthetic-a',
    scopeReader: reader,
    remoteResetRequired: remoteResetRequired,
    confirmReset: confirmReset,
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
  CommunityGate statusGate(
    Future<http.Response> Function(http.Request) respond, {
    String Function()? configStatus,
  }) {
    final gate = CommunityGate(
      auth: auth,
      store: f.store,
      accountClient: CommunityAccountClient(
        supabaseUrl: 'https://proj.supabase.test',
        publishableKey: 'sb_publishable_test',
        client: MockClient(respond),
      ),
      appMode: () => 'standalone',
      configStatus: configStatus,
    );
    addTearDown(gate.dispose);
    return gate;
  }

  test('retirement settles the gate history before personal reassessment', () async {
    await setUpWith(
      legacy: false,
      seed: true,
      nearExpiry: true,
      authResponse: (_) async => http.Response(
        '{"error_code":"refresh_token_not_found"}',
        400,
      ),
    );
    final account = (await auth.sessionFingerprint())!;
    final original = FlutterSecureStoragePlatform.instance;
    final storage = _PausedConsentHistory(
      Map.of(await const FlutterSecureStorage().readAll()),
      ConsentHistory.key(account),
    );
    FlutterSecureStoragePlatform.instance = storage;
    addTearDown(() => FlutterSecureStoragePlatform.instance = original);
    final requests = <String>[];
    final gate = statusGate(
      (request) async {
        requests.add(request.url.path);
        return http.Response('{"protocol":1,"unlinked":false}', 200);
      },
      configStatus: () => 'ok',
    );
    final result = expectLater(
      relogin(remoteResetRequired: () async {
        try {
          return await gate.officialAccountNeedsReset('synthetic-a');
        } on CommunityAccountError {
          final history = await ConsentHistory(f.store).latest(account);
          expect(history?['result'], 'kakao_reauth_required');
          rethrow;
        }
      }),
      completion(isFalse),
    );
    await storage.started.future;
    try {
      expect((await f.fence.readAuthority())!.phase, AuthPhase.reauthRequired);
      expect(await ConsentHistory(f.store).latest(account), isNull);
    } finally {
      storage.resume.complete();
    }
    await result;
    expect(await LocalDbService.dbOwner(), '910001');
    expect(requests, [endsWith('/community-kakao-unlink-check')]);
  });

  for (final nearExpiry in [true, false]) {
    test(
      'retirement during ${nearExpiry ? 'initial token read' : 'status 401'} re-evaluates the personal change',
      () async {
        var refreshes = 0;
        var statuses = 0;
        await setUpWith(
          legacy: false,
          seed: true,
          nearExpiry: nearExpiry,
          authResponse: (request) async {
            expect(request.url.queryParameters['grant_type'], 'refresh_token');
            refreshes++;
            return http.Response(
              '{"error_code":"refresh_token_not_found"}',
              400,
            );
          },
        );
        final gate = statusGate((request) async {
          expect(request.url.path, endsWith('/status'));
          statuses++;
          return http.Response('{"error":"auth_required"}', 401);
        });
        expect(
          (await reader(f.store).assess()).authenticatedScopeMatches,
          isTrue,
        );
        expect(
          await relogin(
            remoteResetRequired: () =>
                gate.officialAccountNeedsReset('synthetic-a'),
          ),
          isFalse,
        );
        expect(refreshes, 1);
        expect(statuses, nearExpiry ? 0 : 1);
        expect(auth.state.value.phase, CommunityAccountPhase.reauthRequired);
        expect(
          (await f.fence.readAuthority())!.phase,
          AuthPhase.reauthRequired,
        );
        expect(await LocalDbService.dbOwner(), '910001');
        expect(
          await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
          isNull,
        );
        final record =
            jsonDecode((await f.store.meta(sharedScopeChangeRecordKey))!)
                as Map;
        expect(record['remote_disposition'], 'pending');
      },
    );
  }

  test(
    'a status 401 retries with a renewed token and still asks before resetting another binding',
    () async {
      var refreshes = 0;
      await setUpWith(
        legacy: false,
        seed: true,
        authResponse: (request) async {
          expect(request.url.queryParameters['grant_type'], 'refresh_token');
          refreshes++;
          return http.Response(
            jsonEncode({
              'access_token': 'renewed',
              'refresh_token': 'renewed-refresh',
              'expires_at': 4102444800,
              'user': {'id': 'A'},
            }),
            200,
          );
        },
      );
      final bearers = <String?>[];
      final gate = statusGate((request) async {
        bearers.add(request.headers['authorization']);
        if (bearers.length == 1) {
          return http.Response('{"error":"auth_required"}', 401);
        }
        return http.Response(
          jsonEncode(
            statusJson()
              ..['official_account'] = {
                'dataset_key': datasetKeyForOfficialId('other-account'),
              },
          ),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      var confirmations = 0;
      await expectLater(
        relogin(
          remoteResetRequired: () =>
              gate.officialAccountNeedsReset('synthetic-a'),
          confirmReset: () async {
            confirmations++;
            return false;
          },
        ),
        throwsA(isA<ForeignDatabaseException>()),
      );
      expect(refreshes, 1);
      expect(bearers, ['Bearer synthetic', 'Bearer renewed']);
      expect(confirmations, 1);
      expect((await f.fence.readAuthority())!.phase, AuthPhase.stable);
      expect(await f.store.meta(sharedScopeChangeRecordKey), isNull);
    },
  );

  test(
    'a failed refresh with a connected session propagates the original auth error',
    () async {
      var refreshes = 0;
      await setUpWith(
        legacy: false,
        seed: true,
        authResponse: (_) async {
          refreshes++;
          return http.Response('', 503);
        },
      );
      final gate = statusGate(
        (_) async => http.Response('{"error":"auth_required"}', 401),
      );
      await expectLater(
        relogin(
          remoteResetRequired: () =>
              gate.officialAccountNeedsReset('synthetic-a'),
        ),
        throwsA(
          isA<CommunityAccountError>().having(
            (error) => error.isAuth,
            'isAuth',
            isTrue,
          ),
        ),
      );
      expect(refreshes, 1);
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect((await f.fence.readAuthority())!.phase, AuthPhase.stable);
      expect(await f.store.meta(sharedScopeChangeRecordKey), isNull);
    },
  );
}
