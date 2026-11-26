// 계정 변경이 낡은 공유 잔재를 plain local로 덮지 않는지 검증한다 (D213 재작성 뒤).
//
// - legacy 세션 + stable auth row: 판정이 inconsistent로 닫아 로컬 변경을
//   거절한다(무시하고 덮지 않는다).
// - 보안 저장소 읽기 실패(strict 판독 throw): unavailable으로 닫아 거절한다.
// - no-reset + 잔재 없음: revocation fence 확인 뒤 로컬로 완결한다. auth 표는
//   만들지 않고, 공유 변경 기록만 not_applicable로 남긴다.
// - 판정기 미주입: fail-closed 거절(옛 nullable 경로로 떨어지지 않는다).
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/campaign/control/legacy_owner_scope.dart';
import 'package:safetyreport/community/campaign/control/legacy_producer_inventory.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/scope_reader_fake.dart';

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

  Future<void> writeStableAuthRow() async {
    final community = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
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
      await CommunityStore.closeForTest(community.path);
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
