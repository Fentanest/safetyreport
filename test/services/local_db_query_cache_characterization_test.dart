import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/models/report_filter.dart';
import 'package:safetyreport/models/report_sort.dart';
import 'package:safetyreport/services/duplicate_projection_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Report reportFor(
  String id,
  String number, {
  required String status,
  required String result,
  required String responseDate,
  required String carNumber,
  String fineInfo = '',
  String location = '',
  double? latitude,
  double? longitude,
}) => Report(
  id: id,
  reportNumber: number,
  name: '(자동차·교통위반) 신호위반',
  date: '2025-12-30',
  responseDate: responseDate,
  agency: '서울특별시 강서경찰서 교통과',
  manager: '김담당',
  status: status,
  result: result,
  fineInfo: fineInfo,
  penaltyPoints: '',
  carNumber: carNumber,
  law: '도로교통법 제5조',
  location: location,
  latitude: latitude,
  longitude: longitude,
  occurrenceDate: '2026-09-01',
  occurrenceTime: '08:00',
  reportContent: '신고합니다',
  processContent: '처리 내용',
);

Future<void> upsert(Report report, {String rawContent = ''}) =>
    LocalDbService.upsertReport(
      report,
      'traffic',
      '자동차·교통위반-신호위반',
      rawContent: rawContent,
    );

Future<void> resetDb() async {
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
    tempDbDir = Directory.systemTemp.createTempSync('sr_localdb_char_');
    await databaseFactory.setDatabasesPath(tempDbDir.path);
  });

  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (tempDbDir.existsSync()) tempDbDir.deleteSync(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await resetDb();
    await upsert(
      reportFor(
        'a',
        'R-001',
        status: '수용',
        result: '답변완료',
        responseDate: '2026-01-03',
        carNumber: '12가1111',
        fineInfo: '과태료 40,000원',
        location: '서울특별시 강서구 마곡동 1',
        latitude: 37.5,
        longitude: 127.0,
      ),
      rawContent: '같은 내용',
    );
    await upsert(
      reportFor(
        'b',
        'R-002',
        status: '진행',
        result: '진행',
        responseDate: '',
        carNumber: '34나2222',
      ),
    );
    await upsert(
      reportFor(
        'c',
        'R-003',
        status: '일부수용',
        result: '답변완료',
        responseDate: '2026-01-01',
        carNumber: '12가1111',
        fineInfo: '범칙금 20,000원',
        location: '서울특별시 강서구 마곡동 1',
        latitude: 37.5,
        longitude: 127.0,
      ),
      rawContent: '같은 내용',
    );
    await upsert(
      reportFor(
        'd',
        'R-004',
        status: '불수용',
        result: '답변완료',
        responseDate: '2026-01-02',
        carNumber: '56다3333',
        location: '서울특별시 강서구 등촌동 2',
        latitude: 32.5,
        longitude: 127.2,
      ),
    );
  });

  tearDown(() async {
    await LocalDbService.closeDb();
  });

  test('summary and map values before and after override and insert', () async {
    final summary = await LocalDbService.computeSummary();
    expect(summary.total, 4);
    expect(summary.acceptCount, 1);
    expect(summary.partialCount, 1);
    expect(summary.rejectCount, 1);
    expect(summary.withdrawCount, 0);
    expect(summary.watchlistTotal ?? 0, 0);

    final map = await LocalDbService.computeReportMapStats();
    final meta = map['meta'] as Map<String, dynamic>;
    expect(meta['total_reports'], 4);
    expect(meta['geocoded_reports'], 3);
    expect(meta['missing_reports'], 0);
    expect(meta['address_groups'], 2);
    expect(meta['current_year'], 'all');
    expect(meta['selected_category'], 'all');
    expect(meta['dedupe_mode'], 'raw');
    expect(meta['pin_basis'], 'coords');
    final points = (map['points'] as List).cast<Map<String, dynamic>>();
    expect(points.length, 2);
    expect(points[0]['total'], 2);
    expect(points[0]['lat'], 37.5);
    expect(points[0]['lng'], 127.0);
    expect(points[1]['total'], 1);
    expect(points[1]['lat'], 32.5);
    expect(points[1]['lng'], 127.2);

    final beforeStamp = await LocalDbService.readDataStamp();
    expect(
      await LocalDbService.updateEditableRecord('a', {'처리상태': '불수용'}),
      isTrue,
    );
    expect(await LocalDbService.readDataStamp(), isNot(beforeStamp));

    final overridden = await LocalDbService.computeSummary();
    expect(overridden.total, 4);
    expect(overridden.acceptCount, 0);
    expect(overridden.partialCount, 1);
    expect(overridden.rejectCount, 2);
    final editable = await LocalDbService.getEditableRecord('a');
    expect(editable!['처리상태'], '불수용');

    final overriddenMap = await LocalDbService.computeReportMapStats();
    expect((overriddenMap['meta'] as Map<String, dynamic>)['total_reports'], 4);
    final overriddenPoints = (overriddenMap['points'] as List)
        .cast<Map<String, dynamic>>();
    expect(overriddenPoints[0]['total'], 2);
    expect(
      (overriddenPoints[0]['status_breakdown'] as List)
          .map((e) => e['label'])
          .toSet(),
      {'불수용', '일부수용'},
    );

    await LocalDbService.updateEditableRecord('a', {'처리상태': '수용'});
    final restored = await LocalDbService.computeSummary();
    expect(restored.acceptCount, 1);
    expect(restored.rejectCount, 1);
    expect(await LocalDbService.getSiteValuesOfEditedFields('a'), isEmpty);

    await upsert(
      reportFor(
        'e',
        'R-005',
        status: '수용',
        result: '답변완료',
        responseDate: '2026-01-04',
        carNumber: '78라4444',
        location: '서울특별시 강서구 화곡동 3',
        latitude: 37.6,
        longitude: 127.1,
      ),
    );
    final inserted = await LocalDbService.computeSummary();
    expect(inserted.total, 5);
    expect(inserted.acceptCount, 2);
    final insertedMap = await LocalDbService.computeReportMapStats();
    final insertedMeta = insertedMap['meta'] as Map<String, dynamic>;
    expect(insertedMeta['total_reports'], 5);
    expect(insertedMeta['geocoded_reports'], 4);
    final insertedPoints = (insertedMap['points'] as List)
        .cast<Map<String, dynamic>>();
    expect(insertedPoints.length, 2);
    expect(insertedPoints[0]['total'], 3);
  });

  test('filter and sort results are stable', () async {
    final filtered = await LocalDbService.getReportPage(
      filter: const ReportFilter(statuses: ['수용']),
    );
    expect(filtered.total, 1);
    expect(filtered.reports.map((r) => r.id), ['a']);

    final byCar = await LocalDbService.getReportPage(
      filter: const ReportFilter(carNumber: '12가1111'),
    );
    expect(byCar.total, 2);
    expect(byCar.reports.map((r) => r.id), ['c', 'a']);

    final sorted = await LocalDbService.getReportPage(
      sort: const ReportSort(
        field: ReportSortField.responseDate,
        ascending: true,
      ),
    );
    expect(sorted.total, 4);
    expect(sorted.reports.map((r) => r.id), ['c', 'd', 'a', 'b']);

    final paged = await LocalDbService.getReportPage(pageSize: 2, page: 1);
    expect(paged.total, 4);
    expect(paged.reports.map((r) => r.id), ['b', 'a']);

    final year = await LocalDbService.getReportPage(answerYear: '2026');
    expect(year.total, 3);
  });

  test('synced_at tracked keys are locked', () {
    expect(LocalDbService.syncedAtTrackedKeysForTest, const [
      '처리상태',
      '차량번호',
      '위반법규',
      '범칙금_과태료',
      '벌점',
      '처리기관',
      '처리기관코드',
      '담당자',
      '답변일',
      '발생일자',
      '발생시각',
      '위반장소',
      '종결여부',
      '신고내용',
      '처리내용',
      '지도',
      '첨부사진',
      '첨부파일',
      '보완_첨부사진',
      '보완_첨부파일',
      'category',
      'entry_value',
      '보완횟수',
      '보완_미응답',
      '보완_요청자',
      '보완_요청일시',
      '보완_완료일시',
      '보완_요청_내용',
      '보완_신고자_의견',
    ]);
  });

  test('duplicate decision write bumps the data stamp and persists', () async {
    final db = await LocalDbService.db;
    await DuplicateProjectionService.refreshDuplicateGroups(db);
    final groups = await DuplicateProjectionService.getDuplicateGroups(db);
    expect(groups.length, 1);
    expect(groups.single.memberCount, 2);
    final before = await LocalDbService.readDataStamp();
    expect(
      await DuplicateProjectionService.updateDuplicateGroup(
        db,
        groups.single.groupId,
        duplicateStatus: 'confirmed_duplicate',
        representativeMode: 'manual',
        representativeId: 'a',
        note: '확인',
      ),
      isTrue,
    );
    expect(await LocalDbService.readDataStamp(), isNot(before));
    final decision = (await db.query(
      'duplicate_decision',
      where: 'group_id = ?',
      whereArgs: [groups.single.groupId],
    )).single;
    expect(decision['status'], 'confirmed_duplicate');
    expect(decision['representative_mode'], 'manual');
    expect(decision['representative_id'], 'a');
    expect(decision['note'], '확인');
  });
}
