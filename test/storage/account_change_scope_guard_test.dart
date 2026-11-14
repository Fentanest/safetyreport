// 계정 변경이 낡은 공유 잔재를 plain local로 덮지 않는지 검증한다.
//
// 아래 두 시험은 지금 실패한다(설계 3X §1의 구멍을 그대로 둔다):
// - legacy 세션 JSON + stable auth row가 있어도 로컬 경로로 완결된다.
// - 보안 저장소 읽기가 실패해도(세션 없음으로) 로컬 경로로 완결된다.
// SharedScopeAssessment 연결 뒤에는 로컬 전용 경로가 아니라
// revocation-only fence나 대기로 처리되어야 한다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';


const _secureChannel = MethodChannel(
  'plugins.it_nomads.com/flutter_secure_storage',
);

/// 이 파일 안의 직접 HTTP는 전부 막는다. 206 요청 0의 guard.
class _DenyHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw const SocketException('blocked: no network in scope guard test');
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
    final community = await CommunityStore.open();
    try {
      await community.db.execute('DROP TABLE IF EXISTS auth_authority');
      await community.db.delete('meta', where: 'key = ?', whereArgs: ['db_incarnation']);
    } finally {
      await CommunityStore.closeForTest(community.path);
    }
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_secureChannel, null);
    FlutterSecureStorage.setMockInitialValues({});
    LocalDbService.accountChangeHeartbeatInterval = const Duration(minutes: 1);
    LocalDbService.currentKakaoId = realKakao;
    await LocalDbService.closeDb();
  });

  tearDownAll(() async {
    HttpOverrides.global = null;
    dir.deleteSync(recursive: true);
  });

  Future<void> writeLegacySession() async {
    FlutterSecureStorage.setMockInitialValues({
      AppPrefsKeys.communitySession: jsonEncode({
        'v': 1,
        'access_token': 'legacy-access',
        'refresh_token': 'legacy-refresh',
        'expires_at': 4102444800,
        'user_id': 'legacy-user',
        'display_name': '옛 연결',
        'has_email': false,
        'state': 'active',
      }),
    });
  }

  Future<void> writeStableAuthRow() async {
    final community = await CommunityStore.open();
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

  Future<bool> tryChange() async {
    try {
      await LocalDbService.prepareOfficialAccountChange(
        resetRequired: false,
        targetUsername: 'account-local',
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  test(
    'legacy 세션 + stable auth row가 있어도 plain local로 완결하지 않는다',
    () async {
      await writeLegacySession();
      await writeStableAuthRow();
      // 지금은 로컬 경로로 완결되어 버린다(구멍). assessment 연결 뒤에는
      // revocation-only fence나 대기로 처리되어야 한다.
      final completed = await tryChange();
      expect(
        completed && await LocalDbService.dbOwner() == '910001',
        isFalse,
        reason: '옛 공유 잔재를 무시한 로컬 변경 금지',
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    '보안 저장소 읽기 실패를 세션 없음으로 취급하지 않는다',
    () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_secureChannel, (_) async {
              throw PlatformException(code: 'keystore_locked');
            });
        final completed = await tryChange();
        expect(
          completed && await LocalDbService.dbOwner() == '910001',
          isFalse,
          reason: '읽기 실패는 대기로 처리하고 로컬로 진행하지 않는다',
        );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test('no-reset 로컬 변경은 공유 인증 표를 만들지 않는다', () async {
    final completed = await tryChange();
    expect(completed, isTrue);
    final community = await CommunityStore.open();
    try {
      final tables = await community.db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='auth_authority'",
      );
      expect(tables, isEmpty, reason: '로컬 경로는 auth row를 만들지 않는다');
      final meta = await community.db.query(
        'meta',
        where: 'key = ?',
        whereArgs: const [sharedScopeChangeRecordKey],
      );
      expect(meta, isEmpty, reason: '로컬 경로는 공유 변경 기록을 남기지 않는다');
    } finally {
      await CommunityStore.closeForTest(community.path);
    }
  }, timeout: const Timeout(Duration(seconds: 60)));
}
