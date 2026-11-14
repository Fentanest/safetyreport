// CONTROL 전달용 읽기 전용 부트스트랩 관찰의 계약 시험.
//
// - 없는 커뮤니티 파일은 만들지 않고, 항목은 unreadable(없음 아님).
// - 실제 저장 상태가 값으로 읽힌다(위조 기본값 0 없음, virgin은 absent).
// - 손상된 파일·파손된 phase는 unreadable이지 absent가 아니다.
// - 관찰 전후로 저장소가 바뀌지 않는다(쓰기 0).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/control_bootstrap_inspection.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// auth와 같은 옵션이 아니면 값을 숨기는 플랫폼 fake. 기본 옵션으로는
/// 다른 저장소를 읽어 없음으로 나온다.
class _OptionsGatedPlatform extends FlutterSecureStoragePlatform
    with MockPlatformInterfaceMixin {
  bool? sawResetOnError;

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {}

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {}

  @override
  Future<void> deleteAll({required Map<String, String> options}) async {}

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) async => false;

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    if (key == CommunityAuthService.sessionKey) {
      sawResetOnError = options['resetOnError'] == 'true';
      if (options['resetOnError'] == 'false') return 'session-present';
      return null;
    }
    return null;
  }

  @override
  Future<Map<String, String>> readAll({
    required Map<String, String> options,
  }) async => {};
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_bootstrap_insp_');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    LocalDbService.currentKakaoId = () async => '910001';
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
  });

  tearDown(() async {
    await LocalDbService.closeDb();
  });

  tearDownAll(() async {
    await dir.delete(recursive: true);
  });

  Future<String> seedCommunity({
    bool incarnation = true,
    bool auth = true,
    bool preparation = false,
    bool revoke = false,
    bool denial = false,
    bool contextActive = true,
    bool changeRecord = false,
    String? receipt,
  }) async {
    final path =
        '${dir.path}/community-${DateTime.now().microsecondsSinceEpoch}.db';
    final db = await openDatabase(path, singleInstance: false);
    await db.execute(
      'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    await db.insert('meta', {'key': 'local_dataset_id', 'value': 'local-1'});
    if (receipt != null) {
      await db.insert('meta', {'key': 'creation_receipt', 'value': receipt});
    }
    if (incarnation) {
      await db.insert('meta', {'key': 'db_incarnation', 'value': 'uuid-1'});
    }
    if (revoke) {
      await db.insert('meta', {'key': 'revoke_pending', 'value': 'op-9'});
    }
    if (denial) {
      await db.insert('meta', {
        'key': 'access_denial_revision_v1',
        'value': '3',
      });
    }
    if (changeRecord) {
      await db.insert('meta', {
        'key': 'official_account_change_shared_scope_v1',
        'value': jsonEncode({
          'v': 1,
          'change_id': 'change-1',
          'target_digest': 'a' * 64,
          'remote_disposition': 'pending',
          'remote_scopes': [],
          'external_stamp': 'e',
          'fenced_sql_stamp': 's',
        }),
      });
    }
    if (auth) {
      await db.execute('''CREATE TABLE auth_authority(
        id INTEGER PRIMARY KEY CHECK(id=1),format_version INTEGER NOT NULL,
        db_incarnation TEXT NOT NULL,auth_generation INTEGER NOT NULL,
        phase TEXT NOT NULL,owner_id TEXT,login_instance TEXT,
        pending_op_id TEXT,transition_kind TEXT,target_descriptor TEXT,
        last_completed_op_id TEXT,last_completed_descriptor TEXT,
        last_completed_generation INTEGER,last_completed_phase TEXT)''');
      await db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': 'uuid-1',
        'auth_generation': 7,
        'phase': 'stable',
        'owner_id': 'owner-1',
        'login_instance': 'login-1',
      });
    }
    if (preparation) {
      await db.execute('''CREATE TABLE auth_transition_preparation(
        id INTEGER PRIMARY KEY,producer_version INTEGER NOT NULL,
        auth_generation INTEGER NOT NULL,operation_id TEXT NOT NULL,
        descriptor TEXT NOT NULL,db_incarnation TEXT NOT NULL)''');
      await db.insert('auth_transition_preparation', {
        'id': 1,
        'producer_version': 1,
        'auth_generation': 7,
        'operation_id': 'op-1',
        'descriptor': 'd',
        'db_incarnation': 'uuid-1',
      });
    }
    await db.execute(
      'CREATE TABLE context (id INTEGER PRIMARY KEY, state TEXT NOT NULL)',
    );
    if (contextActive) {
      await db.insert('context', {'id': 1, 'state': 'active'});
    }
    await db.close();
    return path;
  }

  Future<Map<String, String?>> dumpMeta(String path) async {
    final db = await openDatabase(path, readOnly: true, singleInstance: false);
    try {
      final rows = await db.query('meta');
      return {for (final r in rows) r['key'] as String: r['value'] as String?};
    } finally {
      await db.close();
    }
  }

  test('없는 커뮤니티 파일은 만들지 않고 unreadable로만 보고한다', () async {
    final missing = '${dir.path}/no-such-community.db';
    expect(File(missing).existsSync(), isFalse);
    final found = await inspectControlBootstrapSources(communityPath: missing);
    expect(found.communityFileExists, isFalse);
    expect(
      found.dbIncarnation.state,
      BootstrapItemState.unreadable,
      reason: '없음이 아니라 읽지 못함이다',
    );
    expect(found.authority.state, BootstrapItemState.unreadable);
    expect(found.context.state, BootstrapItemState.unreadable);
    expect(
      found.creationReceipt.state,
      BootstrapItemState.unreadable,
      reason: '파일이 없으면 receipt도 읽지 못함이다',
    );
    expect(File(missing).existsSync(), isFalse, reason: '쓰기 0: 만들지 않는다');
    expect(found.sourceStamp, isNotEmpty);
  });

  test('실제 저장 상태가 값으로 읽힌다', () async {
    final path = await seedCommunity(
      preparation: true,
      revoke: true,
      denial: true,
      changeRecord: true,
    );
    final personal = await LocalDbService.db;
    await personal.insert('sync_meta', {
      'key': LocalDbService.kakaoMemberMetaKey,
      'value': '910001',
    });
    await personal.insert('sync_meta', {
      'key': LocalDbService.officialChangePendingKey,
      'value': 'true',
    });
    await personal.insert('sync_meta', {
      'key': LocalDbService.officialChangePhaseKey,
      'value': jsonEncode({'v': 1, 'stage': 'prepared'}),
    });
    await LocalDbService.closeDb();

    final before = await dumpMeta(path);
    final found = await inspectControlBootstrapSources(communityPath: path);
    final after = await dumpMeta(path);
    expect(after, before, reason: '관찰은 저장소를 바꾸지 않는다');

    expect(found.communityFileExists, isTrue);
    expect(found.dbIncarnation.state, BootstrapItemState.present);
    expect(found.dbIncarnation.value, 'uuid-1');
    expect(found.authority.state, BootstrapItemState.present);
    expect((found.authority.value as Map)['phase'], 'stable');
    expect((found.authority.value as Map)['generation'], 7);
    expect(found.preparationCount.value, 1);
    expect(found.revokePending.value, 'op-9');
    expect(found.denialRevision.value, '3');
    expect(found.localDatasetId.value, 'local-1');
    expect((found.context.value as Map)['state'], 'active');
    expect(
      (found.sharedChangeRecord.value as Map)['remote_disposition'],
      'pending',
    );
    expect(found.personalDb.state, BootstrapItemState.present);
    expect(found.personalOwner.state, BootstrapItemState.present);
    expect(found.personalPending.state, BootstrapItemState.present);
    expect((found.personalPhase.value as Map)['stage'], 'prepared');
    // virgin 설정: 키 자체가 없으면 absent이지 0이 아니다.
    expect(
      found.configurationRevision.state,
      BootstrapItemState.absent,
      reason: 'virgin은 0이 아니다',
    );
    expect(found.prefsV11Initialized.state, BootstrapItemState.absent);
    expect(found.sessionKey.state, BootstrapItemState.absent);
    expect(found.sourceStamp, isNotEmpty);
  });

  test('손상된 커뮤니티 파일은 unreadable이지 absent가 아니다', () async {
    final path = '${dir.path}/garbage-community.db';
    await File(path).writeAsString('not a database');
    final found = await inspectControlBootstrapSources(communityPath: path);
    expect(found.communityFileExists, isTrue);
    expect(found.dbIncarnation.state, BootstrapItemState.unreadable);
    expect(found.authority.state, BootstrapItemState.unreadable);
  });

  test('파손된 개인 phase는 unreadable이다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    final personal = await LocalDbService.db;
    await personal.insert('sync_meta', {
      'key': LocalDbService.kakaoMemberMetaKey,
      'value': '910001',
    });
    await personal.insert('sync_meta', {
      'key': LocalDbService.officialChangePhaseKey,
      'value': '{"v":1,"stage":',
    });
    await LocalDbService.closeDb();
    final found = await inspectControlBootstrapSources(communityPath: path);
    expect(found.dbIncarnation.state, BootstrapItemState.present);
    expect(found.authority.state, BootstrapItemState.absent);
    expect(found.personalOwner.state, BootstrapItemState.present);
    expect(
      found.personalPhase.state,
      BootstrapItemState.unreadable,
      reason: '파손을 없음으로 바꾸지 않는다',
    );
  });

  test('없는 개인 DB는 파일 없음 + 내용 unknown이다', () async {
    final path = await seedCommunity();
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    final found = await inspectControlBootstrapSources(communityPath: path);
    expect(found.personalDb.state, BootstrapItemState.absent);
    expect(
      found.personalOwner.state,
      BootstrapItemState.unreadable,
      reason: '주인 없음으로 떨어뜨리지 않는다',
    );
    expect(found.personalPending.state, BootstrapItemState.unreadable);
    expect(found.personalPhase.state, BootstrapItemState.unreadable);
  });

  test('sync_meta SQL 오류는 없음이 아니라 unreadable이다', () async {
    // sync_meta 표 자체가 없으면 조회가 실패한다. catch가 null을 만들어
    // absent로 떨어지면 기존 설치를 신규로 착각하는 길이 된다.
    final path = await seedCommunity(auth: false, contextActive: false);
    final personal = await LocalDbService.db;
    await personal.execute('DROP TABLE IF EXISTS sync_meta');
    await personal.execute(
      'CREATE TABLE sync_meta_unrelated (key TEXT PRIMARY KEY, value TEXT)',
    );
    await LocalDbService.closeDb();
    final found = await inspectControlBootstrapSources(communityPath: path);
    expect(found.personalOwner.state, BootstrapItemState.unreadable);
    expect(found.personalPending.state, BootstrapItemState.unreadable);
    expect(found.personalPhase.state, BootstrapItemState.unreadable);
  });

  test('비어 있는 db_incarnation은 unreadable이다', () async {
    // TEXT 열의 정수 0은 affinity로 '0' 문자열이 되어 present가 맞다.
    // 진짜 손상은 빈 값이다.
    final path =
        '${dir.path}/bad-incarnation-${DateTime.now().microsecondsSinceEpoch}.db';
    final db = await openDatabase(path, singleInstance: false);
    await db.execute(
      'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    await db.insert('meta', {'key': 'db_incarnation', 'value': ''});
    await db.close();
    final found = await inspectControlBootstrapSources(communityPath: path);
    expect(
      found.dbIncarnation.state,
      BootstrapItemState.unreadable,
      reason: '손상과 부재가 섞이면 안 된다',
    );
  });

  test('실제 auth 저장 경로의 세션 키를 present로 읽는다', () async {
    // auth와 다른 namespace·옵션으로 읽으면 있는 값을 없음으로 읽는다.
    // 플랫폼 fake가 받은 options 맵으로 실측한다.
    final platform = _OptionsGatedPlatform();
    final previous = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = platform;
    try {
      final path = await seedCommunity(auth: false, contextActive: false);
      final found = await inspectControlBootstrapSources(communityPath: path);
      expect(
        found.sessionKey.state,
        BootstrapItemState.present,
        reason: 'auth와 같은 옵션으로 읽어야 한다',
      );
      expect(
        platform.sawResetOnError,
        isFalse,
        reason: 'appSecureStorageOptions로 읽어야 한다',
      );
    } finally {
      FlutterSecureStoragePlatform.instance = previous;
    }
  });

  test('잘못된 타입의 설정 개정은 unreadable이다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('native_config_generation', 'not-an-int');
    final found = await inspectControlBootstrapSources(communityPath: path);
    expect(
      found.configurationRevision.state,
      BootstrapItemState.unreadable,
      reason: '0으로 치환하지 않는다',
    );
  });

  test('receipt가 있으면 creator·operation을 값으로 읽는다', () async {
    final path = await seedCommunity(
      auth: false,
      contextActive: false,
      receipt: jsonEncode({
        'v': 1,
        'creator': 'test-main',
        'operation': 'pre-choice-bootstrap',
        'created_at': '2026-11-14T00:00:00.000Z',
      }),
    );
    final found = await inspectControlBootstrapSources(communityPath: path);
    expect(found.creationReceipt.state, BootstrapItemState.present);
    expect((found.creationReceipt.value as Map)['creator'], 'test-main');
    expect(
      (found.creationReceipt.value as Map)['operation'],
      'pre-choice-bootstrap',
    );
  });

  test('receipt가 없으면 absent이지 unreadable이 아니다', () async {
    // 이번 creator 버전 이전 파일: 읽기는 성공했고 행만 없다.
    final path = await seedCommunity(auth: false, contextActive: false);
    final found = await inspectControlBootstrapSources(communityPath: path);
    expect(found.creationReceipt.state, BootstrapItemState.absent);
  });

  test('파손된 receipt는 unreadable이지 absent가 아니다', () async {
    for (final bad in ['not-json', '{"v":1}', '']) {
      final path = await seedCommunity(
        auth: false,
        contextActive: false,
        receipt: bad,
      );
      final found = await inspectControlBootstrapSources(communityPath: path);
      expect(
        found.creationReceipt.state,
        BootstrapItemState.unreadable,
        reason: '파손($bad)을 없음으로 바꾸면 legacy로 착각한다',
      );
    }
  });
}
