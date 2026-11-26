// 계정 변경이 낡은 공유 잔재를 plain local로 덮지 않는지 검증한다 (D213 재작성 뒤).
//
// - legacy 세션 + stable auth row: 판정이 inconsistent로 닫아 로컬 변경을
//   거절한다(무시하고 덮지 않는다).
// - 보안 저장소 읽기 실패(strict 판독 throw): unavailable으로 닫아 거절한다.
// - no-reset + 잔재 없음: revocation fence 확인 뒤 로컬로 완결한다. auth 표는
//   만들지 않고, 공유 변경 기록만 not_applicable로 남긴다.
// - 판정기 미주입: fail-closed 거절(옛 nullable 경로로 떨어지지 않는다).
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_producer_inventory.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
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
