import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/models/report_coordinates.dart';
import 'package:safetyreport/models/report_map.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const latitude = 37.123456789;
const longitude = 127.987654321;
const address = '예시시 예시구 같은 주소';
const coordinates = (latitude: latitude, longitude: longitude);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    directory = Directory.systemTemp.createTempSync('sr_map_coordinates_');
    await databaseFactory.setDatabasesPath(directory.path);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    directory.deleteSync(recursive: true);
  });

  Future<void> seed() async {
    final db = await LocalDbService.db;
    for (var i = 0; i < 10; i++) {
      await db.insert('reports', {
        'ID': 'same-$i',
        '신고번호': 'COORD-$i',
        '위반장소': address,
        '위도': latitude,
        '경도': longitude,
        'category': 'traffic',
        '답변일': '2026-01-01',
      });
    }
    for (final entry in <String, List<Object?>>{
      'near-lat': [latitude + 1e-7, longitude],
      'near-lng': [latitude, longitude + 1e-7],
      'missing': [null, null],
      'partial': [latitude, null],
      'invalid-lat': [91.0, longitude],
      'invalid-lng': [latitude, 181.0],
      'text': ['invalid', longitude],
    }.entries) {
      await db.insert('reports', {
        'ID': entry.key,
        '신고번호': entry.key,
        '위반장소': address,
        '위도': entry.value[0],
        '경도': entry.value[1],
        'category': 'traffic',
        '답변일': '2026-01-01',
      });
    }
  }

  test('좌표 SQL 목록은 같은 주소의 1e-7 차이·없음·무효 좌표를 제외한다', () async {
    await seed();
    final page = await LocalDbService.getReportPage(
      filter: const ReportFilter(coordinates: coordinates),
    );
    expect(page.total, 10);
    expect(page.reports.map((r) => r.id).toSet(), {
      for (var i = 0; i < 10; i++) 'same-$i',
    });
  });

  test('주소 목록은 좌표와 무관하게 같은 주소 전체를 유지한다', () async {
    await seed();
    final page = await LocalDbService.getReportPage(
      filter: const ReportFilter(location: address),
    );
    expect(page.total, 17);
  });

  test('단일좌표 지도 핀은 AVG 오차 없이 저장 좌표로 목록과 일치한다', () async {
    await seed();
    final payload = ReportMapPayload.fromJson(
      await LocalDbService.computeReportMapStats(
        bounds: [
          latitude - 1e-9,
          longitude - 1e-9,
          latitude + 1e-9,
          longitude + 1e-9,
        ],
        zoom: 18,
      ),
    );
    final point = payload.points.single;
    expect(point.isCluster, isFalse);
    expect(reportCoordinates(point.lat, point.lng), coordinates);
    final page = await LocalDbService.getReportPage(
      filter: ReportFilter(
        coordinates: reportCoordinates(point.lat, point.lng),
      ),
    );
    expect(page.total, point.total);
    expect(point.total, 10);
  });

  test('미세 좌표 차이가 섞인 지도 셀은 계속 cluster다', () async {
    await seed();
    final payload = ReportMapPayload.fromJson(
      await LocalDbService.computeReportMapStats(),
    );
    expect(payload.points.single.isCluster, isTrue);
    expect(payload.meta.geocodedReports, 12);
    expect(payload.points.single.total, 12);
  });

  test('메모리 필터도 원좌표 쌍을 사용하고 무효 좌표를 제외한다', () {
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    const filter = ReportFilter(coordinates: coordinates);
    Report report(double? lat, double? lng) => Report.fromJson({
      'ID': 'example',
      '신고번호': 'example',
      '위반장소': address,
      '위도': lat,
      '경도': lng,
    });
    expect(
      provider.matchesFilter(report(latitude, longitude), filter: filter),
      isTrue,
    );
    for (final pair in [
      [latitude + 1e-7, longitude],
      [latitude, longitude + 1e-7],
      [null, null],
      [latitude, null],
      [91.0, longitude],
      [double.nan, longitude],
      [latitude, double.infinity],
    ]) {
      expect(
        provider.matchesFilter(report(pair[0], pair[1]), filter: filter),
        isFalse,
      );
      expect(reportCoordinates(pair[0], pair[1]) == coordinates, isFalse);
    }
  });

  test('좌표 조건은 복사·동등성·조회 식별자·칩 해제를 지원한다', () {
    const filter = ReportFilter(coordinates: coordinates);
    expect(filter.isEmpty, isFalse);
    expect(filter.copyWith(), filter);
    expect(filter.hashCode, filter.copyWith().hashCode);
    expect(
      filter,
      isNot(
        const ReportFilter(
          coordinates: (latitude: latitude + 1e-7, longitude: longitude),
        ),
      ),
    );
    expect(filter.toSearchJson()['coordinates'], {
      'latitude': latitude,
      'longitude': longitude,
    });
    expect(filter.activeConditions.single.field, ReportFilterField.coordinates);
    expect(filter.without(ReportFilterField.coordinates), const ReportFilter());
    expect(
      const ReportFilter().toSearchJson().containsKey('coordinates'),
      isFalse,
    );
  });

  test('지도 라벨은 기본 켜짐이며 끄기·켜기가 새 Provider에 복원된다', () async {
    final first = ReportProvider();
    final second = ReportProvider();
    final third = ReportProvider();
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    addTearDown(third.dispose);
    await first.init();
    expect(first.showMapAddressLabels, isTrue);
    await first.setShowMapAddressLabels(false);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(AppPrefsKeys.showMapAddressLabels), isFalse);
    await second.init();
    expect(second.showMapAddressLabels, isFalse);
    await second.setShowMapAddressLabels(true);
    await third.init();
    expect(third.showMapAddressLabels, isTrue);
  });
}
