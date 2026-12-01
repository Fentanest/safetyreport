// 계정 변경이 낡은 공유 잔재를 plain local로 덮지 않는지 검증한다 (D213 재작성 뒤).
//
// - legacy 세션 + stable auth row: 판정이 inconsistent로 닫아 로컬 변경을
//   거절한다(무시하고 덮지 않는다).
// - 보안 저장소 읽기 실패(strict 판독 throw): unavailable으로 닫아 거절한다.
// - no-reset + 잔재 없음: revocation fence 확인 뒤 로컬로 완결한다. auth 표는
//   만들지 않고, 공유 변경 기록만 not_applicable로 남긴다.
// - 판정기 미주입: fail-closed 거절(옛 nullable 경로로 떨어지지 않는다).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' show AuthFenceWait;
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/campaign/control/legacy_owner_scope.dart';
import 'package:safetyreport/community/campaign/control/legacy_producer_inventory.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_account_change_display.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/scope_reader_fake.dart';
import '../community/fake_account.dart' show statusJson;

class _RejectPhoneWrite extends InMemorySharedPreferencesStore {
  _RejectPhoneWrite(super.data) : super.withData();

  @override
  Future<bool> setValue(String type, String key, Object value) {
    if (key == 'flutter.${AppPrefsKeys.standalonePhoneNumber}') {
      return Future.value(false);
    }
    return super.setValue(type, key, value);
  }
}

/// 이 파일 안의 직접 HTTP는 전부 막는다. 206 요청 0의 guard.
class _DenyHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw const SocketException('blocked: no scope guard network');
}

class _LegacySessionFixture extends CommunityAuthService {
  _LegacySessionFixture(this.inspection, CommunityAuthConfig config)
    : super(config: config);

  final SharedSessionInspection inspection;

  @override
  Future<SharedSessionInspection> inspectSharedSessionStrict() async =>
      inspection;
}

class _DisplayWriteFailure extends TestFlutterSecureStoragePlatform {
  _DisplayWriteFailure() : super({});

  int displayWrites = 0;

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) {
    if (key == 'official_account_change_display_v1') {
      displayWrites++;
      throw PlatformException(code: 'fixture_display_write_failed');
    }
    return super.write(key: key, value: value, options: options);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  final realKakao = LocalDbService.currentKakaoId;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_scope_guard_test_');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    HttpOverrides.global = _DenyHttp();
    LocalDbService.currentKakaoId = () async => '910001';
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    final community = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    try {
      await community.db.execute('DROP TABLE IF EXISTS auth_authority');
      await community.db.delete(
        'meta',
        where: 'key = ?',
        whereArgs: const ['db_incarnation'],
      );
      await community.db.delete(
        'meta',
        where: 'key = ?',
        whereArgs: const [sharedScopeChangeRecordKey],
      );
    } finally {
      await CommunityStore.closeForTest(community.path);
    }
  });

  tearDown(() async {
    FlutterSecureStorage.setMockInitialValues({});
    LocalDbService.accountChangeHeartbeatInterval = const Duration(minutes: 1);
    LocalDbService.currentKakaoId = realKakao;
    await LocalDbService.closeDb();
  });

  tearDownAll(() async {
    HttpOverrides.global = null;
    dir.deleteSync(recursive: true);
  });

  Future<void> writeStableAuthRow({CommunityStore? store}) async {
    final community = store ?? await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    try {
      await community.db.execute('''CREATE TABLE IF NOT EXISTS auth_authority(
        id INTEGER PRIMARY KEY CHECK(id=1),format_version INTEGER NOT NULL,
        db_incarnation TEXT NOT NULL,auth_generation INTEGER NOT NULL,
        phase TEXT NOT NULL,owner_id TEXT,login_instance TEXT,
        pending_op_id TEXT,transition_kind TEXT,target_descriptor TEXT,
        last_completed_op_id TEXT,last_completed_descriptor TEXT,
        last_completed_generation INTEGER,last_completed_phase TEXT)''');
      await community.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': 'test-incarnation',
        'auth_generation': 5,
        'phase': 'stable',
        'owner_id': 'legacy-owner',
        'login_instance': 'legacy-instance',
        'pending_op_id': null,
        'transition_kind': null,
        'target_descriptor': null,
        'last_completed_op_id': null,
        'last_completed_descriptor': null,
        'last_completed_generation': null,
        'last_completed_phase': null,
      });
      await community.setMeta('db_incarnation', 'test-incarnation');
    } finally {
      if (store == null) await CommunityStore.closeForTest(community.path);
    }
  }

  Future<bool> tryChange({
    SharedScopeReader Function(CommunityStore store)? scopeReader,
  }) async {
    try {
      await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        resetRequired: false,
        targetUsername: 'account-local',
        scopeReader: scopeReader,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  test('판정기 없이 부르면 fail-closed로 거절한다', () async {
    await expectLater(
      LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        resetRequired: false,
        targetUsername: 'account-local',
      ),
      throwsA(
        isA<ForeignDatabaseException>().having(
          (e) => e.toString(),
          'message',
          contains('공유 상태'),
        ),
      ),
    );
    expect(await LocalDbService.dbOwner(), isNull);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('legacy 세션 + stable auth row를 무시하고 덮지 않는다', () async {
    await writeStableAuthRow();
    final sessions = FakeStrictSessionReader()
      ..inspection = legacyInspection(
        sourceStamp: 'legacy-stamp-1',
        ownerId: 'legacy-user',
        loginInstance: 'legacy-instance',
      );
    // 세션 주인(legacy-user)과 안정 권한 주인(legacy-owner)이 달라
    // inconsistent로 닫힌다. 로컬 변경은 나가지 않는다.
    final completed = await tryChange(
      scopeReader: fakeScopeReader(sessions: sessions),
    );
    expect(
      completed && await LocalDbService.dbOwner() == '910001',
      isFalse,
      reason: '옛 공유 잔재를 무시한 로컬 변경 금지',
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('보안 저장소 읽기 실패를 세션 없음으로 취급하지 않는다', () async {
    final sessions = FakeStrictSessionReader()..throwOnRead = true;
    final completed = await tryChange(
      scopeReader: fakeScopeReader(sessions: sessions),
    );
    expect(
      completed && await LocalDbService.dbOwner() == '910001',
      isFalse,
      reason: '읽기 실패는 대기로 처리하고 로컬로 진행하지 않는다',
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('no-reset 로컬 변경은 공유 인증 표를 만들지 않는다', () async {
    final completed = await tryChange(scopeReader: fakeScopeReader());
    expect(completed, isTrue);
    expect(await LocalDbService.dbOwner(), '910001');
    final community = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    try {
      final tables = await community.db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='auth_authority'",
      );
      expect(tables, isEmpty, reason: '로컬 경로는 auth row를 만들지 않는다');
      final record = await community.meta(sharedScopeChangeRecordKey);
      expect(record, isNotNull, reason: 'revocation 확인 기록은 남긴다');
    } finally {
      await CommunityStore.closeForTest(community.path);
    }
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('confirmed actual change records its previous ID only in the linked phone display', () async {
    const old = 'fixture-previous+account';
    const displayKey = 'official_account_change_display_v1';
    Future<bool> change(bool confirmed) => LocalDbService.prepareOfficialAccountChange(
      scopeRoot: '${dir.path}/scope', resetRequired: true,
      targetUsername: 'fixture-current', previousUsername: old,
      scopeReader: fakeScopeReader(), confirmReset: () async => confirmed,
    );
    await expectLater(change(false), throwsA(isA<ForeignDatabaseException>()));
    expect(await const FlutterSecureStorage().read(key: displayKey), isNull);

    final stop = StateError('fixture stopped after the shared fence');
    AccountChangeGuard.afterFenceForTest = (step, _) async {
      if (step == 'local_official_scope_fence') throw stop;
    };
    addTearDown(() => AccountChangeGuard.afterFenceForTest = null);
    await expectLater(change(true), throwsA(same(stop)));
    final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    addTearDown(() => CommunityStore.closeForTest(store.path));
    final fence = (await store.meta(sharedScopeChangeRecordKey))!;
    final id = (jsonDecode(fence) as Map)['change_id'] as String;
    expect(await OfficialAccountChangeDisplay.readPrevious(id), old);
    expect(fence, isNot(contains(old)));
    expect(await store.meta(displayKey), isNull);
  });

  test('display write failure still reaches the actual change fence', () async {
    final originalPlatform = FlutterSecureStoragePlatform.instance;
    final unavailableDisplay = _DisplayWriteFailure();
    FlutterSecureStoragePlatform.instance = unavailableDisplay;
    addTearDown(
      () => FlutterSecureStoragePlatform.instance = originalPlatform,
    );
    final stop = StateError('fixture stopped after the shared fence');
    AccountChangeGuard.afterFenceForTest = (step, _) async {
      if (step == 'local_official_scope_fence') throw stop;
    };
    addTearDown(() => AccountChangeGuard.afterFenceForTest = null);

    await expectLater(
      LocalDbService.prepareOfficialAccountChange(
        scopeRoot: '${dir.path}/scope',
        resetRequired: true,
        targetUsername: 'fixture-current',
        previousUsername: 'fixture-previous',
        scopeReader: fakeScopeReader(),
        confirmReset: () async => true,
      ),
      throwsA(same(stop)),
    );
    expect(unavailableDisplay.displayWrites, 1);
    final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    addTearDown(() => CommunityStore.closeForTest(store.path));
    final fence = (await store.meta(sharedScopeChangeRecordKey))!;
    final id = (jsonDecode(fence) as Map)['change_id'] as String;
    expect(await OfficialAccountChangeDisplay.readPrevious(id), isNull);
  });

  test('no-reset 기록의 원격 처분은 not_applicable이다', () async {
    final completed = await tryChange(scopeReader: fakeScopeReader());
    expect(completed, isTrue);
    final community = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    try {
      final record = await community.meta(sharedScopeChangeRecordKey);
      expect(record, isNotNull);
      expect(record, contains('"remote_disposition":"not_applicable"'));
    } finally {
      await CommunityStore.closeForTest(community.path);
    }
  }, timeout: const Timeout(Duration(seconds: 60)));
  test(
    'same configured account preserves shared state and all 2625 reports',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'account-local',
        'native_config_generation': 7,
      });
      final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
      addTearDown(() => CommunityStore.closeForTest(store.path));
      final provider = ReportProvider();
      addTearDown(provider.dispose);
      SharingScope.install(
        SharingStatusService(
          serverCheck: () async => throw StateError('Unexpected remote check'),
        ),
      );
      addTearDown(SharingScope.resetForTest);

      await provider.init();
      await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
      await LocalDbService.setMeta(LocalDbService.officialRestartKey, 'true');
      final db = await LocalDbService.db;
      final batch = db.batch();
      for (var i = 0; i < 2625; i++) {
        batch.insert('reports', {'ID': 'fixture-$i', '신고내용': '시험 자료 $i'});
      }
      await batch.commit(noResult: true);
      final reports = await db.query('reports', orderBy: 'ID');
      final fields = {
        'contributor_fingerprint': 'a' * 32,
        'dataset_key': 'b' * 64,
        'connection_id': newUuidV4(),
        'consent_grant_id': newUuidV4(),
        'writer_epoch': 1,
      };
      await store.setContext(fields);
      await store.setMeta('work_generation', '5');
      await SyncOperationAdmission.runAccountChange(
        (guard) => guard.write('fixture', guard.deactivate),
        null,
        openStore: () async => store,
        refreshScope: () async {},
        checkMemory: () {},
      );
      await store.setContext(fields);
      await store.setMeta('access_denial_revision_v1', '9');
      await store.setMeta('access_explicit_denial_v1', 'reauth_required');
      final before = await store.db.query('meta', orderBy: 'key');
      final context = await store.context();
      final receipt = before.singleWhere(
        (r) =>
            (r['key'] as String).startsWith('official_account_change_receipt:'),
      );
      final classified = classifyLegacyProducerRows(
        meta: {receipt['key'] as String: receipt['value']},
        knownMeta: (_) => false,
        leases: const [],
        collectedSql: const {},
        failedCollectedReads: const {},
        knownLease: (_) => false,
      );
      expect(classified.writers.receipt, RecoveryIntakeReadStatus.present);
      expect(context?['state'], 'active');

      await provider.prepareStandaloneAccount('  ACCOUNT-LOCAL  ');

      expect(await store.db.query('meta', orderBy: 'key'), before);
      expect(await store.context(), context);
      expect(await store.db.query('leases'), isEmpty);
      expect(
        await LocalDbService.getMeta(LocalDbService.officialRestartKey),
        'true',
      );
      expect(await LocalDbService.dbOwner(), '910001');
      expect(
        await (await LocalDbService.db).query('reports', orderBy: 'ID'),
        reports,
      );
    },
  );

  group('authenticated same account settings save', () {
    const account = 'same-account';
    const member = '910001';
    const owner = '550e8400-e29b-41d4-a716-446655440000';
    const epoch = 'official-session';
    late ReportProvider provider;
    late CommunityStore store;
    late CommunityGate gate;
    late SharedPreferences prefs;
    final config = CommunityAuthConfig.validate(url: 'https://fixture.example', key: 'fixture');

    Future<void> open({bool knownAccount = true, bool legacySession = true,
        bool pendingScopes = true, Future<void> Function()? onPersonalReauthenticated}) async {
      final oldAuth = CommunityAuthService.instance;
      addTearDown(() => CommunityAuthService.instance = oldAuth);
      final dataset = datasetKeyForOfficialId(account);
      final namespace = projectNamespace(config.supabaseUrl);
      final fingerprint = normalContributor(owner);
      void installSession(bool legacy) {
        CommunityAuthService.instance = _LegacySessionFixture(
          SharedSessionInspection(
            kind: legacy ? SharedSessionKind.legacy : SharedSessionKind.absent,
            sourceStamp: legacy ? 'legacy-session' : 'no-session',
            ownerId: legacy ? owner : null,
            kakaoMemberId: legacy ? member : null,
            projectNamespace: legacy ? namespace : null,
            history: [
              SharedHistoryEvidence(
                accountFingerprint: fingerprint, localMemberId: member,
                datasetKey: dataset, grantId: 'fixture-grant',
              ),
            ],
          ), config,
        );
      }
      installSession(true);
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        if (knownAccount) AppPrefsKeys.standaloneUsername: account,
        AppPrefsKeys.officialSessionEpoch: epoch,
        AppPrefsKeys.sharingSelected: true,
        'native_config_generation': 7,
        accessRevisionKey: '10',
        processingIdentityKey: '{"fixture":"retained"}',
        'community_gate_cache_v1': '{"state":"reauth_required","verified_at":1}',
      });
      FlutterSecureStorage.setMockInitialValues({
        StandaloneAuthService.sessionStorageKey: const OfficialSession(
          token: 'fixture-official', username: account, epoch: epoch,
          cookies: {'JSESSIONID': 'session'},
        ).encode(),
      });
      prefs = await SharedPreferences.getInstance();
      SharingScope.install(SharingStatusService(
        serverCheck: () async => fail('unexpected sharing status check'),
      ));
      addTearDown(SharingScope.resetForTest);
      provider = ReportProvider();
      addTearDown(provider.dispose);
      await provider.init();
      await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, member);
      await (await LocalDbService.db).insert(
        'reports', {'ID': 'retained', '신고내용': '개인 자료 보존'},
      );
      store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
      await store.db.delete('meta', where: "key LIKE 'official_account_change_receipt:%'");
      await store.setMeta('access_denial_revision_v1', '8');
      await store.setMeta('sharing_capture_origin_v1', '{"fixture":"retained"}');
      addTearDown(() => CommunityStore.closeForTest(store.path));
      final epochs = pendingScopes ? [314, 315] : [315];
      for (final writerEpoch in epochs) {
        await store.setContext({
          'contributor_fingerprint': fingerprint, 'dataset_key': dataset,
          'connection_id': 'fixture-connection', 'consent_grant_id': 'fixture-grant',
          'writer_epoch': writerEpoch,
        });
        if (pendingScopes) {
          await LocalDbService.prepareOfficialAccountChange(
            scopeRoot: '${dir.path}/scope', resetRequired: false, targetUsername: account,
            scopeReader: (store) => CommunityWiring.sharedScopeReaderFor(
              store, readLocal: LocalDbService.readLocalSharedEvidence,
            ),
          );
        }
      }
      await store.deactivateContext('gate:writer_superseded');
      installSession(legacySession);
      gate = CommunityGate(
        auth: CommunityAuthService.instance,
        store: store,
        configStatus: () => 'ok',
        appMode: () => provider.appMode.name,
        officialAccountId: () async => provider.standaloneUsername,
        datasetGeneration: () => provider.accountConfigEpoch,
      );
      provider.officialAccountNeedsReset = (_) async => fail('unexpected reset query');
      provider.readOfficialAccountNeedsReset = (_) async => fail('unexpected read-only reset query');
      provider.releaseOfficialAccount = ({guard}) async => fail('unexpected release');
      void listener() => gate.onAppModeChanged(
        reauthenticatedGeneration: provider.reauthenticatedAccountEpoch,
        onPersonalReauthenticated: onPersonalReauthenticated,
      );
      provider.addListener(listener);
      addTearDown(() {
        provider.removeListener(listener);
        gate.dispose();
      });
    }

    Future<void> activateSharingSession() async {
      const tag = 'a93e277c-3385-49d4-9f87-d6ea5dae22b8';
      await writeStableAuthRow(store: store);
      await store.db.update('auth_authority', {'owner_id': owner, 'login_instance': tag});
      await store.db.update('context', {'state': 'active', 'inactive_reason': null});
      CommunityAuthService.instance = _LegacySessionFixture(
        SharedSessionInspection(
          kind: SharedSessionKind.usable, sourceStamp: 'active-session',
          ownerId: owner, loginInstance: tag, kakaoMemberId: member,
          projectNamespace: projectNamespace(config.supabaseUrl),
        ), config,
      );
    }

    Future<List<Object?>> snapshot() async => [
      await store.db.query('meta', orderBy: 'key'),
      await store.context(),
      await (await LocalDbService.db).query('reports'),
      prefs.getString(accessRevisionKey),
      prefs.getString(processingIdentityKey),
      prefs.getString('community_gate_cache_v1'),
    ];

    Future<void> save({String username = account, Future<bool> Function()? confirm}) =>
        provider.setStandaloneConfig(username, phoneNumber: '010-0000-0000',
            confirmAccountReset: confirm);

    for (final legacy in [true, false]) {
      test('repeated settings login keeps two retained scopes and receipts (legacy=$legacy)', () async {
        await open(legacySession: legacy);
        final before = await snapshot();
        final originalFence = jsonDecode((await store.meta(sharedScopeChangeRecordKey))!) as Map;
        expect(originalFence['remote_scopes'], hasLength(2));
        expect(await store.db.query('meta', where: "key LIKE 'official_account_change_receipt:%'"), hasLength(2));
        expect(await store.meta('access_denial_revision_v1'), '10');
        for (final revision in [8, 9]) {
          await save(username: '  SAME-ACCOUNT  ');
          await gate.idleForTest();
          await gate.refreshPersonal();
          await gate.persistForBackground();
          expect(await snapshot(), before);
          expect(prefs.getInt('native_config_generation'), revision);
          expect(prefs.getString(AppPrefsKeys.standalonePhoneNumber), '01000000000');
          expect(provider.standaloneUsername, account);
          expect(provider.reauthenticatedAccountEpoch, provider.accountConfigEpoch);
          expect(await SharingWorkAdmission.read(store, foreground: true), isNull);
        }
      });
    }

    test('same normalized ID accepts the newly authenticated spelling', () async {
      await open();
      const authenticatedId = 'SAME-ACCOUNT';
      await const FlutterSecureStorage().write(
        key: StandaloneAuthService.sessionStorageKey,
        value: const OfficialSession(
          token: 'new-login', username: authenticatedId, epoch: epoch,
          cookies: {'JSESSIONID': 'session'},
        ).encode(),
      );
      final before = await snapshot();
      await save(username: authenticatedId);
      expect(await snapshot(), before);
      expect(provider.standaloneUsername, authenticatedId);
      expect((await StandaloneAuthService.storedSession())?.username, authenticatedId);
    });

    test('same settings login without retained scopes writes no fence or receipt', () async {
      await open(pendingScopes: false);
      final before = await snapshot();
      await save();
      expect(await snapshot(), before);
      expect(await store.meta(sharedScopeChangeRecordKey), isNull);
      expect(await store.db.query('meta', where: "key LIKE 'official_account_change_receipt:%'"), isEmpty);
      expect(prefs.getInt('native_config_generation'), 8);
    });

    test('missing previous official ID and retained sharing state hold before writing', () async {
      await open(knownAccount: false);
      await activateSharingSession();
      final before = await snapshot();
      await expectLater(save(), throwsA(isA<AccountChangeFailure>()));
      expect(await snapshot(), before);
      expect(prefs.getInt('native_config_generation'), 7);
      expect(prefs.getString(AppPrefsKeys.standaloneUsername), isNull);
    });

    test('current tagged session uses only the read-only remote check for the same account', () async {
      await open();
      await activateSharingSession();
      final before = await snapshot();
      var checks = 0;
      provider.readOfficialAccountNeedsReset = (id) async {
        expect(id, account);
        if (++checks == 1) throw StateError('status unavailable');
        return false;
      };
      await expectLater(save(), throwsStateError);
      expect(await snapshot(), before);
      expect(prefs.getInt('native_config_generation'), 7);
      await save();
      await gate.persistForBackground();
      expect(checks, 2);
      expect(await snapshot(), before);
      expect(prefs.getInt('native_config_generation'), 8);
    });

    test('same account gate pass restarts personal background work', () async {
      final restarted = Completer<void>();
      await open(onPersonalReauthenticated: () async {
        await provider.onPersonalGatePassed();
        restarted.complete();
      });
      var sharingChecks = 0;
      SharingScope.install(SharingStatusService(
        serverCheck: () async {
          sharingChecks++;
          return SharingServerDecision.denied;
        },
      ));
      DbOptimize.resetForTest();
      addTearDown(DbOptimize.resetForTest);
      final originalSchedule = ReportProvider.scheduleLoginCheckHook;
      final originalDrain = ReportProvider.drainAndRefreshHook;
      addTearDown(() {
        ReportProvider.scheduleLoginCheckHook = originalSchedule;
        ReportProvider.drainAndRefreshHook = originalDrain;
      });
      var schedules = 0;
      var drains = 0;
      var optimizationChecks = 0;
      final firstOptimize = Completer<void>();
      final nextOptimize = Completer<void>();
      ReportProvider.scheduleLoginCheckHook = () async { schedules++; };
      ReportProvider.drainAndRefreshHook = (_) async { drains++; };
      DbOptimize.startAllowed = () {
        if (++optimizationChecks == 1) firstOptimize.complete();
        if (optimizationChecks == 2) nextOptimize.complete();
        return false;
      };
      await provider.onPersonalGatePassed();
      await firstOptimize.future.timeout(const Duration(seconds: 5));
      expect((schedules, drains), (1, 1));

      final before = await snapshot();
      await save();
      await restarted.future.timeout(const Duration(seconds: 5));
      expect((schedules, drains), (2, 2));
      await nextOptimize.future.timeout(const Duration(seconds: 5));
      await gate.persistForBackground();
      expect(optimizationChecks, 2);
      expect(sharingChecks, 0);
      expect(await snapshot(), before);
      expect(await SharingWorkAdmission.read(store, foreground: true), isNull);
    });

    test('a failed phone save leaves the native configuration generation unchanged', () async {
      await open();
      final previous = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance =
          _RejectPhoneWrite(await previous.getAll());
      addTearDown(() => SharedPreferencesStorePlatform.instance = previous);

      final before = await snapshot();
      await expectLater(save(), throwsA(isA<AccountChangeFailure>()));
      await prefs.reload();
      expect(prefs.getInt('native_config_generation'), 7);
      expect(prefs.getString(AppPrefsKeys.standalonePhoneNumber), isNull);
      expect(provider.reauthenticatedAccountEpoch, isNull);
      expect(await StandaloneAuthService.readSameAccountSaveReceipt(), isNull);
      expect(await snapshot(), before);
    });

    test('settings remain untouched when the final account guard fails', () async {
      await open();
      final before = await snapshot();
      final oldPhone = provider.standalonePhoneNumber;
      var finalGuardReached = false;
      AccountChangeGuard.afterFenceForTest = (step, guard) async {
        if (step != 'same_official_account') return;
        finalGuardReached = true;
        StandaloneAuthService.invalidateOperations();
        // This is the real guard check after the scope transaction closes.
        await guard.check();
      };
      addTearDown(() => AccountChangeGuard.afterFenceForTest = null);
      await expectLater(save(), throwsA(isA<AccountChangeFailure>()));
      expect(finalGuardReached, isTrue);
      expect(await snapshot(), before);
      expect(prefs.getInt('native_config_generation'), 7);
      expect(prefs.getString(AppPrefsKeys.standalonePhoneNumber), isNull);
      expect(provider.standalonePhoneNumber, oldPhone);
      expect(provider.accountConfigEpoch, 0);
      expect(provider.reauthenticatedAccountEpoch, isNull);
    });

    for (final scenario in ['outage', 'release required', 'authentication rejected', 'expired bearer']) {
      test('read-only live binding check preserves evidence for $scenario', () async {
        await open();
        await activateSharingSession();
        final now = DateTime.utc(2026, 11, 29);
        const bearer = 'fixture-current-bearer';
        final storage = const FlutterSecureStorage();
        await storage.write(
          key: CommunityAuthService.sessionKey,
          value: jsonEncode({
            'state': 'active', 'user_id': owner, 'kakao_id': member,
            'access_token': bearer, 'refresh_token': 'fixture-not-rotated',
            'expires_at': now.millisecondsSinceEpoch ~/ 1000 +
                (scenario == 'expired bearer' ? -1 : 10),
          }),
        );
        await storage.write(
          key: CommunityGate.connectionStorageKey,
          value: jsonEncode({
            'v': 1, 'connection_id': 'fixture-connection',
            'connection_secret': 'fixture-secret', 'dataset_key': datasetKeyForOfficialId(account),
            'project_namespace': projectNamespace(config.supabaseUrl), 'writer_epoch': 315,
          }),
        );
        final requests = <http.Request>[];
        final client = MockClient((request) async {
          requests.add(request);
          if (request.url.path != '/functions/v1/community-account/status') {
            throw StateError('unexpected auth or writer request');
          }
          return switch (scenario) {
            'outage' => http.Response('{"error":{"code":"service_unavailable"}}', 503),
            'authentication rejected' => http.Response('{"error":{"code":"auth_required"}}', 403),
            _ => http.Response.bytes(utf8.encode(jsonEncode(statusJson()..['official_account'] = {
              'dataset_key': datasetKeyForOfficialId('different-account'),
              'bound_at': null,
            })), 200),
          };
        });
        addTearDown(client.close);
        final readAuth = CommunityAuthService(
          config: config, storage: storage, client: client, now: () => now,
        );
        final remoteGate = CommunityGate(
          auth: readAuth, secureStorage: storage, config: config,
          appMode: () => 'standalone', configStatus: () => 'ok',
          accountClient: CommunityAccountClient(
            supabaseUrl: config.supabaseUrl, publishableKey: config.publishableKey,
            client: client,
          ),
        );
        addTearDown(remoteGate.dispose);
        provider.readOfficialAccountNeedsReset = remoteGate.readOfficialAccountNeedsReset;
        final before = await snapshot();
        final credentialsBefore = await storage.readAll();
        final authRevision = readAuth.accountIdentityRevision;
        var confirmations = 0;
        final saving = save(confirm: () async {
          confirmations++;
          return false;
        });
        switch (scenario) {
          case 'outage':
            await saving;
          case 'release required':
            await expectLater(saving, throwsA(isA<ForeignDatabaseException>()));
          case 'authentication rejected':
            await expectLater(saving, throwsA(isA<CommunityAccountError>()
                .having((error) => error.isAuth, 'isAuth', isTrue)
                .having((error) => error.httpStatus, 'httpStatus', 403)));
          case 'expired bearer':
            await expectLater(saving, throwsA(isA<AuthFenceWait>()));
        }
        await gate.persistForBackground();
        expect(confirmations, scenario == 'release required' ? 1 : 0);
        expect(prefs.getInt('native_config_generation'), scenario == 'outage' ? 8 : 7);
        expect(prefs.getString(AppPrefsKeys.standalonePhoneNumber),
            scenario == 'outage' ? '01000000000' : null);
        expect(await snapshot(), before);
        expect(await storage.readAll(), credentialsBefore);
        expect(readAuth.accountIdentityRevision, authRevision);
        expect(await SharingWorkAdmission.read(store, foreground: true), isNull);
        if (scenario == 'expired bearer') {
          expect(requests, isEmpty);
        } else {
          final request = requests.single;
          expect(request.url.path, '/functions/v1/community-account/status');
          expect(request.headers['authorization'], 'Bearer $bearer');
          expect(request.headers['cache-control'], 'no-cache, no-store');
          expect(jsonDecode(request.body), {
            'protocol': 1, 'connection_id': 'fixture-connection',
          });
        }
      });
    }

    test('different official ID retains the real change confirmation', () async {
      await open();
      final before = await snapshot();
      var asked = false;
      await expectLater(save(username: 'different-account', confirm: () async {
        asked = true;
        return false;
      }), throwsA(isA<ForeignDatabaseException>()));
      expect(asked, isTrue);
      expect(await snapshot(), before);
      expect(prefs.getInt('native_config_generation'), 7);
    });

    test('missing official authentication holds the same account save', () async {
      await open();
      await const FlutterSecureStorage().delete(key: StandaloneAuthService.sessionStorageKey);
      final before = await snapshot();
      await expectLater(save(), throwsA(isA<AccountChangeFailure>()));
      expect(await snapshot(), before);
      expect(prefs.getInt('native_config_generation'), 7);
    });

    test('unfinished personal phase remains in recovery instead of saving settings', () async {
      await open();
      await LocalDbService.setMeta(LocalDbService.officialChangePendingKey, 'true');
      final before = await snapshot();
      await expectLater(save(), throwsA(isA<AccountChangeFailure>()));
      expect(await snapshot(), before);
      expect(await LocalDbService.getMeta(LocalDbService.officialChangePendingKey), 'true');
      expect(prefs.getInt('native_config_generation'), 7);
    });

    test('completed different target still asks for real account change', () async {
      await open();
      final phase = jsonEncode({
        'v': 1, 'stage': 'completed',
        'owner': member, 'fingerprint': 'fixture', 'connected_at': 'fixture',
        'target': sha256.convert(utf8.encode('other-target')).toString(),
        'operation_id': 'fixture', 'receipt_key': 'fixture',
        'receipt_owner': 'fixture', 'receipt_generation': '0',
        'backup': '${dir.path}/fixture-backup.db',
        'from_dataset': 'other', 'to_dataset': await store.localDatasetId(),
      });
      await LocalDbService.setMeta(LocalDbService.officialChangePhaseKey, phase);
      final before = await snapshot();
      var asked = false;
      await expectLater(save(confirm: () async {
        asked = true;
        return false;
      }), throwsA(isA<ForeignDatabaseException>()));
      expect(asked, isTrue);
      expect(await snapshot(), before);
      expect(await LocalDbService.getMeta(LocalDbService.officialChangePhaseKey), phase);
      expect(prefs.getInt('native_config_generation'), 7);
    });

    test('different personal owner refuses the same account save without writing', () async {
      await open();
      LocalDbService.currentKakaoId = () async => '910002';
      final before = await snapshot();
      await expectLater(save(), throwsA(isA<ForeignDatabaseException>()));
      expect(await snapshot(), before);
      expect(prefs.getInt('native_config_generation'), 7);
      expect(prefs.getString(AppPrefsKeys.standalonePhoneNumber), isNull);
    });

    for (final exchange in [false, true]) {
      test('change under the account admission refuses settings writes (exchange=$exchange)', () async {
        await open();
        final before = await snapshot();
        final marker = File('${await LocalDbService.getDbPath()}.exchange.json.tmp');
        addTearDown(() async {
          if (await marker.exists()) await marker.delete();
        });
        var changed = false;
        LocalDbService.currentKakaoId = () async {
          if (!changed && AccountChangeGuard.current != null) {
            changed = true;
            if (exchange) {
              await marker.writeAsString('{}');
            } else {
              await prefs.setInt('native_config_generation', 9);
            }
          }
          return member;
        };
        await expectLater(save(), throwsA(isA<AccountChangeFailure>()));
        expect(changed, isTrue);
        if (exchange) await marker.delete();
        expect(await snapshot(), before);
        expect(prefs.getInt('native_config_generation'), exchange ? 7 : 9);
        expect(prefs.getString(AppPrefsKeys.standalonePhoneNumber), isNull);
      });
    }
  });

  test('v1 shared scope and receipt cannot attest the official reset intent', () async {
    const username = 'fixture-account-b';
    const owner = '550e8400-e29b-41d4-a716-446655440000';
    const member = '910001';
    const configRevision = 7;
    final config = CommunityAuthConfig.validate(
      url: 'https://fixture.example',
      key: 'publishable',
    );
    final namespace = projectNamespace(config.supabaseUrl);
    final fingerprint = normalContributor(owner);
    final dataset = datasetKeyForOfficialId(username);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.appMode, 'standalone');
    await prefs.setString(AppPrefsKeys.standaloneUsername, 'fixture-account-a');
    await prefs.setInt('native_config_generation', configRevision - 1);
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await provider.init();
    expect(provider.standaloneUsername, 'fixture-account-a');

    // Model a persisted settings update the already initialized provider
    // has not observed. The v1 writer never compares its cached previous
    // account with the account in the active shared context.
    await prefs.setInt('native_config_generation', configRevision);
    await prefs.setString(AppPrefsKeys.standaloneUsername, username);
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, member);
    final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    addTearDown(() => CommunityStore.closeForTest(store.path));
    final local = await store.localDatasetId();
    const receiptPrefix = 'official_account_change_receipt:';
    const stop = AccountChangeFailure('fixture_interrupted_before_backup');
    final oldAuth = CommunityAuthService.instance;
    CommunityAuthService.instance = _LegacySessionFixture(
      SharedSessionInspection(
        kind: SharedSessionKind.legacy,
        sourceStamp: 'fixture-legacy-session',
        ownerId: owner,
        kakaoMemberId: member,
        projectNamespace: namespace,
        history: [
          SharedHistoryEvidence(
            accountFingerprint: fingerprint,
            localMemberId: member,
            datasetKey: dataset,
            grantId: 'fixture-grant',
          ),
        ],
      ),
      config,
    );
    addTearDown(() => CommunityAuthService.instance = oldAuth);
    SharingScope.install(
      SharingStatusService(
        serverCheck: () async => throw StateError('Unexpected remote check'),
      ),
    );
    addTearDown(SharingScope.resetForTest);
    SharedScopeReader reader(CommunityStore store) =>
        CommunityWiring.sharedScopeReaderFor(
          store,
          readLocal: LocalDbService.readLocalSharedEvidence,
        );
    await store.setContext({
      'contributor_fingerprint': fingerprint,
      'dataset_key': dataset,
      'connection_id': 'fixture-connection',
      'consent_grant_id': 'fixture-grant',
      'writer_epoch': 1,
    });
    final active = (await store.activeContext())!;
    await store.db.delete('source_journal');
    await store.db.insert('source_journal', {
      'event_id': newUuidV4(),
      'project_namespace': namespace,
      'local_dataset_id': local,
      'dataset_key': dataset,
      'source_report_id': 'fixture-report',
      'source_revision': 1,
      'event_type': 'observation',
      'captured_at': '2026-10-22T04:00:00.000Z',
      'capture_trigger': 'fixture',
      'schema_version': 3,
      'parser_version': 'fixture',
      'payload_json': '{}',
      'payload_sha256': sha256.convert(utf8.encode('{}')).toString(),
      'eligible': 1,
      'contributor_fingerprint': fingerprint,
      'connection_id': 'fixture-connection',
      'writer_epoch': 1,
      'consent_grant_id': 'fixture-grant',
      'personal_save_state': 'saved',
    });

    final loginRaw = jsonEncode({
      'v': 1,
      'state': 'active',
      'user_id': owner,
      'kakao_id': member,
      'connected_at': '2026-10-22T04:00:00.000Z',
      'access_token':
          'fixture.${base64Url.encode(utf8.encode(jsonEncode({'iss': '${config.supabaseUrl}/auth/v1', 'sub': owner})))}.fixture',
      'refresh_token': 'fixture',
      'expires_at': 2000000000,
    });
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: loginRaw,
    });
    final legacyLogin = LegacyOwnerLogin.read(loginRaw, config);
    expect(legacyLogin, isNotNull);
    final originalScope = await readLegacyOwnerScope(
      store.db,
      login: legacyLogin,
      dataset: dataset,
      requirePositive: true,
      bindLegacyLogin: true,
    );
    expect(originalScope.positive, isTrue);
    final intake = OwnerLegacyIntakeReader(
      authConfig: config,
      personalDbPath: await LocalDbService.getDbPath(),
      documentsDir: dir.path,
      accountRecoveryRoot: dir,
    );

    Future<Map<String, Object?>> run({required bool reset}) async {
      // The saved ID and live context can both be B even if an admitted
      // caller still intends to reset data for A. The writer receives that
      // intent separately. This fixture varies the intent only.
      await store.db.delete(
        'meta',
        where: 'key=? OR substr(key,1,?)=?',
        whereArgs: [
          sharedScopeChangeRecordKey,
          receiptPrefix.length,
          receiptPrefix,
        ],
      );
      await store.db.update('context', active, where: 'id=1');
      await store.setMeta('access_denial_revision_v1', '9');
      var confirmed = false;
      var wroteFence = false;
      AccountChangeGuard.afterFenceForTest = (step, _) async {
        if (step == 'local_official_scope_fence') {
          wroteFence = true;
          if (reset) throw stop;
        }
      };
      try {
        if (reset) {
          await expectLater(
            provider.prepareStandaloneAccount(
              username,
              confirmAccountReset: () async {
                confirmed = true;
                return true;
              },
            ),
            throwsA(same(stop)),
          );
        } else {
          // Force the v2.7.6–v2.7.8 behavior whose no-reset path still
          // committed a local fence.
          expect(
            await LocalDbService.prepareOfficialAccountChange(
              scopeRoot: '${dir.path}/scope',
              resetRequired: false,
              targetUsername: username,
              scopeReader: reader,
            ),
            isFalse,
          );
        }
      } finally {
        AccountChangeGuard.afterFenceForTest = null;
      }

      expect(wroteFence, isTrue);
      expect(confirmed, reset);
      final fence =
          jsonDecode((await store.meta(sharedScopeChangeRecordKey))!) as Map;
      final record = (await store.db.query(
        'meta',
        where: 'substr(key,1,?)=?',
        whereArgs: [receiptPrefix.length, receiptPrefix],
      )).single;
      final receipt = jsonDecode(record['value'] as String) as Map;
      expect(record['key'], '$receiptPrefix${receipt['operation_id']}');
      final effect = (receipt['effects'] as List).single as Map;
      final scope = (fence['remote_scopes'] as List).single as Map;
      expect(fence['remote_disposition'], 'pending');
      expect(
        fence['target_digest'],
        sha256.convert(utf8.encode(username)).toString(),
      );
      expect(scope['owner'], owner);
      expect(scope['namespace'], namespace);
      expect(scope['context'], effect['before']);
      expect(effect['before'], active);
      expect(effect['effect'], 'deactivated');
      expect(effect['before_dataset'], local);
      expect(effect['after_dataset'], local);
      expect(await store.meta('dataset_history'), '[]');
      for (final key in [
        LocalDbService.officialChangePhaseKey,
        LocalDbService.officialChangePendingKey,
        LocalDbService.officialRestartKey,
        LocalDbService.localOwnerChangeCommitKey,
      ]) {
        expect(await LocalDbService.getMeta(key), isNull);
      }

      // Apply the later inactive reason seen in L28. Original records stay
      // available to both intake policies.
      await store.deactivateContext('gate:kakao_required');
      await store.setMeta('access_explicit_denial_v1', 'kakao_required');
      final assessment = await reader(store).assess();
      expect(assessment.kind, SharedScopeKind.presentStable);
      expect(assessment.canPreserveOfficialScope, isFalse);
      await expectLater(
        readLegacyOwnerScope(
          store.db,
          login: legacyLogin,
          dataset: dataset,
          requirePositive: true,
          bindLegacyLogin: true,
        ),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'reason',
            'legacy_scope_pending',
          ),
        ),
      );

      final ordinary = await intake.read(store.path);
      final binding = await intake.read(store.path, forLoginBinding: true);
      expect(
        ordinary.reads['personalAccountChangePending'],
        RecoveryIntakeReadStatus.present,
      );
      expect(ordinary.ownerEvidence, isNull);
      expect(binding.ownerEvidence, isNull);
      expect(prefs.getString(AppPrefsKeys.standaloneUsername), username);

      // Only freshly minted IDs are irrelevant to the comparison. Preserve
      // both original scope stamps. They hash the same inputs in both paths.
      return {
        'fence': {...fence}..remove('change_id'),
        'receipt': {...receipt}
          ..remove('operation_id')
          ..remove('owner'),
        'context': await store.context(),
        'denialRevision': await store.meta('access_denial_revision_v1'),
        'denial': await store.meta('access_explicit_denial_v1'),
        'journal': await store.db.query('source_journal'),
      };
    }

    final relogin = await run(reset: false);
    final interrupted = await run(reset: true);
    expect(interrupted, relogin);
  });

  test('an empty remote scope also lacks evidence of reset intent', () async {
    final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    addTearDown(() => CommunityStore.closeForTest(store.path));
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
    await store.db.delete('context');
    const receiptPrefix = 'official_account_change_receipt:';
    await store.db.delete(
      'meta',
      where: 'substr(key,1,?)=?',
      whereArgs: [receiptPrefix.length, receiptPrefix],
    );
    final reader = fakeScopeReader();
    const stop = AccountChangeFailure('fixture_interrupted_before_backup');

    Future<Map<String, Object?>> record({required bool reset}) async {
      await store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: [sharedScopeChangeRecordKey],
      );
      var confirmed = false;
      AccountChangeGuard.afterFenceForTest = (step, _) async {
        if (reset && step == 'local_official_scope_fence') throw stop;
      };
      try {
        final attempt = LocalDbService.prepareOfficialAccountChange(
          scopeRoot: '${dir.path}/scope',
          resetRequired: reset,
          targetUsername: 'fixture-account-b',
          confirmReset: () async {
            confirmed = true;
            return true;
          },
          scopeReader: reader,
        );
        if (reset) {
          await expectLater(attempt, throwsA(same(stop)));
        } else {
          expect(await attempt, isFalse);
        }
      } finally {
        AccountChangeGuard.afterFenceForTest = null;
      }

      expect(confirmed, reset);
      expect(
        await LocalDbService.getMeta(LocalDbService.officialChangePhaseKey),
        isNull,
      );
      expect(
        await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
        isNull,
      );
      expect(
        await store.db.query(
          'meta',
          where: 'substr(key,1,?)=?',
          whereArgs: [receiptPrefix.length, receiptPrefix],
        ),
        isEmpty,
      );
      final fence = (jsonDecode(
        (await store.meta(sharedScopeChangeRecordKey))!,
      ) as Map).cast<String, Object?>();
      expect(fence['remote_disposition'], 'not_applicable');
      expect(fence['remote_scopes'], isEmpty);
      return fence..remove('change_id');
    }

    final relogin = await record(reset: false);
    expect(await record(reset: true), relogin);
  });

  test(
    'same account refuses a configuration ABA before owner admission',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('native_config_generation', 7);
      await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
      final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
      addTearDown(() => CommunityStore.closeForTest(store.path));
      var checked = 0;
      final reader = fakeScopeReader(
        readSelection: () async {
          if (++checked == 5) await prefs.setInt('native_config_generation', 9);
          return const SharedSelectionEvidence(
            mayQueryServer: false,
            hadValidConsent: false,
          );
        },
      );
      await expectLater(
        LocalDbService.prepareOfficialAccountChange(
          scopeRoot: '${dir.path}/scope',
          resetRequired: false,
          targetUsername: 'account-local',
          existingAccountRevision: 7,
          requestRestart: true,
          scopeReader: reader,
        ),
        throwsA(isA<AccountChangeFailure>()),
      );
      expect(await store.meta(sharedScopeChangeRecordKey), isNull);
      expect(
        await LocalDbService.getMeta(LocalDbService.officialRestartKey),
        isNull,
      );
    },
  );
}
