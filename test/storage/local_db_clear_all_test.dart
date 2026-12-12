import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show Sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _mobileTables = [
  'reports',
  'report_raw',
  'report_detail_raw',
  'report_override',
  'duplicate_decision',
  'geocode_cache',
  'duplicate_member',
  'duplicate_group',
  'sync_meta',
];

Future<void> _resetDb() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm']) {
    final sidecar = File('$path$ext');
    if (sidecar.existsSync()) await sidecar.delete();
  }
}

/// 모바일 9개 표에 각각 최소 한 행씩 넣는다.
Future<void> _insertRowsIntoEveryTable(Database db) async {
  await db.insert('reports', {'ID': 'a', '신고번호': 'R-001'});
  await db.insert('report_raw', {
    'ID': 'a',
    'raw_content': 'x',
    'raw_type': 'json',
    'saved_at': 1,
  });
  await db.insert('report_detail_raw', {
    'ID': 'a',
    'raw_zlib': Uint8List.fromList([1, 2, 3]),
    'raw_sha256': 'sha',
    'raw_size': 3,
    'fetched_at': '2026-01-01',
    'source': 'test',
  });
  await db.insert('report_override', {
    'ID': 'a',
    'column_name': '처리상태',
    'value': '수용',
    'updated_at': 1,
  });
  await db.insert('duplicate_decision', {
    'group_id': 'g',
    'status': 'confirmed_duplicate',
    'representative_mode': 'auto',
    'apply_globally': 1,
    'updated_at': 1,
  });
  await db.insert('geocode_cache', {
    '주소정규화': 'addr',
    '상태': 'ok',
  });
  await db.insert('duplicate_group', {
    'group_id': 'g',
    'fingerprint': 'f',
    'match_type': 'plate',
    'status': 'confirmed_duplicate',
  });
  await db.insert('duplicate_member', {
    'group_id': 'g',
    'report_id': 'a',
    'report_number': 'R-001',
    'category': 'traffic',
  });
  await db.insert('sync_meta', {'key': 'last_sync', 'value': '1'});
}

Future<Map<String, int>> _countEveryTable(Database db) async {
  final counts = <String, int>{};
  for (final table in _mobileTables) {
    counts[table] =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM "$table"'),
        ) ??
        0;
  }
  return counts;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDbDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDbDir = Directory.systemTemp.createTempSync('sr_clear_all_');
    await databaseFactory.setDatabasesPath(tempDbDir.path);
  });

  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (tempDbDir.existsSync()) tempDbDir.deleteSync(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await _resetDb();
  });

  tearDown(() async {
    await LocalDbService.closeDb();
  });

  test('clearAll empties all nine mobile tables', () async {
    final db = await LocalDbService.db;
    await _insertRowsIntoEveryTable(db);
    expect(
      (await _countEveryTable(db)).values.every((count) => count > 0),
      isTrue,
    );

    await LocalDbService.clearAll();

    expect(await _countEveryTable(db), {
      for (final table in _mobileTables) table: 0,
    });
  });

  test('seedPlayReviewDemo drops previous overrides and duplicate decisions', () async {
    await LocalDbService.seedPlayReviewDemo();
    var db = await LocalDbService.db;
    await db.insert('report_override', {
      'ID': 'demo-DEMO-0001',
      'column_name': '처리상태',
      'value': '수용',
      'updated_at': 1,
    });
    await db.insert('duplicate_decision', {
      'group_id': 'old-group',
      'status': 'confirmed_duplicate',
      'representative_mode': 'auto',
      'apply_globally': 1,
      'updated_at': 1,
    });

    await LocalDbService.seedPlayReviewDemo();
    db = await LocalDbService.db;

    expect(
      Sqflite.firstIntValue(
        await db.rawQuery('SELECT COUNT(*) FROM report_override'),
      ),
      0,
    );
    expect(
      Sqflite.firstIntValue(
        await db.rawQuery('SELECT COUNT(*) FROM duplicate_decision'),
      ),
      0,
    );
  });
}
