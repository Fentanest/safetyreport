// The rebuild completion proof hashes a whole reports row. REAL coordinate
// columns are doubles, which the shared canonicalJson() contract refuses; the
// proof encoder must spell them exactly and deterministically instead.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/capture/rebuild_helpers.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'a reports row with REAL coordinates produces a stable, value-sensitive proof',
    () async {
      final dir = await Directory.systemTemp.createTemp('rebuild-proof-');
      const id = 'coord-report-1';
      try {
        databaseFactory = databaseFactoryFfi;
        await databaseFactory.setDatabasesPath(dir.path);
        SharedPreferences.setMockInitialValues({});
        final raw = prepareRawDetail({
          'result': {'C_NO': id, 'C_A_CONTENTS': '좌표가 있는 신고'},
        });
        await LocalDbService.upsertReport(
          Report.fromJson({'ID': id, '위도': 37.5, '경도': 127.1}),
          'other',
          '',
          rawDetail: RawDetailUpsert(
            zlib: compressRawDetail(raw.canonical),
            sha256: raw.sha256,
            size: raw.canonical.length,
            fetchedAt: '2026-12-03T00:00:00.000Z',
            source: 'rebuild',
          ),
        );
        final db = await LocalDbService.db;
        final row = (await db.query(
          'reports',
          where: 'ID=?',
          whereArgs: [id],
        )).single;
        expect(row['위도'], isA<double>());
        expect(row['경도'], isA<double>());

        final proof = await readRebuildPersonalCommit(db, id);
        expect(proof['report_sha256'], matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(
          (await readRebuildPersonalCommit(db, id))['report_sha256'],
          proof['report_sha256'],
          reason: '같은 행은 같은 해시',
        );

        await db.update(
          'reports',
          {'경도': 127.2},
          where: 'ID=?',
          whereArgs: [id],
        );
        expect(
          (await readRebuildPersonalCommit(db, id))['report_sha256'],
          isNot(proof['report_sha256']),
          reason: '경도가 바뀌면 해시도 바뀐다',
        );
      } finally {
        await LocalDbService.closeDb();
        await dir.delete(recursive: true);
      }
    },
  );
}
