import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/report_map.dart';
import 'package:safetyreport/models/search_filter_layout.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/report_map_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/performance_trace.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:safetyreport/widgets/search_filter_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/pump_until.dart';

class _NoLocation extends ReportMapLocationGateway {
  @override
  Future<bool> isPermissionGranted() async => false;

  @override
  Future<LocationPermission> requestPermission() async =>
      LocationPermission.denied;

  @override
  Future<bool> isServiceEnabled() async => true;

  @override
  Future<Position?> getLastKnownPosition() async => null;

  @override
  Future<bool> openLocationSettings() async => true;

  @override
  Future<bool> openAppSettings() async => true;
}

final _transparentPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

class _BlankTiles extends TileProvider {
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) =>
      MemoryImage(_transparentPng);
}

ReportMapPoint _point(String address, {int total = 1}) => ReportMapPoint(
  lat: 37.5,
  lng: 127.03,
  address: address,
  region: '',
  total: total,
  statusBreakdown: const [],
  dispositionBreakdown: const [],
  agencyBreakdown: const [],
  categoryBreakdown: const [],
);

ReportMapPayload _payloadWith(String address) => ReportMapPayload(
  points: [_point(address, total: 2)],
  meta: ReportMapMeta(
    availableYears: const ['2026'],
    currentYear: 'all',
    selectedCategory: 'all',
    dedupeMode: 'raw',
    pinBasis: 'coords',
    totalReports: 2,
    geocodedReports: 2,
    missingReports: 0,
    addressGroups: 1,
    agencyCount: 1,
  ),
);

ReportMapPayload _emptyPayload() => ReportMapPayload(
  points: const [],
  meta: ReportMapMeta(
    availableYears: const ['2026'],
    currentYear: 'all',
    selectedCategory: 'all',
    dedupeMode: 'raw',
    pinBasis: 'coords',
    totalReports: 0,
    geocodedReports: 0,
    missingReports: 0,
    addressGroups: 0,
    agencyCount: 0,
  ),
);

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    directory = Directory.systemTemp.createTempSync('sr_map_filter_');
    await databaseFactory.setDatabasesPath(directory.path);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SearchFilterLayoutStore.resetCache();
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    directory.deleteSync(recursive: true);
  });

  Future<void> seed() async {
    final db = await LocalDbService.db;
    final rows = <Map<String, Object?>>[
      {
        'ID': 'a',
        '신고번호': 'R-1',
        '차량번호': '11가1111',
        '처리상태': '수용',
        '처리기관': '서울특별시',
        '위반장소': '서울 강남구',
        '담당자': '김',
        // 표시문구 검색(인용부호 포함) 회귀용.
        '신고내용': "현장'확인",
        '위도': 37.5,
        '경도': 127.0,
        'category': 'traffic',
        '답변일': '2025-03-01',
      },
      {
        'ID': 'b',
        '신고번호': 'R-2',
        '차량번호': '11가1111',
        '처리상태': '불수용',
        '처리기관': '부산광역시',
        '위반장소': '부산 해운대구',
        '담당자': '이',
        '위도': 35.1,
        '경도': 129.1,
        'category': 'traffic',
        '답변일': '2026-04-01',
      },
      {
        'ID': 'c',
        '신고번호': 'R-3',
        '차량번호': '22나2222',
        '처리상태': '수용',
        '처리기관': '서울특별시',
        '위반장소': '서울 강남구',
        '담당자': '김',
        '위도': 37.5,
        '경도': 127.0,
        'category': 'traffic',
        '답변일': '2026-04-02',
      },
      {
        'ID': 'd',
        '신고번호': 'R-4',
        '차량번호': '33다3333',
        '처리상태': '처리중',
        '처리기관': '서울특별시',
        '위반장소': '서울 서초구',
        '담당자': '박',
        '위도': 37.4,
        '경도': 127.1,
        'category': 'traffic',
        '답변일': '2025-01-01',
      },
      {
        'ID': 'e',
        '신고번호': 'R-5',
        '차량번호': '44라4444',
        '처리상태': '수용',
        '처리기관': '서울특별시',
        '위반장소': '서울 종로구',
        '담당자': '김',
        'category': 'traffic',
        '답변일': '2026-05-01',
      },
      {
        'ID': 'f',
        '신고번호': 'R-6',
        '차량번호': '55마5555',
        '처리상태': '수용',
        '처리기관': '부산광역시',
        '위반장소': '부산 중구',
        '담당자': '이',
        'category': 'traffic',
        '답변일': '2026-05-02',
      },
    ];
    for (final row in rows) {
      await db.insert('reports', row);
    }
  }

  int pointTotal(Map<String, dynamic> result) => (result['points'] as List)
      .fold<int>(0, (sum, point) => sum + ((point as Map)['total'] as int));

  test('지도 집계는 상세검색 필터와 연도를 AND 로 적용하고 캐시를 섞지 않는다', () async {
    await seed();

    final all = await LocalDbService.computeReportMapStats();
    expect(all['meta']['total_reports'], 6);
    expect(all['meta']['geocoded_reports'], 4);
    expect(pointTotal(all), 4);

    const narrowed = ReportFilter(
      carNumber: '11가1111',
      statuses: ['수용'],
      agency: '서울특별시',
      location: '강남',
      manager: '김',
    );
    final filtered = await LocalDbService.computeReportMapStats(
      year: '2025',
      filter: narrowed,
    );
    expect(filtered['meta']['total_reports'], 1);
    expect(filtered['meta']['geocoded_reports'], 1);
    expect(pointTotal(filtered), 1);

    // 같은 필터라도 연도가 다르면 다른 결과여야 한다.
    final nextYear = await LocalDbService.computeReportMapStats(
      year: '2026',
      filter: narrowed,
    );
    expect(nextYear['meta']['total_reports'], 0);
    expect(pointTotal(nextYear), 0);

    // 다른 필터로 바꿔도 이전 필터 캐시를 재사용하지 않는다.
    final other = await LocalDbService.computeReportMapStats(
      filter: const ReportFilter(carNumber: '22나2222'),
    );
    expect(other['meta']['total_reports'], 1);
    expect(pointTotal(other), 1);

    // 필터를 빼면 다시 전체 모집단이어야 한다.
    final againAll = await LocalDbService.computeReportMapStats();
    expect(againAll['meta']['total_reports'], 6);
    expect(pointTotal(againAll), 4);
  });

  test('공식 좌표 없는 신고 묶음도 같은 필터로 걸러지고 캐시가 섞이지 않는다', () async {
    await seed();

    final all = await LocalDbService.computeReportMapMissingGroups();
    expect(all['meta']['report_count'], 2);
    expect(all['meta']['group_count'], 2);

    final seoul = await LocalDbService.computeReportMapMissingGroups(
      filter: const ReportFilter(agency: '서울특별시'),
    );
    expect(seoul['meta']['report_count'], 1);
    expect(seoul['meta']['group_count'], 1);

    final yearOnly = await LocalDbService.computeReportMapMissingGroups(
      year: '2025',
    );
    expect(yearOnly['meta']['report_count'], 0);

    final byCar = await LocalDbService.computeReportMapMissingGroups(
      filter: const ReportFilter(carNumber: '55마5555'),
    );
    expect(byCar['meta']['report_count'], 1);

    // 주소 기준(핀 기준 address)에서도 필터 조건이 함께 걸린다.
    final byAddress = await LocalDbService.computeReportMapMissingGroups(
      pinBasis: 'address',
      filter: const ReportFilter(agency: '서울특별시'),
    );
    expect(byAddress['meta']['report_count'], 1);
    expect(byAddress['meta']['group_count'], 1);

    // 좌표 기준으로 되돌아가면 주소 기준 캐시와 섞이지 않는다.
    final backToCoords = await LocalDbService.computeReportMapMissingGroups();
    expect(backToCoords['meta']['report_count'], 2);
  });

  test('누락 묶음도 id 필터가 coords·address 두 기준에서 모호하지 않다', () async {
    await seed();

    for (final basis in ['coords', 'address']) {
      final byId = await LocalDbService.computeReportMapMissingGroups(
        pinBasis: basis,
        filter: const ReportFilter(id: 'e'),
      );
      expect(byId['meta']['report_count'], 1, reason: basis);
      expect(byId['meta']['group_count'], 1, reason: basis);
    }

    final none = await LocalDbService.computeReportMapMissingGroups(
      filter: const ReportFilter(id: '없는ID'),
    );
    expect(none['meta']['report_count'], 0);

    final all = await LocalDbService.computeReportMapMissingGroups();
    expect(all['meta']['report_count'], 2);
  });

  test('표시문구 검색이 취소로 롤백돼도 같은 필터 재조회가 정상 결과를 낸다', () async {
    await seed();
    const filter = ReportFilter(reportContent: "현장'확인");

    // 같은 데이터에서 성공 조회의 취소 확인 횟수를 재어, 마지막 확인에서 취소한다.
    // 그 시점에는 표시문구 검색 TEMP 표와 effective 표가 이미 만들어진 뒤다.
    var probe = 0;
    final succeeded = await LocalDbService.computeReportMapStats(
      filter: filter,
      isCancelled: () {
        probe++;
        return false;
      },
    );
    expect(succeeded['meta']['total_reports'], 1);
    expect(probe, greaterThan(0));

    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    await seed();

    var calls = 0;
    await expectLater(
      LocalDbService.computeReportMapStats(
        filter: filter,
        isCancelled: () {
          calls++;
          return calls >= probe;
        },
      ),
      throwsA(isA<QueryCancelled>()),
    );
    expect(calls, probe);

    // 롤백으로 TEMP 표가 사라졌으므로 같은 필터는 표를 다시 만들어야 한다.
    final retried = await LocalDbService.computeReportMapStats(filter: filter);
    expect(retried['meta']['total_reports'], 1);
    expect(pointTotal(retried), 1);
  });

  testWidgets('지도 필터 버튼은 상세검색 시트를 열고 적용·해제·초기화가 지도에 반영된다', (tester) async {
    tester.view.physicalSize = const Size(500, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    final filters = <ReportFilter>[];
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: MaterialApp(
          theme: AppTheme.build(Brightness.light),
          home: ReportMapScreen(
            locationGateway: _NoLocation(),
            tileProvider: _BlankTiles(),
            communityPanelLoader: ({serverClient}) async => CommunityPanelData(
              clientMode: false,
              rawBackfill: const {},
              lastProjection: 'published',
            ),
            filteredPayloadLoader:
                ({
                  bounds,
                  required zoom,
                  year,
                  required category,
                  required pinBasis,
                  required filter,
                }) async {
                  filters.add(filter);
                  return filter.isEmpty
                      ? _payloadWith('서울특별시 강남구 테헤란로 1')
                      : _payloadWith('부산광역시 해운대구 해운대로 1');
                },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    expect(find.text('강남구'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('appbar-filter')));
    await _settle(tester);
    expect(find.byType(SearchFilterSheet), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('search-input-차량번호')),
      '11가1111',
    );
    await tester.ensureVisible(find.text('검색 적용'));
    await tester.tap(find.text('검색 적용'));
    await _settle(tester);

    expect(filters, isNotEmpty);
    expect(filters.last.carNumber, '11가1111');
    expect(provider.filter, const ReportFilter());
    expect(find.byKey(const ValueKey('active-filter-chips')), findsOneWidget);
    expect(find.text('차량: 11가1111'), findsOneWidget);
    expect(find.text('해운대구'), findsWidgets);
    expect(find.text('강남구'), findsNothing);

    // 칩 하나만 해제하면 그 조건만 풀린다.
    final chip = tester.widget<InputChip>(
      find.byKey(const ValueKey('filter-chip-carNumber')),
    );
    chip.onDeleted!();
    await _settle(tester);
    expect(filters.last.isEmpty, isTrue);
    expect(find.byKey(const ValueKey('active-filter-chips')), findsNothing);
    expect(find.text('강남구'), findsWidgets);
    expect(provider.filter, const ReportFilter());

    // 다시 적용한 뒤 초기화를 누르면 전체 조건이 풀린다.
    await tester.tap(find.byKey(const ValueKey('appbar-filter')));
    await _settle(tester);
    await tester.enterText(
      find.byKey(const ValueKey('search-input-차량번호')),
      '11가1111',
    );
    await tester.ensureVisible(find.text('검색 적용'));
    await tester.tap(find.text('검색 적용'));
    await _settle(tester);
    expect(find.byKey(const ValueKey('active-filter-chips')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('filter-chips-clear')));
    await _settle(tester);
    expect(filters.last.isEmpty, isTrue);
    expect(find.byKey(const ValueKey('active-filter-chips')), findsNothing);
    expect(provider.filter, const ReportFilter());
  });

  testWidgets('필터로 좌표가 사라지면 조건용 빈 안내를 보여 준다', (tester) async {
    tester.view.physicalSize = const Size(500, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: MaterialApp(
          theme: AppTheme.build(Brightness.light),
          home: ReportMapScreen(
            locationGateway: _NoLocation(),
            tileProvider: _BlankTiles(),
            communityPanelLoader: ({serverClient}) async => CommunityPanelData(
              clientMode: false,
              rawBackfill: const {},
              lastProjection: 'published',
            ),
            filteredPayloadLoader:
                ({
                  bounds,
                  required zoom,
                  year,
                  required category,
                  required pinBasis,
                  required filter,
                }) async => filter.isEmpty
                ? _payloadWith('서울특별시 강남구 테헤란로 1')
                : _emptyPayload(),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);

    await tester.tap(find.byKey(const ValueKey('appbar-filter')));
    await _settle(tester);
    await tester.enterText(
      find.byKey(const ValueKey('search-input-차량번호')),
      '없는차량',
    );
    await tester.ensureVisible(find.text('검색 적용'));
    await tester.tap(find.text('검색 적용'));
    await _settle(tester);

    expect(
      find.text('설정한 검색 조건에 맞는 공식 좌표가 없어요.\n조건을 바꾸거나 초기화해 보세요.'),
      findsOneWidget,
    );
    expect(find.textContaining('표시할 공식 좌표가 없습니다'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('filter-chips-clear')));
    await _settle(tester);
    expect(find.text('강남구'), findsWidgets);
    expect(find.textContaining('표시할 공식 좌표가 없습니다'), findsNothing);
  });

  // 지도 집계는 내부 `_ensureStatsMapEffective` 다단계 조회 때문에 트랜잭션 락
  // 보유 중 경쟁 교착 검증은 목록(`report_sort_paging_test`)에서 맡는다. 여기서는
  // 비동기 lookup 없는 필터가 트랜잭션을 정상 완료해 결과 건수(4)를 돌려주고
  // 락을 해제하는지 확인한다.
  testWidgets('비동기 lookup 없는 필터의 지도 집계가 트랜잭션을 마치고 결과를 돌려준다', (tester) async {
    await tester.runAsync(seed);
    Map<String, dynamic>? result;
    final enteredTxn = Completer<void>();
    var cancelChecks = 0;
    // 첫 취소 확인은 트랜잭션 밖, 두 번째가 트랜잭션 안(필터 준비 직전)이다.
    // 두 번째에서 지도 집계가 sqflite 트랜잭션을 잡았음을 표시한다.
    final stats = LocalDbService.computeReportMapStats(
      filter: const ReportFilter(statuses: ['수용']),
      isCancelled: () {
        if (++cancelChecks == 2 && !enteredTxn.isCompleted) {
          enteredTxn.complete();
        }
        return false;
      },
    );
    unawaited(stats.then((value) => result = value));
    await pumpUntil(
      tester,
      () => result != null,
      reason: 'map stats completed',
    );
    expect(
      enteredTxn.isCompleted,
      isTrue,
      reason: 'map stats transaction entered',
    );
    // 지도 집계 트랜잭션이 정상 완료된 뒤 다른 트랜잭션이 락을 기다리지 않고
    // 끝나야 한다.
    await tester.runAsync(() async {
      final db = await LocalDbService.db;
      await db.transaction((_) async {});
    });
    expect(result!['meta']['total_reports'], 4);
  });

  test('비동기 lookup 필터는 지도 전체 건수와 목록 전체 건수가 같다', () async {
    await seed();
    final db = await LocalDbService.db;
    await db.update(
      'reports',
      {'위반법규': '도로교통법'},
      where: "ID IN ('a','c')",
    );
    await db.update(
      'reports',
      {'위반법규': '주차장법'},
      where: "ID IN ('b','d')",
    );

    const filters = <String, (ReportFilter, int)>{
      'agency': (ReportFilter(agency: '서울특별시'), 4),
      'managerExact': (ReportFilter(manager: '김', managerExact: true), 3),
      'law': (ReportFilter(law: '도로교통법'), 2),
      'displaySearch': (ReportFilter(reportContent: "현장'확인"), 1),
    };
    for (final entry in filters.entries) {
      final map = await LocalDbService.computeReportMapStats(
        filter: entry.value.$1,
      );
      final page = await LocalDbService.getReportPage(
        filter: entry.value.$1,
        pageSize: 200,
      );
      expect(
        map['meta']['total_reports'],
        entry.value.$2,
        reason: '${entry.key} 지도 건수',
      );
      expect(
        page.total,
        map['meta']['total_reports'],
        reason: '${entry.key} 지도·목록 건수 일치',
      );
    }
  });

  testWidgets('지도 위젯은 비동기 lookup 필터를 적용해도 멈추지 않고 갱신된다', (tester) async {
    tester.view.physicalSize = const Size(500, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({
      'appMode': 'standalone',
      'standaloneUsername': 'fixture',
      'standalonePhoneNumber': 'fixture',
    });
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await tester.runAsync(() async {
      await provider.init();
      await seed();
      final db = await LocalDbService.db;
      await db.update(
        'reports',
        {'위반법규': '도로교통법'},
        where: "ID IN ('a','c')",
      );
    });

    final applied = <ReportFilter>[];
    Future<ReportMapPayload> realLoader({
      List<double>? bounds,
      required double zoom,
      String? year,
      required String category,
      required String pinBasis,
      required ReportFilter filter,
    }) async {
      applied.add(filter);
      return ReportMapPayload.fromJson(
        await LocalDbService.computeReportMapStats(
          bounds: bounds,
          zoom: zoom,
          year: year,
          category: category,
          pinBasis: pinBasis,
          filter: filter,
        ),
      );
    }

    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: MaterialApp(
          theme: AppTheme.build(Brightness.light),
          home: ReportMapScreen(
            locationGateway: _NoLocation(),
            tileProvider: _BlankTiles(),
            communityPanelLoader: ({serverClient}) async => CommunityPanelData(
              clientMode: true,
              rawBackfill: const {},
              lastProjection: 'published',
            ),
            filteredPayloadLoader: realLoader,
          ),
        ),
      ),
    );
    Future<void> mapReady() => pumpUntil(
      tester,
      () =>
          find.byType(FlutterMap).evaluate().isNotEmpty &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty,
      reason: 'map loaded',
    );

    await mapReady();
    expect(applied, isNotEmpty);

    Future<void> expandMore() async {
      if (find.byKey(const ValueKey('search-filter-more')).evaluate().isNotEmpty) {
        await tester.tap(find.byKey(const ValueKey('search-filter-more')));
        await tester.pumpAndSettle();
      }
    }

    Future<void> clearFilter() async {
      await tester.tap(find.byKey(const ValueKey('filter-chips-clear')));
      await tester.pump();
      await mapReady();
    }

    // 기관 lookup
    await tester.tap(find.byKey(const ValueKey('appbar-filter')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('search-input-처리기관')),
      '서울특별시',
    );
    await tester.ensureVisible(find.text('검색 적용'));
    await tester.tap(find.text('검색 적용'));
    await tester.pump();
    await mapReady();
    expect(applied.last.agency, '서울특별시');
    await clearFilter();

    // 표시문구 검색 lookup(인용부호)
    await tester.tap(find.byKey(const ValueKey('appbar-filter')));
    await tester.pumpAndSettle();
    await expandMore();
    await tester.enterText(
      find.byKey(const ValueKey('search-input-신고내용')),
      "현장'확인",
    );
    await tester.ensureVisible(find.text('검색 적용'));
    await tester.tap(find.text('검색 적용'));
    await tester.pump();
    await mapReady();
    expect(applied.last.reportContent, "현장'확인");
    await clearFilter();

    // 법규 lookup
    await tester.tap(find.byKey(const ValueKey('appbar-filter')));
    await tester.pumpAndSettle();
    await expandMore();
    await pumpUntil(
      tester,
      () => provider.availableLaws.contains('도로교통법'),
      reason: 'law options loaded',
    );
    final lawDropdown = find
        .descendant(
          of: find.byType(SearchFilterSheet),
          matching: find.byType(DropdownButton<String>),
        )
        .first;
    await tester.ensureVisible(lawDropdown);
    await tester.pumpAndSettle();
    await tester.tap(lawDropdown);
    await tester.pumpAndSettle();
    await tester.tap(find.text('도로교통법').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('검색 적용'));
    await tester.tap(find.text('검색 적용'));
    await tester.pump();
    await mapReady();
    expect(applied.last.law, '도로교통법');
    // 지도 화면의 viewport debounce 와 늦게 도착하는 무음 조회를 비운 뒤
    // 위젯을 dispose 한다.
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 400));
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(seconds: 1));
    await pumpUntil(
      tester,
      () => !LocalDbService.hasBackgroundWork,
      reason: 'map background work drained',
    );
  });
}
