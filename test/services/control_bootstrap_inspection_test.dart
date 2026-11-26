// CONTROL 전달용 읽기 전용 부트스트랩 관찰의 계약 시험.
//
// - 없는 커뮤니티 파일은 만들지 않고, 항목은 unreadable(없음 아님).
// - 실제 저장 상태가 값으로 읽힌다(위조 기본값 0 없음, virgin은 absent).
// - 손상된 파일·파손된 phase는 unreadable이지 absent가 아니다.
// - 관찰 전후로 저장소가 바뀌지 않는다(쓰기 0).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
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
  bool failReadAll = false;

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
  }) async {
    if (failReadAll) throw StateError('synthetic secure storage read failure');
    return {};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late String scopeRootPath;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_bootstrap_insp_');
    await databaseFactory.setDatabasesPath(dir.path);
    // 시험 전용 명시 루트: 자기 임시 폴더를 만들고(tearDownAll에서 지움)
    // 매 호출에 명시 인자로 넘긴다(전역 가변 정적 없음).
    final scope = await Directory('${dir.path}/iso-scope').create();
    scopeRootPath = scope.path;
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
    String? controlReceipt,
    bool emptyPreparation = false,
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
    if (controlReceipt != null) {
      await db.insert(
        'meta',
        {'key': 'control_creation_v1', 'value': controlReceipt},
      );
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
    if (emptyPreparation) {
      await db.execute('''CREATE TABLE auth_transition_preparation(
        id INTEGER PRIMARY KEY,producer_version INTEGER NOT NULL,
        auth_generation INTEGER NOT NULL,operation_id TEXT NOT NULL,
        descriptor TEXT NOT NULL,db_incarnation TEXT NOT NULL)''');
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
    final found = await inspectControlBootstrapSources(communityPath: missing, scopeRoot: scopeRootPath);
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
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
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
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.communityFileExists, isTrue);
    expect(found.dbIncarnation.state, BootstrapItemState.unreadable);
    expect(found.authority.state, BootstrapItemState.unreadable);
  });

  test('파손된 개인 phase는 malformed다', () async {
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
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.dbIncarnation.state, BootstrapItemState.present);
    expect(found.authority.state, BootstrapItemState.absent);
    expect(found.personalOwner.state, BootstrapItemState.present);
    expect(
      found.personalPhase.state,
      BootstrapItemState.malformed,
      reason: '형식 위반은 거절 상태이지 없음이 아니다',
    );
  });

  test('빈 개인 phase·pending은 malformed다', () async {
    // 계약 4.3: positive는 nonempty, neutral은 absent only.
    // stage 없는 유효 JSON도 valid가 아니다.
    final path = await seedCommunity(auth: false, contextActive: false);
    final personal = await LocalDbService.db;
    await personal.insert('sync_meta', {
      'key': LocalDbService.officialChangePhaseKey,
      'value': '',
    });
    await personal.insert('sync_meta', {
      'key': LocalDbService.officialChangePendingKey,
      'value': '',
    });
    await LocalDbService.closeDb();
    var found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.personalPhase.state, BootstrapItemState.malformed);
    expect(found.personalPending.state, BootstrapItemState.malformed);

    final personal2 = await LocalDbService.db;
    await personal2.insert(
      'sync_meta',
      {
        'key': LocalDbService.officialChangePhaseKey,
        'value': '{"v":1}',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await LocalDbService.closeDb();
    found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(
      found.personalPhase.state,
      BootstrapItemState.malformed,
      reason: 'stage 없는 phase는 valid가 아니다',
    );
  });

  test('없는 개인 phase·pending은 absent다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    final personal = await LocalDbService.db;
    await personal.insert('sync_meta', {
      'key': LocalDbService.kakaoMemberMetaKey,
      'value': '910001',
    });
    await LocalDbService.closeDb();
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.personalPhase.state, BootstrapItemState.absent);
    expect(found.personalPending.state, BootstrapItemState.absent);
    expect(found.personalRestart.state, BootstrapItemState.absent);
  });

  test('주인 변경 커밋 표식은 저널 없이도 미완료로 읽는다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _SupportPaths('${dir.path}/support');
    addTearDown(() => PathProviderPlatform.instance = previous);
    final personal = await LocalDbService.db;
    await personal.insert('sync_meta', {
      'key': LocalDbService.localOwnerChangeCommitKey,
      'value': '12345678-1234-4234-8234-123456789abc',
    });
    await LocalDbService.closeDb();
    final found = await inspectControlBootstrapSources(
      communityPath: path,
      scopeRoot: scopeRootPath,
    );
    expect(found.fileExchange.state, BootstrapItemState.absent);
    expect(found.personalPending.state, BootstrapItemState.present);
    expect(found.personalPending.value, {
      'official': 'absent',
      'owner': 'present',
    });
  });

  test('개인 restart는 true만 positive다', () async {
    Future<BootstrapItemState> readRestart(String? value) async {
      final path = await seedCommunity(auth: false, contextActive: false);
      final personal = await LocalDbService.db;
      if (value != null) {
        await personal.insert(
          'sync_meta',
          {'key': LocalDbService.officialRestartKey, 'value': value},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await LocalDbService.closeDb();
      final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      return found.personalRestart.state;
    }

    expect(await readRestart('true'), BootstrapItemState.present);
    expect(await readRestart('false'), BootstrapItemState.absent);
    expect(await readRestart('yes'), BootstrapItemState.malformed);
  });

  test('빈 preparation 표는 absent다', () async {
    final path = await seedCommunity(
      auth: false,
      contextActive: false,
      emptyPreparation: true,
    );
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(
      found.preparationCount.state,
      BootstrapItemState.absent,
      reason: '계약 4.3: 빈 표는 neutral',
    );
  });

  test('없는 개인 DB는 파일 없음 + 내용 unknown이다', () async {
    final path = await seedCommunity();
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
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
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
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
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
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
      final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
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
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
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
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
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
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.creationReceipt.state, BootstrapItemState.absent);
  });

  test('파손된 receipt는 malformed지 absent가 아니다', () async {
    for (final bad in ['not-json', '{"v":1}', '']) {
      final path = await seedCommunity(
        auth: false,
        contextActive: false,
        receipt: bad,
      );
      final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      expect(
        found.creationReceipt.state,
        BootstrapItemState.malformed,
        reason: '형식 위반($bad)은 거절 상태이지 없음이 아니다',
      );
    }
  });

  test('control_creation_v1 실제 행은 unknown alias로 거절한다', () async {
    // 계약 4.7: writer 없는 오기 locator. 지원 receipt로 읽지 않는다.
    final good = jsonEncode({
      'v': 1,
      'creator': 'legacy-writer',
      'operation': 'first-open',
      'created_at': '2026-11-14T00:00:00.000Z',
    });
    final path = await seedCommunity(
      auth: false,
      contextActive: false,
      controlReceipt: good,
    );
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.creationReceipt.state, BootstrapItemState.malformed);
    expect(found.activationTrace.state, BootstrapItemState.malformed);
    expect(found.currentGenerationTrace.state, BootstrapItemState.malformed);
  });

  Future<void> writeJournal(String target, Map<String, Object?> record) async {
    await File('$target.publish-journal').writeAsString(jsonEncode(record));
  }

  Map<String, Object?> journalRecord(
    String target, {
    String phase = 'PLANNED',
  }) => {
    'format': 1,
    'op': 'op-1',
    'stage': '$target.publish-stage',
    'target': target,
    'dev': 11,
    'ino': 22,
    'hash': 'c' * 64,
    'epoch': 3,
    'strategy': 'link_then_unlink',
    'phase': phase,
  };

  test('journal+stage는 원 흔적이다 (3행 동일 판정)', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    await writeJournal(path, journalRecord(path));
    await File('$path.publish-stage').writeAsString('x');
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.creationReceipt.state, BootstrapItemState.present);
    expect(found.activationTrace.state, BootstrapItemState.present);
    expect(found.currentGenerationTrace.state, BootstrapItemState.present);
  });

  test('binding 불일치 journal은 거절한다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    final record = journalRecord('/other/community.db');
    await writeJournal(path, record);
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.creationReceipt.state, BootstrapItemState.malformed);
    // stage 이름이 고정 패턴이 아니면 binding 불일치다.
    final record2 = Map<String, Object?>.from(journalRecord(path))
      ..['stage'] = '$path.somewhere-else.db';
    await writeJournal(path, record2);
    await File('$path.somewhere-else.db').writeAsString('x');
    final found2 = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found2.creationReceipt.state, BootstrapItemState.malformed);
  });

  test('고립 tmp·깨진 journal은 거절한다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    await File('$path.publish-journal.tmp').writeAsString('partial');
    final orphan = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(orphan.creationReceipt.state, BootstrapItemState.malformed);
    await File('$path.publish-journal.tmp').delete();
    await writeJournal(path, {'format': 1, 'bogus': true});
    final broken = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(broken.creationReceipt.state, BootstrapItemState.malformed);
  });

  test('stage 읽기 실패는 없음이 아니라 unreadable이다', () async {
    // P2-6: 고정 stage 경로의 FileStat이 실패하면 stage 항목은 unreadable이지
    // absent가 아니다. 실제 파일시스템의 stat 실패는 notFound로 뭉개지므로
    // IOOverrides로 읽기 실패를 주입한다(주입은 이 시험에만 한정, 제품 무변경).
    final path = await seedCommunity(auth: false, contextActive: false);
    final found = await IOOverrides.runZoned(
      () async => inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath),
      statSync: (String p) {
        if (p == '$path.publish-stage') {
          throw const FileSystemException('injected stage read failure');
        }
        return Zone.root.run(() => FileStat.statSync(p));
      },
    );
    expect(found.creationReceipt.state, BootstrapItemState.unreadable);
    expect(found.activationTrace.state, BootstrapItemState.unreadable);
    expect(found.currentGenerationTrace.state, BootstrapItemState.unreadable);
  });

  test('journal 일반 읽기 실패는 없음이 아니라 unreadable이다', () async {
    // P2-6: journal 경로가 디렉터리라 읽기가 PathNotFound가 아닌 일반 예외로
    // 실패하면 journal 항목은 unreadable이지 absent가 아니다.
    final path = await seedCommunity(auth: false, contextActive: false);
    await Directory('$path.publish-journal').create();
    try {
      final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      expect(found.creationReceipt.state, BootstrapItemState.unreadable);
      expect(found.activationTrace.state, BootstrapItemState.unreadable);
      expect(found.currentGenerationTrace.state, BootstrapItemState.unreadable);
    } finally {
      await Directory('$path.publish-journal').delete();
    }
  });

  test('DB 열기는 단일 입구만 쓴다 (OWNER 직접 openDatabase 금지)', () async {
    // F6 격리: DB 열기는 `openAppDatabase` 한 곳으로만 간다(통합 뒤 fence
    // 자동 적용) — inspection의 `_openReadOnly`, reader·활성화 port의 직접
    // 호출. 직접 열기로 되돌리면 이 시험이 깨진다.
    final targets = <String>[
      'lib/services/control_bootstrap_inspection.dart',
      ...await Directory('lib/community')
          .list()
          .where((e) => e is File && e.path.endsWith('.dart'))
          .map((e) => e.path)
          .toList(),
    ];
    final direct = <String>[];
    for (final path in targets) {
      final source = await File(path).readAsString();
      final hits = RegExp(r'[^A-Za-z_.]openDatabase\s*\(').allMatches(source);
      if (hits.isNotEmpty) direct.add(path);
    }
    expect(direct, isEmpty, reason: '직접 openDatabase 호출이 남아 있다: $direct');
    final inspection = await File(
      'lib/services/control_bootstrap_inspection.dart',
    ).readAsString();
    expect(inspection, contains('_openReadOnly'));
    expect(inspection, contains('openAppDatabase(path, readOnly: true'));
  });

  test('열 수 없는 경로는 unreadable이다 (absent·crash 아님)', () async {
    // 읽기 권한 없는 파일은 존재하지만 열 수 없다: 판정은 unreadable이어야
    // 하지, 없음이거나 예외 전파가 아니다. fence 거절도 같은 경로로 온다.
    final path = '${dir.path}/unopenable-${DateTime.now().microsecondsSinceEpoch}.db';
    await File(path).writeAsString('x');
    await Process.run('chmod', ['000', path]);
    try {
      final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      expect(found.communityFileExists, isTrue);
      expect(found.dbIncarnation.state, BootstrapItemState.unreadable);
      expect(found.authority.state, BootstrapItemState.unreadable);
      expect(found.creationReceipt.state, BootstrapItemState.unreadable);
      expect(found.activationTrace.state, BootstrapItemState.unreadable);
      expect(found.currentGenerationTrace.state, BootstrapItemState.unreadable);
    } finally {
      await Process.run('chmod', ['644', path]);
    }
  });

  test('끊긴 게시는 열기로 재개하지 않는다', () async {    // 읽기만 한다: target을 만들거나 journal을 진행시키면 안 된다.
    // community 파일 자체는 없이 journal+stage만 둔다.
    final path = '${dir.path}/unopened-${DateTime.now().microsecondsSinceEpoch}.db';
    final record = journalRecord(path);
    await writeJournal(path, record);
    await File('$path.publish-stage').writeAsString('x');
    final before = await File('$path.publish-journal').readAsString();
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.communityFileExists, isFalse);
    expect(File(path).existsSync(), isFalse);
    expect(await File('$path.publish-journal').readAsString(), before);
    expect(await File('$path.publish-stage').readAsString(), 'x');
  });

  Future<void> seedMeta(String path, Map<String, String> entries) async {
    final db = await openDatabase(path, singleInstance: false);
    try {
      for (final e in entries.entries) {
        await db.insert(
          'meta',
          {'key': e.key, 'value': e.value},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    } finally {
      await db.close();
    }
  }

  // optlink-4.9 fail-first: 원 생성 write-ahead 기록의 보수 집계.
  // v2 receipt + 일치하는 record + 발행 기록이 있어야 present다.
  // record 없이 v2만 돌아온 복원(A)은 새 생성 승인이 아니다(malformed).
  Future<void> writeScopeRecord(
    String target, {
    required String op,
    String? installId,
  }) async {
    final resolved = await CreationScopeRecord.canonicalize(target);
    final file = await CreationScopeRecord.fileFor(
      resolved,
      scopeRoot: scopeRootPath,
    );
    await file.parent.create(recursive: true);
    await file.writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: op,
        logicalStore: resolved,
        stage: '$resolved.publish-stage',
        dbUuid: 'local-1',
        creator: 'test-main',
        operation: 'pre-choice-bootstrap',
        installationId: installId,
      ),
      flush: true,
    );
  }

  String v2Receipt(
    String target, {
    String op = 'op-scope-1',
    String? installId,
  }) =>
      jsonEncode({
        'v': 2,
        'creator': 'test-main',
        'operation': 'pre-choice-bootstrap',
        'created_at': '2026-11-16T00:00:00.000Z',
        'creationOperationId': op,
        'installationId': installId,
        'dbUuid': 'local-1',
        'logicalStore': target,
        'phase': 'PREPARED',
        'revision': 1,
        'activation': null,
      });

  test('v2+record+발행 기록이 일치하면 세 행이 present다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    // logicalStore는 실제 community 경로와 같아야 한다.
    await seedMeta(path, {'creation_receipt': v2Receipt(path)});
    await writeScopeRecord(path, op: 'op-scope-1');
    await writeJournal(path, journalRecord(path, phase: 'PUBLISHED'));
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.creationReceipt.state, BootstrapItemState.present);
    expect(found.activationTrace.state, BootstrapItemState.present);
    expect(found.currentGenerationTrace.state, BootstrapItemState.present);
  });

  test('record 없이 v2만 돌아온 복원은 새 생성 승인이 아니다', () async {
    // A: receipt만 돌아오고 원 기록이 없으면 malformed다(present 금지).
    // 오늘은 v2 자체가 안 읽혀서 같은 값으로 통과한다 — 구현 뒤에는
    // v2가 읽히면서도 record 없음으로 malformed여야 한다.
    final path = await seedCommunity(auth: false, contextActive: false);
    await seedMeta(path, {'creation_receipt': v2Receipt(path)});
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.creationReceipt.state, BootstrapItemState.malformed);
    expect(found.activationTrace.state, BootstrapItemState.malformed);
    expect(found.currentGenerationTrace.state, BootstrapItemState.malformed);
  });

  test('record 불일치 v2는 거절한다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    await seedMeta(path, {'creation_receipt': v2Receipt(path)});
    await writeScopeRecord(path, op: 'op-other');
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.creationReceipt.state, BootstrapItemState.malformed);
  });

  test('record 읽기 실패는 없음이 아니라 unreadable이다', () async {
    // record namespace 자체가 읽히지 않으면 부재로 뭉개지 않고 unreadable이다.
    // 시험 전용 격리 루트 아래에서만 chmod한다(공유 경로·seedCommunity 금지).
    final nested = await Directory('${dir.path}/iso-r5').create();
    final path = '${nested.path}/databases/c.db';
    await Directory(path).parent.create(recursive: true);
    final db = await openDatabase(path, singleInstance: false);
    await db.execute(
      'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    await db.insert('meta', {'key': 'local_dataset_id', 'value': 'local-1'});
    await db.insert('meta', {'key': 'creation_receipt', 'value': v2Receipt(path)});
    await db.close();
    final root = (await CreationScopeRecord.fileFor(
      await CreationScopeRecord.canonicalize(path),
      scopeRoot: scopeRootPath,
    ))
        .parent;
    await root.create(recursive: true);
    await Process.run('chmod', ['000', root.path]);
    try {
      final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      expect(found.creationReceipt.state, BootstrapItemState.unreadable);
      expect(found.activationTrace.state, BootstrapItemState.unreadable);
      expect(found.currentGenerationTrace.state, BootstrapItemState.unreadable);
    } finally {
      await Process.run('chmod', ['755', root.path]);
    }
  });

  test('일치하는 설치 ID만으로는 승인하지 않는다', () async {
    // 설치 ID는 거절 근거(F1 mismatch)일 뿐, 승인 근거가 아니다.
    // record 없이 v2만 있으면 설치 ID가 일치해도 malformed다.
    final path = await seedCommunity(auth: false, contextActive: false);
    await seedMeta(
      path,
      {'creation_receipt': v2Receipt(path, installId: 'inst-1')},
    );
    final found = await inspectControlBootstrapSources(
      communityPath: path,
      scopeRoot: scopeRootPath,
      installPort: () async =>
          const InstallationIdentityPresent('inst-1'),
    );
    expect(found.creationReceipt.state, BootstrapItemState.malformed);
  });

  test('설치 ID가 다르면 record·receipt가 일치해도 거절한다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    await seedMeta(
      path,
      {'creation_receipt': v2Receipt(path, installId: 'inst-A')},
    );
    await writeScopeRecord(path, op: 'op-scope-1', installId: 'inst-A');
    await writeJournal(path, journalRecord(path, phase: 'PUBLISHED'));
    final found = await inspectControlBootstrapSources(
      communityPath: path,
      scopeRoot: scopeRootPath,
      installPort: () async =>
          const InstallationIdentityPresent('inst-B'),
    );
    expect(found.creationReceipt.state, BootstrapItemState.malformed);
    expect(found.activationTrace.state, BootstrapItemState.malformed);
    expect(found.currentGenerationTrace.state, BootstrapItemState.malformed);
  });


  test('secure 동의 이력은 전 계정 raw로 읽는다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    FlutterSecureStorage.setMockInitialValues({
      'community_consent_history_v1:aaa': jsonEncode({'g1': true}),
      'community_consent_history_v1:bbb': jsonEncode({'g1': false}),
    });
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.secureConsentHistory.state, BootstrapItemState.present);
    expect(
      (found.secureConsentHistory.value as Map)['slots'],
      2,
    );
    // 무효 슬롯 하나면 전체가 malformed다.
    FlutterSecureStorage.setMockInitialValues({
      'community_consent_history_v1:aaa': jsonEncode({'g1': true}),
      'community_consent_history_v1:bbb': 'broken',
    });
    final bad = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(bad.secureConsentHistory.state, BootstrapItemState.malformed);
    // 키가 하나도 없으면 absent다.
    FlutterSecureStorage.setMockInitialValues({});
    final none = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(none.secureConsentHistory.state, BootstrapItemState.absent);
  });

  test('secure 단일 키는 없음만 absent다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    FlutterSecureStorage.setMockInitialValues({
      'community_pending_login_v1': 'pending-1',
      'community_connection_v1': '',
    });
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.securePendingLogin.state, BootstrapItemState.present);
    // 빈 값은 없음이 아니다.
    expect(found.secureConnection.state, BootstrapItemState.malformed);
    expect(found.secureConsumedCallback.state, BootstrapItemState.absent);
  });

  test('secure 세션 대기는 {scope,value} 모양만 positive다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    FlutterSecureStorage.setMockInitialValues({
      'community_v3_session_wait_abc': jsonEncode({
        'scope': 's',
        'value': {'remoteUnknown': 'x'},
      }),
    });
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.secureSessionWait.state, BootstrapItemState.present);
    expect(found.secureSessionRejected.state, BootstrapItemState.absent);
    FlutterSecureStorage.setMockInitialValues({
      'community_v3_session_rejected_abc': 'not-json',
    });
    final bad = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(bad.secureSessionRejected.state, BootstrapItemState.malformed);
  });

  test('prefs 공유 접근 6키는 상태로 읽는다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'community_gate_cache_v1',
      jsonEncode({'state': 'ok'}),
    );
    await prefs.setInt('community_server_consent_lock', 7);
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.prefsSharedAccess.state, BootstrapItemState.present);
    final states = found.prefsSharedAccess.value as Map;
    expect(states['community_gate_cache_v1'], 'present');
    expect(states['community_server_consent_lock'], 'present');
    expect(states['community_access_revision_v1'], 'absent');
    // 무효 캐시는 없음이 아니다.
    await prefs.setString('community_processing_identity_v1', '{broken');
    final bad = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(bad.prefsSharedAccess.state, BootstrapItemState.malformed);
  });

  test('meta 접근 6키는 상태로 읽는다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    await seedMeta(path, {
      'revoke_pending': 'op-9',
      'access_denial_revision_v1': '3',
      'work_generation': '0',
    });
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.metaAccess.state, BootstrapItemState.present);
    final states = found.metaAccess.value as Map;
    expect(states['revoke_pending'], 'present');
    expect(states['access_denial_revision_v1'], 'present');
    expect(states['work_generation'], 'absent');
    expect(states['sharing_capture_origin_v1'], 'absent');
    // 숫자가 아닌 세대는 malformed다.
    await seedMeta(path, {'source_generation': 'many'});
    final bad = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(bad.metaAccess.state, BootstrapItemState.malformed);
  });

  test('검사는 secure·prefs·파일을 바꾸지 않는다', () async {    final path = await seedCommunity(auth: false, contextActive: false);
    await seedMeta(path, {'revoke_pending': 'op-9'});
    FlutterSecureStorage.setMockInitialValues({
      'community_consent_history_v1:aaa': jsonEncode({'g1': true}),
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'community_gate_cache_v1',
      jsonEncode({'state': 'ok'}),
    );
    const secure = FlutterSecureStorage();
    final beforeSecure = await secure.readAll();
    final beforePrefs = Map<String, Object?>.fromEntries(
      (await SharedPreferences.getInstance())
          .getKeys()
          .map((k) => MapEntry(k, prefs.get(k))),
    );
    final beforeFiles = Directory(dir.path).listSync().map((e) => e.path).toSet();
    await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(await secure.readAll(), beforeSecure);
    final afterPrefs = Map<String, Object?>.fromEntries(
      (await SharedPreferences.getInstance())
          .getKeys()
          .map((k) => MapEntry(k, prefs.get(k))),
    );
    expect(afterPrefs, beforePrefs);
    expect(
      Directory(dir.path).listSync().map((e) => e.path).toSet(),
      beforeFiles,
    );
  });

  test('파일 교환 흔적은 형제 artefacts로 읽는다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    await LocalDbService.db;
    await LocalDbService.closeDb();
    final support = await Directory.systemTemp.createTemp('sr_acr_empty_');
    addTearDown(() async {
      if (await support.exists()) await support.delete(recursive: true);
    });
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _SupportPaths(support.path);
    final personalPath = await LocalDbService.getDbPath();
    final parent = Directory(personalPath).parent;
    final base = personalPath.split(Platform.pathSeparator).last;
    final exchangeJson = '${parent.path}/$base.exchange.json';
    final exchangeGood = '${parent.path}/$base.exchange-good-op-1.db';
    final preBackup = '${parent.path}/$base.pre_v17.1234567890.bak';
    try {
      final found0 = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      expect(found0.fileExchange.state, BootstrapItemState.absent);
      await File(exchangeJson).writeAsString('{}');
      final found1 = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      expect(found1.fileExchange.state, BootstrapItemState.present);
      expect(
        (found1.fileExchange.value as Map)['artifacts'],
        1,
      );
      // 자동 업그레이드 백업은 패턴이 달라서 닿지 않는다.
      await File(preBackup).writeAsString('x');
      final found2 = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      expect(
        (found2.fileExchange.value as Map)['artifacts'],
        1,
        reason: 'pre_v 백업은 교환 흔적이 아니다',
      );
      // exchange-good artefacts도 같은 묶음이다.
      await File(exchangeGood).writeAsString('x');
      final found3 = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      expect(
        (found3.fileExchange.value as Map)['artifacts'],
        2,
      );
    } finally {
      PathProviderPlatform.instance = previous;
      for (final p in [exchangeJson, exchangeGood, preBackup]) {
        final f = File(p);
        if (await f.exists()) await f.delete();
      }
    }
  });

  test('leases는 역할로 분류한다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    final db = await openDatabase(path, singleInstance: false);
    await db.execute(
      'CREATE TABLE leases (name TEXT PRIMARY KEY, owner TEXT NOT NULL, until TEXT NOT NULL)',
    );
    Future<void> lease(String name) => db.insert('leases', {
      'name': name,
      'owner': 'o',
      'until': '2099-01-01T00:00:00.000Z',
    });
    final empty = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(empty.sharedLeases.state, BootstrapItemState.absent);
    await lease('personal_sync');
    await lease('rebuild');
    final personal = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(
      personal.sharedLeases.state,
      BootstrapItemState.absent,
      reason: '개인 동작 lease는 공유 흔적이 아니다',
    );
    await lease('consent-catchup');
    final shared = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(shared.sharedLeases.state, BootstrapItemState.present);
    expect((shared.sharedLeases.value as Map)['shared'], 1);
    expect((shared.sharedLeases.value as Map)['personal'], 2);
    await lease('mystery-lease');
    final unknown = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(unknown.sharedLeases.state, BootstrapItemState.malformed);
    await db.close();
  });

  test('dataset 교환 묶음은 초기값을 neutral로 본다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    await seedMeta(path, {
      'dataset_history': '[]',
      'next_revision': '1',
    });
    await LocalDbService.db;
    await LocalDbService.closeDb();
    final found = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(found.datasetExchange.state, BootstrapItemState.absent);
    await seedMeta(path, {
      'dataset_history': jsonEncode([
        {'dataset_id': 'old'},
      ]),
      'next_revision': '4',
    });
    final advanced = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(advanced.datasetExchange.state, BootstrapItemState.present);
    final states = advanced.datasetExchange.value as Map;
    expect(states['community'], 'present');
    expect(states['personal'], 'absent');
    // 무효한 세대 값은 malformed다.
    await seedMeta(path, {'next_revision': 'many'});
    final bad = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(bad.datasetExchange.state, BootstrapItemState.malformed);
    await seedMeta(path, {'next_revision': '4'});
    final personal2 = await LocalDbService.db;
    await personal2.insert('sync_meta', {
      'key': 'pc_import_current:ds-1',
      'value': 'source-rebuild-2026-10-11.1',
    });
    await personal2.insert('sync_meta', {
      'key': LocalDbService.legacyResetMetaKey,
      'value': jsonEncode({'at': 't'}),
    });
    await LocalDbService.closeDb();
    final personal3 = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(personal3.datasetExchange.state, BootstrapItemState.present);
    // 빈 표시·깨진 영수증은 malformed다.
    final personal4 = await LocalDbService.db;
    await personal4.insert(
      'sync_meta',
      {'key': 'pc_import_current:ds-1', 'value': ''},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await LocalDbService.closeDb();
    final badPersonal = await inspectControlBootstrapSources(
      communityPath: path,
      scopeRoot: scopeRootPath,
    );
    expect(badPersonal.datasetExchange.state, BootstrapItemState.malformed);
    // 빈 표시·깨진 영수증도 malformed다.
    await seedMeta(path, {'next_revision': '4'});
    final personal5 = await LocalDbService.db;
    await personal5.insert(
      'sync_meta',
      {'key': 'pc_import_current:ds-1', 'value': ''},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await personal5.insert(
      'sync_meta',
      {'key': LocalDbService.legacyResetMetaKey, 'value': '{broken'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await LocalDbService.closeDb();
    final badPersonal2 = await inspectControlBootstrapSources(
      communityPath: path,
      scopeRoot: scopeRootPath,
    );
    expect(badPersonal2.datasetExchange.state, BootstrapItemState.malformed);
  });

  test('writer secure enumeration failure leaves bootstrap evidence unreadable', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    final platform = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = _OptionsGatedPlatform()
      ..failReadAll = true;
    addTearDown(() => FlutterSecureStoragePlatform.instance = platform);

    final result = await inspectControlBootstrapSources(
      communityPath: path,
      scopeRoot: scopeRootPath,
    );
    expect(result.secureSession.state, BootstrapItemState.unreadable);
    expect(result.inventoryUnclassified.state, BootstrapItemState.unreadable);
  });

  test('producer projection preserves the ordinary bootstrap residue', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    await seedMeta(path, {'raw_backfill_unstick': '2026-10-22.1'});
    final inspected = await inspectControlBootstrapSources(
      communityPath: path,
      scopeRoot: scopeRootPath,
    );
    expect(inspected.inventoryUnclassified.state, BootstrapItemState.malformed);
    expect(inspected.producerInventory.sharedJournal.name, 'present');
    expect(inspected.producerInventory.unclassified.name, 'absent');
  });

  test('미분류 잔여는 거절이다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    final clean = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(clean.inventoryUnclassified.state, BootstrapItemState.absent);
    final db = await openDatabase(path, singleInstance: false);
    await db.execute('CREATE TABLE mystery_feature (id INTEGER)');
    await db.insert('meta', {'key': 'mystery_flag', 'value': '1'});
    await db.close();
    final dirty = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(dirty.inventoryUnclassified.state, BootstrapItemState.malformed);
    final unknown = dirty.inventoryUnclassified.value as Map;
    expect((unknown['tables'] as List), contains('mystery_feature'));
    expect(unknown['meta'], 1);
    FlutterSecureStorage.setMockInitialValues({
      'community_mystery_key': 'x',
    });
    final secure = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
    expect(secure.inventoryUnclassified.state, BootstrapItemState.malformed);
  });

  test('계정 변경 복구 artefacts도 교환 흔적이다', () async {
    final path = await seedCommunity(auth: false, contextActive: false);
    await LocalDbService.db;
    await LocalDbService.closeDb();
    final support = await Directory.systemTemp.createTemp('sr_acr_');
    addTearDown(() async {
      if (await support.exists()) await support.delete(recursive: true);
    });
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _SupportPaths(support.path);
    try {
      final before = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      expect(before.fileExchange.state, BootstrapItemState.absent);
      final opDir = Directory(
        '${support.path}/account-change-recovery/11111111-2222-4333-8444-555555555555',
      );
      await opDir.create(recursive: true);
      await File('${opDir.path}/backup.db').writeAsString('x');
      final after = await inspectControlBootstrapSources(communityPath: path, scopeRoot: scopeRootPath);
      expect(after.fileExchange.state, BootstrapItemState.present);
    } finally {
      PathProviderPlatform.instance = previous;
    }
  });
}

class _SupportPaths extends PathProviderPlatform with MockPlatformInterfaceMixin {
  _SupportPaths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}
