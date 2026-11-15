// D228/D244/D246 OWNER intake reader (D) fail-first.
// 실제 저장소에서 OwnerLegacyIntake 10키를 엄격 판독: present/absent/
// unreadable/malformed. 읽기 실패를 absent로 낮추지 않는다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _kept = '66666666-6666-4666-8666-666666666666';

RecoveryIntakeReadStatus _read(Map<String, RecoveryIntakeReadStatus> m, String k) => m[k]!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late String personalPath;
  late Directory docsDir;
  late Directory recoveryRoot;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_legacy_intake_');
    await databaseFactory.setDatabasesPath(dir.path);
    docsDir = await Directory('${dir.path}/docs').create();
    recoveryRoot = await Directory('${dir.path}/recovery').create();
  });

  tearDownAll(() async => dir.delete(recursive: true));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await LocalDbService.closeDb().catchError((_) {});
    personalPath = await LocalDbService.getDbPath();
    final f = File(personalPath);
    if (await f.exists()) await f.delete();
    final db = await databaseFactory.openDatabase(personalPath);
    await db.execute(
      'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT)',
    );
    await db.close();
  });

  tearDown(() async {
    await LocalDbService.closeDb().catchError((_) {});
  });

  /// v2.7.5 모양 community.db: base표 전부 + 중립 meta + D250 중립 행.
  Future<String> seedClean({String? incarnation}) async {
    final path =
        '${dir.path}/community-${DateTime.now().microsecondsSinceEpoch}.db';
    final db = await databaseFactory.openDatabase(path);
    await db.execute('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
    await db.execute(
      'CREATE TABLE context (id INTEGER PRIMARY KEY CHECK (id = 1), state TEXT NOT NULL, contributor_fingerprint TEXT, connection_id TEXT, writer_epoch INTEGER, dataset_key TEXT, consent_grant_id TEXT, policy_version TEXT, consent_text_sha256 TEXT, source_app TEXT, source_mode TEXT, verified_at TEXT, inactive_reason TEXT)',
    );
    for (final t in [
      'source_journal (event_id TEXT PRIMARY KEY)',
      'outbox (event_id TEXT PRIMARY KEY)',
      'report_latest (a TEXT)',
      'report_latest_staging (a TEXT)',
      'detail_status (a TEXT)',
      'upload_runs (run_id TEXT PRIMARY KEY)',
      'schedule_runs (a TEXT)',
      'leases (name TEXT PRIMARY KEY, owner TEXT NOT NULL, until TEXT NOT NULL)',
      'rebuild_jobs (run_id TEXT PRIMARY KEY)',
      'rebuild_items (run_id TEXT NOT NULL)',
      'upload_control (scope TEXT PRIMARY KEY)',
    ]) {
      await db.execute('CREATE TABLE IF NOT EXISTS $t');
    }
    await db.insert('meta', {'key': 'schema_version', 'value': '5'});
    await db.insert('meta', {
      'key': 'local_dataset_id',
      'value': 'local-test-dataset',
    });
    await db.insert('meta', {'key': 'next_revision', 'value': '1'});
    await db.insert('meta', {'key': 'dataset_history', 'value': '[]'});
    if (incarnation != null) {
      await db.insert('meta', {'key': 'db_incarnation', 'value': incarnation});
    }
    await db.insert('context', {'id': 1, 'state': 'inactive', 'inactive_reason': 'mode_unselected'});
    await db.close();
    SharedPreferences.setMockInitialValues({
      'community_gate_cache_v1': jsonEncode({
        'state': 'mode_unselected',
        'owner': null,
        'last_success_at': null,
        'verified_at': 0,
      }),
    });
    return path;
  }

  Future<OwnerLegacyIntake> read(String communityPath) =>
      OwnerLegacyIntakeReader(
        personalDbPath: personalPath,
        documentsDir: docsDir.path,
        accountRecoveryRoot: recoveryRoot,
      ).read(communityPath);

  test('D228 clean: 10키 전부 absent, incarnation null', () async {
    final intake = await read(await seedClean());
    expect(intake.reads.keys.toSet(), hasLength(10));
    for (final v in intake.reads.values) {
      expect(v, RecoveryIntakeReadStatus.absent);
    }
    expect(intake.incarnation, isNull);
  });

  test('D246: db_incarnation 원값 present + incarnation', () async {
    final intake = await read(await seedClean(incarnation: _kept));
    expect(
      _read(intake.reads, 'canonicalUuid'),
      RecoveryIntakeReadStatus.present,
    );
    expect(intake.incarnation, _kept);
    for (final k in intake.reads.keys.where((k) => k != 'canonicalUuid')) {
      expect(intake.reads[k], RecoveryIntakeReadStatus.absent, reason: k);
    }
  });

  test('Q1: context 행 없음은 trace', () async {
    final path = await seedClean();
    final db = await databaseFactory.openDatabase(path);
    await db.delete('context');
    await db.close();
    final intake = await read(path);
    expect(
      _read(intake.reads, 'sharedContext'),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('context 중립 이유 밖의 값은 trace (P2-1a 경계)', () async {
    Future<RecoveryIntakeReadStatus> withReason(String? reason) async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      await db.update(
        'context',
        {'state': 'inactive', 'inactive_reason': reason},
        where: 'id = 1',
      );
      await db.close();
      return _read((await read(path)).reads, 'sharedContext');
    }

    // 중립 3종만 absent.
    expect(await withReason('mode_unselected'), RecoveryIntakeReadStatus.absent);
    expect(await withReason('demo_mode'), RecoveryIntakeReadStatus.absent);
    expect(
      await withReason('gate:kakao_required'),
      RecoveryIntakeReadStatus.absent,
    );
    // 그 밖(사용·알 수 없음)은 흔적. neutralReasons 넓히기 변이를 죽인다.
    expect(await withReason('active'), RecoveryIntakeReadStatus.present);
    expect(await withReason('gate:ok'), RecoveryIntakeReadStatus.present);
    expect(await withReason(null), RecoveryIntakeReadStatus.present);
  });

  test('활성 context·신원 컬럼은 trace', () async {
    final path = await seedClean();
    final db = await databaseFactory.openDatabase(path);
    await db.update('context', {
      'state': 'active',
      'connection_id': 'c1',
    }, where: 'id = 1');
    await db.close();
    final intake = await read(path);
    expect(
      _read(intake.reads, 'sharedContext'),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('게이트 ok·모르는 상태는 trace, kakao_required 중립은 absent', () async {
    Future<RecoveryIntakeReadStatus> gateCache(String state) async {
      final path = await seedClean();
      SharedPreferences.setMockInitialValues({
        'community_gate_cache_v1': jsonEncode({
          'state': state,
          'owner': null,
          'last_success_at': null,
          'verified_at': 1,
        }),
      });
      return _read((await read(path)).reads, 'sharedAccessEvidence');
    }

    expect(await gateCache('ok'), RecoveryIntakeReadStatus.present);
    expect(await gateCache('no_such_state'), RecoveryIntakeReadStatus.present);
    expect(await gateCache('kakao_required'), RecoveryIntakeReadStatus.absent);
  });

  test('denial 중립 pair여도 revoke·세대·귀속 흔적은 trace (P1)', () async {
    Future<RecoveryIntakeReadStatus> withExtras(Map<String, String> extra) async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      await db.insert('meta', {
        'key': 'access_explicit_denial_v1',
        'value': 'kakao_required',
      });
      await db.insert('meta', {'key': 'access_denial_revision_v1', 'value': '3'});
      for (final e in extra.entries) {
        await db.insert('meta', {'key': e.key, 'value': e.value});
      }
      await db.close();
      SharedPreferences.setMockInitialValues({
        'community_access_revision_v1': 3,
      });
      return _read((await read(path)).reads, 'sharedAccessEvidence');
    }

    expect(await withExtras({}), RecoveryIntakeReadStatus.absent);
    for (final extra in [
      {'revoke_pending': '1'},
      {'work_generation': '7'},
      {'source_generation': '7'},
      {'sharing_capture_origin_v1': 'x'},
    ]) {
      expect(
        await withExtras(extra),
        RecoveryIntakeReadStatus.present,
        reason: '$extra',
      );
    }
  });

  test('denial pair 불일치는 trace', () async {
    Future<RecoveryIntakeReadStatus> withPair(
      String? denial,
      String? metaRev,
      Object? prefsRev,
    ) async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      if (denial != null) {
        await db.insert('meta', {
          'key': 'access_explicit_denial_v1',
          'value': denial,
        });
      }
      if (metaRev != null) {
        await db.insert('meta', {
          'key': 'access_denial_revision_v1',
          'value': metaRev,
        });
      }
      await db.close();
      final init = <String, Object>{};
      if (prefsRev != null) init['community_access_revision_v1'] = prefsRev;
      SharedPreferences.setMockInitialValues(init);
      return _read((await read(path)).reads, 'sharedAccessEvidence');
    }

    // 중립: kakao_required + 같은 10진 정수 pair.
    expect(
      await withPair('kakao_required', '3', 3),
      RecoveryIntakeReadStatus.absent,
    );
    // pair 깨짐은 trace.
    expect(
      await withPair('kakao_required', '3', 4),
      RecoveryIntakeReadStatus.present,
    );
    expect(
      await withPair('consent_required', '3', 3),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('secure session·consent 기록은 어떤 모양도 trace, pending/callback은 중립', () async {
    Future<RecoveryIntakeReadStatus> secure(Map<String, String> values) async {
      FlutterSecureStorage.setMockInitialValues(values);
      return _read((await read(await seedClean())).reads, 'sharedAccessEvidence');
    }

    expect(
      await secure({'community_session_v1': jsonEncode({'a': 1})}),
      RecoveryIntakeReadStatus.present,
    );
    expect(
      await secure({'community_consent_history_v1:x': jsonEncode({'g': 1})}),
      RecoveryIntakeReadStatus.present,
    );
    expect(
      await secure({'community_pending_login_v1': 'pending-1'}),
      RecoveryIntakeReadStatus.absent,
    );
    expect(
      await secure({'community_consumed_callback_v1': 'ab12'}),
      RecoveryIntakeReadStatus.absent,
    );
  });

  test('secure 연결 기록은 sharedContext trace', () async {
    FlutterSecureStorage.setMockInitialValues({'community_connection_v1': 'c'});
    final intake = await read(await seedClean());
    expect(
      _read(intake.reads, 'sharedContext'),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('secure 빈 값은 malformed', () async {
    FlutterSecureStorage.setMockInitialValues({'community_session_v1': ''});
    final intake = await read(await seedClean());
    expect(
      _read(intake.reads, 'sharedAccessEvidence'),
      RecoveryIntakeReadStatus.malformed,
    );
  });

  test('SQL 흔적 행 하나면 해당 키 present', () async {
    Future<RecoveryIntakeReadStatus> withRow(
      String sql,
      List<Object?> args,
      String key,
    ) async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      await db.rawInsert(sql, args);
      await db.close();
      return _read((await read(path)).reads, key);
    }

    expect(
      await withRow('INSERT INTO source_journal (event_id) VALUES (?)', ['e1'], 'sharedJournal'),
      RecoveryIntakeReadStatus.present,
    );
    expect(
      await withRow('INSERT INTO outbox (event_id) VALUES (?)', ['e1'], 'sharedJournal'),
      RecoveryIntakeReadStatus.present,
    );
    expect(
      await withRow(
        'INSERT INTO leases (name, owner, until) VALUES (?,?,?)',
        ['upload', 'o', 'u'],
        'recoveryHistory',
      ),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('personal phase·pending·공유변경은 trace', () async {
    Future<Map<String, RecoveryIntakeReadStatus>> setup({
      String? phase,
      String? pending,
      String? sharedChange,
    }) async {
      final pdb = await databaseFactory.openDatabase(personalPath);
      if (phase != null) {
        await pdb.insert('sync_meta', {
          'key': 'official_account_change_phase_v1',
          'value': phase,
        });
      }
      if (pending != null) {
        await pdb.insert('sync_meta', {
          'key': 'official_account_change_pending',
          'value': pending,
        });
      }
      await pdb.close();
      final path = await seedClean();
      if (sharedChange != null) {
        final db = await databaseFactory.openDatabase(path);
        await db.insert('meta', {
          'key': 'official_account_change_shared_scope_v1',
          'value': sharedChange,
        });
        await db.close();
      }
      return (await read(path)).reads;
    }

    var reads = await setup(phase: jsonEncode({'stage': 'ready'}));
    expect(
      _read(reads, 'personalAccountChangePhase'),
      RecoveryIntakeReadStatus.present,
    );
    reads = await setup(pending: 'p1');
    expect(
      _read(reads, 'personalAccountChangePending'),
      RecoveryIntakeReadStatus.present,
    );
    reads = await setup(sharedChange: jsonEncode({'change_id': 'c'}));
    expect(
      _read(reads, 'personalAccountChangePending'),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('표 읽기 실패 분류: 소실이 아니면 unreadable, absent 아님 (P2-1b)', () {
    // 순수 분류기 직접 단언 — 실제 DB의 일반 읽기 실패는 재현 불가하므로
    // 결정 자체를 여기서 죽이고, 파일 단위 손상은 아래 시험이 지킨다.
    // 분류기는 오류의 문자열(드라이버 메시지)만 본다.
    final noSuch = StateError('no such table: foo (code 1 SQLITE_ERROR)');
    final io = StateError('disk I/O error (code 10 SQLITE_IOERR)');
    expect(
      classifyIntakeTableReadError(noSuch, base: true),
      RecoveryIntakeReadStatus.malformed,
    );
    expect(
      classifyIntakeTableReadError(noSuch, base: false),
      RecoveryIntakeReadStatus.absent,
    );
    // 일반 실패를 absent로 낮추는 변이를 죽인다.
    expect(
      classifyIntakeTableReadError(io, base: true),
      RecoveryIntakeReadStatus.unreadable,
    );
    expect(
      classifyIntakeTableReadError(io, base: false),
      RecoveryIntakeReadStatus.unreadable,
    );
    expect(
      classifyIntakeTableReadError(StateError('x'), base: false),
      RecoveryIntakeReadStatus.unreadable,
    );
  });

  test('base표 소실은 malformed, 파손 파일은 community 전체 unreadable', () async {
    var path = await seedClean();
    var db = await databaseFactory.openDatabase(path);
    await db.execute('DROP TABLE outbox');
    await db.close();
    expect(
      _read((await read(path)).reads, 'sharedJournal'),
      RecoveryIntakeReadStatus.malformed,
    );

    path = await seedClean();
    await File(path).writeAsBytes([0, 1, 2, 3, 4, 5, 6, 7]);
    final intake = await read(path);
    for (final k in [
      'canonicalUuid',
      'sharedJournal',
      'sharedReceipt',
      'sharedContext',
      'sharedAuthAuthority',
      'sharedAccessEvidence',
      'exchangeHistory',
      'recoveryHistory',
    ]) {
      expect(_read(intake.reads, k), RecoveryIntakeReadStatus.unreadable);
    }
  });

  test('파일 교환 흔적·알 수 없는 표는 trace/malformed', () async {
    final exchange = File('$personalPath.exchange.json');
    await exchange.writeAsString('{}');
    try {
      final intake = await read(await seedClean());
      expect(
        _read(intake.reads, 'exchangeHistory'),
        RecoveryIntakeReadStatus.present,
      );
    } finally {
      await exchange.delete();
    }

    final path = await seedClean();
    final db = await databaseFactory.openDatabase(path);
    await db.execute('CREATE TABLE mystery_v275 (a TEXT)');
    await db.close();
    final intake2 = await read(path);
    expect(
      _read(intake2.reads, 'recoveryHistory'),
      RecoveryIntakeReadStatus.malformed,
    );
  });

  test('커뮤니티 파일 없음은 community 키 unreadable·개인 키 독립', () async {
    // 키별 독립: community.db 없이는 community 기반 부분을 증명할 수 없지만,
    // 온전히 개인 기반인 phase 키는 그대로 absent다. pending 키는 community
    // meta(shared_change)도 포함하므로 unreadable이다.
    final intake = await read('${dir.path}/no-such.db');
    for (final k in [
      'canonicalUuid',
      'sharedJournal',
      'sharedReceipt',
      'sharedContext',
      'sharedAuthAuthority',
      'sharedAccessEvidence',
      'exchangeHistory',
      'recoveryHistory',
      'personalAccountChangePending',
    ]) {
      expect(_read(intake.reads, k), RecoveryIntakeReadStatus.unreadable);
    }
    expect(
      _read(intake.reads, 'personalAccountChangePhase'),
      RecoveryIntakeReadStatus.absent,
    );
    expect(intake.incarnation, isNull);
  });

  test('meta 비문자열 값·키는 malformed (조용히 absent 금지, P3)', () async {
    // meta.value는 TEXT NOT NULL이라 정상 경로로는 문자열만 들어간다.
    // 비문자열 행은 외래·파손 DB에서만 나오므로 affinity를 풀어 흉내낸다.
    Future<String> looseMetaDb() async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      await db.execute('ALTER TABLE meta RENAME TO meta_old');
      await db.execute('CREATE TABLE meta (key ANY, value ANY)');
      await db.execute('INSERT INTO meta SELECT key, value FROM meta_old');
      await db.execute('DROP TABLE meta_old');
      await db.close();
      return path;
    }

    Future<RecoveryIntakeReadStatus> withMetaRow(
      Object key,
      Object value,
      String readKey,
    ) async {
      final path = await looseMetaDb();
      final db = await databaseFactory.openDatabase(path);
      await db.insert('meta', {'key': key, 'value': value});
      await db.close();
      return _read((await read(path)).reads, readKey);
    }

    // 문자열이 아닌 값은 그 키의 malformed다.
    expect(
      await withMetaRow('revoke_pending', 123, 'sharedAccessEvidence'),
      RecoveryIntakeReadStatus.malformed,
    );
    // 문자열이 아닌 키는 분류 불가 잔여 → malformed.
    var path = await looseMetaDb();
    var db = await databaseFactory.openDatabase(path);
    await db.insert('meta', {'key': 123, 'value': 'x'});
    await db.close();
    expect(
      _read((await read(path)).reads, 'recoveryHistory'),
      RecoveryIntakeReadStatus.malformed,
    );
  });
  test('깨진 db_incarnation·게이트 JSON은 malformed', () async {
    var intake = await read(await seedClean(incarnation: 'not-a-uuid'));
    expect(
      _read(intake.reads, 'canonicalUuid'),
      RecoveryIntakeReadStatus.malformed,
    );
    expect(intake.incarnation, isNull);

    // seedClean이 prefs를 중립값으로 덮으므로 깨진 값을 그 뒤에 둔다.
    final brokenPath = await seedClean();
    SharedPreferences.setMockInitialValues({
      'community_gate_cache_v1': '{broken',
    });
    intake = await read(brokenPath);
    expect(
      _read(intake.reads, 'sharedAccessEvidence'),
      RecoveryIntakeReadStatus.malformed,
    );
  });
}
