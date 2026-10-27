import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/staging/seed_fixture.dart';
import '../support/kakao_owner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  if (!isStagingBuild) {
    test('production cannot seed a staging database', () async {
      await expectLater(seedStagingFixture(), throwsStateError);
    });
    return;
  }
  late Directory dir;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_staging_seed_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
  });
  tearDown(() async {
    await LocalDbService.closeDb();
    await dir.delete(recursive: true);
  });
  test(
    'staging fixture is bounded, complete and idempotent without official HTTP',
    () async {
      await seedStagingFixture();
      await seedStagingFixture();
      final db = await LocalDbService.db;
      expect(
        (await db.rawQuery('SELECT COUNT(*) n FROM reports')).single['n'],
        10,
      );
      expect(
        (await db.rawQuery(
          'SELECT COUNT(*) n FROM report_detail_raw',
        )).single['n'],
        10,
      );
      expect(
        (await db.query(
          'sync_meta',
          where: 'key=?',
          whereArgs: [stagingFixtureMarker],
        )).single['value'],
        'complete',
      );
    },
  );
  test('unmarked nonempty database is never adopted as test input', () async {
    final db = await LocalDbService.db;
    await stampOwner(db);
    await db.insert('reports', {'ID': 'untrusted-row', 'category': 'traffic'});
    await expectLater(seedStagingFixture(), throwsStateError);
    expect(
      (await db.rawQuery('SELECT COUNT(*) n FROM reports')).single['n'],
      1,
    );
  });
}
