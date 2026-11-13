// Explicitly run on the host; this file is not an Android entry point.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite/sqflite.dart' show Sqflite;
import 'package:safetyreport/services/local_db_service.dart';

import '../../integration_test/support/restore_gate_data.dart';
import '../../integration_test/support/restore_gate_seed.dart';
import '../../integration_test/support/restore_gate_v264_schema.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    temp = Directory.systemTemp.createTempSync('restore-gate-data-');
    await databaseFactory.setDatabasesPath(temp.path);
    SharedPreferences.setMockInitialValues({});
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    temp.deleteSync(recursive: true);
  });

  for (final sourceVersion in [17, 18]) {
    test(
      'v$sourceVersion product migration matches explicit expectation; corruptions fail',
      () async {
        final path = '${temp.path}/v$sourceVersion.db';
        var db = await openDatabase(path, singleInstance: false);
        for (final ddl in v264PersonalDdl) {
          if (sourceVersion == 17 && ddl.contains('report_detail_raw')) {
            continue;
          }
          await db.execute(ddl);
        }
        final columns = {
          for (final c in await db.rawQuery('PRAGMA table_info(reports)'))
            c['name'] as String,
        };
        for (var i = 0; i < 12; i++) {
          await db.insert(
            'reports',
            checkedGateReportRow(
              gateReportRow(i),
              columns,
              schemaVersion: sourceVersion,
            ),
          );
        }
        await db.setVersion(sourceVersion);
        final original = await snapshotGateDb(db);
        await db.close();
        final expectedPath = '$path.expected';
        await File(path).copy(expectedPath);
        final expectedDb = await openDatabase(
          expectedPath,
          singleInstance: false,
        );
        await applyGateLegacyExpectation(expectedDb, LocalDbService.dbVersion);
        final expected = await snapshotGateDb(expectedDb);
        await expectedDb.close();

        if (sourceVersion == 17) await LocalDbService.migrate17To18(path);
        await LocalDbService.migrate18To19(path);
        db = await openDatabase(path, singleInstance: false);
        final actual = await snapshotGateDb(db);
        expect(diffGateSnapshots(expected, actual), isEmpty);
        expect(
          diffGateSnapshots(original, actual),
          isNotEmpty,
          reason:
              'removing the explicit expectation reproduces the old false failure',
        );
        for (final column in gateV19Columns) {
          expect(
            Sqflite.firstIntValue(
              await db.rawQuery('SELECT COUNT("$column") FROM reports'),
            ),
            0,
          );
        }
        await db.update(
          'reports',
          {'담당자': 'lost old value'},
          where: 'ID = ?',
          whereArgs: ['G00000'],
        );
        expect(
          diffGateSnapshots(expected, await snapshotGateDb(db)),
          isNotEmpty,
        );
        await db.update(
          'reports',
          {'보완_첨부사진': ''},
          where: 'ID = ?',
          whereArgs: ['G00001'],
        );
        expect(
          diffGateSnapshots(expected, await snapshotGateDb(db)),
          isNotEmpty,
        );
        await db.close();
      },
    );
  }

  test(
    'current product schema and synthetic columns agree, including attachment values',
    () async {
      final db = await LocalDbService.db;
      final columns = {
        for (final c in await db.rawQuery('PRAGMA table_info(reports)'))
          c['name'] as String,
      };
      await fillGateDb(
        db,
        withDetailRaw: true,
        schemaVersion: LocalDbService.dbVersion,
      );
      await requireGateSeedCoverage(db);
      final baseline = await snapshotGateDb(db);
      for (final column in columns) {
        expect(
          Sqflite.firstIntValue(
            await db.rawQuery('SELECT COUNT("$column") FROM reports'),
          ),
          greaterThan(0),
          reason: column,
        );
      }
      for (final column in gateV19Columns) {
        expect(
          Sqflite.firstIntValue(
            await db.rawQuery(
              'SELECT COUNT(*) FROM reports WHERE "$column" IS NULL',
            ),
          ),
          greaterThan(0),
        );
        expect(
          Sqflite.firstIntValue(
            await db.rawQuery(
              'SELECT COUNT(*) FROM reports WHERE "$column" = ?',
              [''],
            ),
          ),
          greaterThan(0),
        );
        expect(
          Sqflite.firstIntValue(
            await db.rawQuery('SELECT MAX(length("$column")) FROM reports'),
          ),
          greaterThan(10000),
        );
      }
      await db.execute('UPDATE reports SET 보완_첨부사진 = NULL, 보완_첨부파일 = NULL');
      expect(diffGateSnapshots(baseline, await snapshotGateDb(db)), isNotEmpty);
      expect(
        () => checkedGateReportRow(gateReportRow(1), {
          ...columns,
          'future_column',
        }, schemaVersion: 19),
        throwsStateError,
      );
      final incomplete = gateReportRow(1)..remove('보완_첨부파일');
      expect(
        () => checkedGateReportRow(incomplete, columns, schemaVersion: 19),
        throwsStateError,
      );
    },
  );

  test(
    'coverage fails for any unseeded column, even in an empty new table',
    () async {
      final db = await openDatabase(
        inMemoryDatabasePath,
        singleInstance: false,
      );
      await db.execute('CREATE TABLE reports (ID TEXT, value TEXT)');
      await db.insert('reports', {'ID': 'fake', 'value': ''});
      await requireGateSeedCoverage(db);
      await db.execute('ALTER TABLE reports ADD COLUMN future TEXT');
      await expectLater(requireGateSeedCoverage(db), throwsStateError);
      await db.update('reports', {'future': '한글'});
      await requireGateSeedCoverage(db);
      await db.execute('CREATE TABLE new_table (id INTEGER)');
      await expectLater(requireGateSeedCoverage(db), throwsStateError);
      await db.close();
    },
  );
}
