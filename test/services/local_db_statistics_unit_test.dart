import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Report _report(
  String id,
  String number, {
  required double latitude,
  required double longitude,
  String location = '서울특별시 강서구 마곡동 1',
}) => Report(
  id: id,
  reportNumber: number,
  name: '(자동차·교통위반) 신호위반',
  date: '2026-01-01',
  responseDate: '2026-01-03',
  agency: '서울특별시 강서경찰서 교통과',
  manager: '김담당',
  status: '수용',
  result: '답변완료',
  fineInfo: '과태료 40,000원',
  penaltyPoints: '',
  carNumber: '12가1111',
  law: '도로교통법 제5조',
  location: location,
  latitude: latitude,
  longitude: longitude,
  occurrenceDate: '2025-12-30',
  occurrenceTime: '08:00',
  reportContent: '신고합니다',
  processContent: '처리 내용',
);

Future<void> _upsert(Report report) => LocalDbService.upsertReport(
  report,
  'traffic',
  '자동차·교통위반-신호위반',
  rawContent: '',
);

Future<void> _resetDb() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm']) {
    final sidecar = File('$path$ext');
    if (sidecar.existsSync()) await sidecar.delete();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDbDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDbDir = Directory.systemTemp.createTempSync('sr_stats_unit_');
    await databaseFactory.setDatabasesPath(tempDbDir.path);
  });

  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (tempDbDir.existsSync()) tempDbDir.deleteSync(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await _resetDb();
    await _upsert(_report('a', 'R-001', latitude: 37.50, longitude: 127.00));
    await _upsert(_report('b', 'R-002', latitude: 37.51, longitude: 127.01));
    await _upsert(
      _report(
        'c',
        'R-003',
        latitude: 35.10,
        longitude: 129.00,
        location: '부산광역시 해운대구 우동 1',
      ),
    );
  });

  tearDown(() async {
    await LocalDbService.closeDb();
  });

  group('computeReportMapStats bounds', () {
    test('rejects bounds with the wrong length', () async {
      await expectLater(
        LocalDbService.computeReportMapStats(bounds: [37.0, 127.0, 38.0]),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            '잘못된 지도 범위',
          ),
        ),
      );
    });

    test('rejects NaN and infinite bounds', () async {
      await expectLater(
        LocalDbService.computeReportMapStats(
          bounds: [double.nan, 127.0, 38.0, 128.0],
        ),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        LocalDbService.computeReportMapStats(
          bounds: [37.0, 127.0, double.infinity, 128.0],
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('rejects min >= max bounds', () async {
      await expectLater(
        LocalDbService.computeReportMapStats(
          bounds: [38.0, 127.0, 37.0, 128.0],
        ),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        LocalDbService.computeReportMapStats(
          bounds: [37.0, 128.0, 38.0, 128.0],
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('default bounds aggregate nearby reports into one cell', () async {
      final map = await LocalDbService.computeReportMapStats();
      final meta = map['meta'] as Map<String, dynamic>;
      expect(meta['point_mode'], 'spatial_cells');
      expect(meta['viewport_reports'], 3);
      expect(meta['rendered_cells'], 1);
      expect((map['points'] as List).length, 1);
    });

    test('custom bounds keep only the reports inside the viewport', () async {
      final map = await LocalDbService.computeReportMapStats(
        bounds: [37.0, 126.5, 38.0, 127.5],
      );
      final meta = map['meta'] as Map<String, dynamic>;
      expect(meta['rendered_cells'], 1);
      expect(meta['viewport_reports'], 2);
      expect(meta['total_reports'], 3);
      final point = (map['points'] as List).single as Map<String, dynamic>;
      expect(point['total'], 2);
    });
  });

  test('map cache is invalidated after a write', () async {
    final before = await LocalDbService.computeReportMapStats();
    expect(
      (before['meta'] as Map<String, dynamic>)['total_reports'],
      3,
    );
    await _upsert(_report('d', 'R-004', latitude: 37.52, longitude: 127.02));
    final after = await LocalDbService.computeReportMapStats();
    expect((after['meta'] as Map<String, dynamic>)['total_reports'], 4);
    expect((after['meta'] as Map<String, dynamic>)['viewport_reports'], 4);
  });

  test('readDataStamp changes after a write', () async {
    final before = await LocalDbService.readDataStamp();
    await _upsert(_report('e', 'R-005', latitude: 37.53, longitude: 127.03));
    expect(await LocalDbService.readDataStamp(), isNot(before));
  });
}
