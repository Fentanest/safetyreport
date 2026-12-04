import 'dart:io';
import 'package:excel/excel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/excel_export_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/duplicate_projection_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/kakao_owner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  useTestKakaoAccount();
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('supplement-storage-');
    await databaseFactory.setDatabasesPath(dir.path);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    await stampOwner(await LocalDbService.db);
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  Future<Map<String, List<Map<String, Object?>>>> snapshot(
    Database db,
  ) async => {
    for (final row in await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name != 'android_metadata' ORDER BY name",
    ))
      row['name'] as String: await db.query(
        row['name'] as String,
        orderBy: 'rowid',
      ),
  };

  for (final version in [17, 18]) {
    test(
      'v$version migration preserves all existing tables/values and adds NULL columns',
      () async {
        final db = await LocalDbService.db;
        await db.insert('reports', {
          'ID': 'old',
          'category': 'traffic',
          '첨부사진': 'original\nphoto',
          '첨부파일': '',
          '신고내용': '합성\n본문',
        });
        await db.insert('report_override', {
          'ID': 'old',
          'column_name': '위반장소',
          'value': '수정값',
          'updated_at': 123,
        });
        await db.execute('DROP VIEW IF EXISTS reports_effective');
        await db.execute('ALTER TABLE reports DROP COLUMN 보완_첨부사진');
        await db.execute('ALTER TABLE reports DROP COLUMN 보완_첨부파일');
        if (version == 17) await db.execute('DROP TABLE report_detail_raw');
        await db.setVersion(version);
        final before = await snapshot(db);
        final path = await LocalDbService.getDbPath();
        await LocalDbService.closeDb();
        final opened = await LocalDbService.db;
        expect(await opened.getVersion(), 19);
        final after = await snapshot(opened);
        for (final table in before.keys) {
          final actual = [
            for (final row in after[table]!)
              Map<String, Object?>.from(row)
                ..remove('보완_첨부사진')
                ..remove('보완_첨부파일'),
          ];
          expect(actual, before[table], reason: table);
        }
        final row = (await opened.query('reports')).single;
        expect(row['보완_첨부사진'], isNull);
        expect(row['보완_첨부파일'], isNull);
        final backup = File(path).parent
            .listSync()
            .whereType<File>()
            .where((f) => f.path.startsWith('$path.before_v19.'))
            .last;
        final old = await openDatabase(
          backup.path,
          readOnly: true,
          singleInstance: false,
        );
        expect(await old.getVersion(), 18);
        expect(
          (await old.rawQuery(
            'PRAGMA table_info(reports)',
          )).map((r) => r['name']),
          isNot(contains('보완_첨부사진')),
        );
        await old.close();
      },
    );
  }

  for (final withColumns in [false, true]) {
    test(
      'Mobile backup/restore preserves all columns, NULL, empty, newlines (extra=$withColumns)',
      () async {
        final imported = await LocalDbService.db;
        await stampOwner(imported);
        for (var i = 0; i < 3; i++) {
          final value = [
            null,
            '',
            'https://example.invalid/한글.jpg\nhttps://example.invalid/2.mp4',
          ][i];
          await imported.insert('reports', {
            'ID': 'p$i',
            'category': 'traffic',
            '신고번호': 'SPP-$i',
            '처리상태': '수용',
            '종결여부': 'Y',
            '위도': 37.25,
            'synced_at': 123,
            '첨부사진': '원본\n사진',
            '담당자': i == 0 ? null : '',
            '보완_첨부사진': withColumns ? value : null,
            '보완_첨부파일': withColumns ? value : null,
          });
        }
        await imported.insert('sync_meta', {
          'key': 'synthetic-key',
          'value': '메타\n값',
        });
        await DuplicateProjectionService.refreshDuplicateGroups(imported);
        final before = await snapshot(imported);
        final backupPath = '${dir.path}/backup-$withColumns.db';
        await LocalDbService.exportBackup(backupPath);
        await restoreFreshDb(backupPath);
        final after = await snapshot(await LocalDbService.db);
        // 복원이 설계상 더하는 것은 새 개인 세대 한 행뿐이다(이슈 152). 나머지는 값·형식 그대로다.
        final metaAfter = after['sync_meta']!;
        final generationRows = metaAfter
            .where((r) => r['key'] == 'rebuild_v2:gen')
            .toList();
        expect(generationRows, hasLength(1));
        expect(generationRows.single['value'], isA<String>());
        final restored = {
          ...after,
          'sync_meta': [
            for (final r in metaAfter)
              if (r['key'] != 'rebuild_v2:gen' &&
                  !'${r['key']}'.startsWith('rebuild_v2:exempt:'))
                r,
          ],
        };
        expect(restored, before);
      },
    );
  }

  test(
    'supplement-only change is tracked, survives full reads and workbook export',
    () async {
      final base = Report.fromJson({
        'ID': 'new',
        'category': 'traffic',
        '신고일': DateTime.now().toIso8601String(),
        '첨부사진': 'original.jpg',
      });
      await LocalDbService.upsertReport(base, 'traffic', '');
      final changed = base.copyWith(
        supplementPhotos:
            'https://example.invalid/first.jpg\nhttps://example.invalid/second.jpg',
        supplementFiles: 'https://example.invalid/a.mp4',
      );
      final saved = await LocalDbService.upsertReport(changed, 'traffic', '');
      expect(saved.changed, isTrue);
      expect(
        (await LocalDbService.upsertReport(changed, 'traffic', '')).changed,
        isFalse,
      );
      final rows = await (await LocalDbService.db).query('reports');
      final read = Report.fromJson(rows.single);
      expect(read.supplementPhotos, changed.supplementPhotos);
      expect(read.attachedPhotos, 'original.jpg');
      final bytes = await ExcelExportService.buildWorkbookBytes(
        excludeWithdraw: false,
      );
      final sheet = Excel.decodeBytes(bytes).tables['교통위반']!;
      final headers = sheet.rows.first
          .map((c) => c?.value?.toString())
          .toList();
      final values = sheet.rows[1].map((c) => c?.value?.toString()).toList();
      expect(values[headers.indexOf('보완_첨부사진')], changed.supplementPhotos);
      expect(values[headers.indexOf('보완_첨부파일')], changed.supplementFiles);
    },
  );
}
