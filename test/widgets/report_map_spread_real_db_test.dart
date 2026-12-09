import 'dart:async' show FutureOr;
// S20-MAP-ENTRY (2026-11-21): 신고가 서로 먼 두 지역에 나뉘어 있으면, 첫 전국 조회가 한국 전체를
// 평균 위치의 묶음 점 하나로 돌려준다. 예전에는 그 평균 위치를 배율 14로 비추고 onMapReady가 그
// 좁은 범위를 다시 읽어 점이 0이 되었고, 빈 안내가 지도를 없애 그 범위에 갇혔다(공유 시작 버튼도
// 지도 겹침이라 함께 사라졌다). 실제 SQLite(ffi)와 실제 LocalDbService 조회로 이 경로를 지킨다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_marker_cluster/flutter_map_marker_cluster.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report_sort.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/models/report_map.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/report_map_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeLocation extends ReportMapLocationGateway {
  // 위치 권한 없음(S20과 같은 조건).
  bool granted = false;
  LocationPermission result = LocationPermission.denied;
  int checks = 0;
  int requests = 0;
  int positions = 0;

  @override
  Future<bool> isPermissionGranted() async {
    checks++;
    return granted;
  }

  @override
  Future<LocationPermission> requestPermission() async {
    requests++;
    if (result == LocationPermission.whileInUse ||
        result == LocationPermission.always) {
      granted = true;
    }
    return result;
  }

  @override
  Future<bool> isServiceEnabled() async => true;

  @override
  Future<Position> getCurrentPosition() async {
    positions++;
    return Position(
      latitude: 37.5,
      longitude: 127.03,
      timestamp: DateTime(2026, 10, 4),
      accuracy: 5,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );
  }

  @override
  Future<Position?> getLastKnownPosition() async => null;

  @override
  Future<bool> openLocationSettings() async => true;

  @override
  Future<bool> openAppSettings() async => true;
}

class _ScopeProvider extends ReportProvider {
  _ScopeProvider(this.mode);

  final AppMode mode;
  final List<Report> reports = const [];

  @override
  AppMode get appMode => mode;

  int epoch = 0;

  @override
  int get datasetEpoch => epoch;

  void bumpEpoch() {
    epoch++;
    notifyListeners();
  }

  void notifyUnrelated() => notifyListeners();

  // 드릴다운 목록(ReportListScreen)이 열려도 네트워크에 가지 않는다.
  @override
  Future<({List<Report> reports, int total})> readReportPage({
    String category = 'all',
    String scope = '',
    String? metric,
    String? missingAddress,
    String? answerYear,
    ReportFilter filter = const ReportFilter(),
    int page = 0,
    int pageSize = 200,
    bool Function()? isCancelled,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    ReportSort sort = ReportSort.defaults,
    bool groupPage = false,
    bool compact = false,
  }) async {
    final rows = reports.where((r) => r.category == category).toList();
    return (
      reports: rows.skip(page * pageSize).take(pageSize).toList(),
      total: rows.length,
    );
  }

  @override
  Future<bool> supportsServerSearch({bool Function()? isCancelled}) async =>
      false;

  @override
  Future<void> fetchDuplicateReports() async {}
}

final _transparentPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

class _BlankTileProvider extends TileProvider {
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) =>
      MemoryImage(_transparentPng);
}

class _FakeMapGate extends CommunityGate {
  _FakeMapGate({required this.enter}) : super(configStatus: () => 'ok');

  bool enter;

  @override
  bool get canEnter => enter;

  @override
  FutureOr<GateState> get deviceSharingVerdict =>
      GateState(state: enter ? 'ok' : 'sharing_unselected', canEnter: enter);

  @override
  bool get canBrowse => true;

  @override
  bool get isChecked => true;

  @override
  void startPolling() {}
}

/// 236건: 처리 중 149·수용 70·불수용 12·취하 5. 짝수는 서울 근처, 홀수는 부산 근처(평균 위치 근처에는 없음).
Future<void> _seedTwoRegions() async {
  final db = await LocalDbService.db;
  final statuses = [
    ...List.filled(149, '처리중'),
    ...List.filled(70, '수용'),
    ...List.filled(12, '불수용'),
    ...List.filled(5, '취하'),
  ];
  for (var i = 0; i < statuses.length; i++) {
    final done = statuses[i] != '처리중';
    await db.insert('reports', {
      'ID': 'r$i',
      '신고번호': 'N-$i',
      '위반장소': '예시시 예시구 장소 ${i % 40}',
      '위도': i.isEven ? 37.55 + (i % 7) * 0.002 : 35.18 + (i % 7) * 0.002,
      '경도': i.isEven ? 126.98 + (i % 5) * 0.002 : 129.07 + (i % 5) * 0.002,
      'category': i % 3 == 0 ? 'traffic' : 'parking',
      '처리상태': statuses[i],
      '처리기관': '예시구청',
      '처리기관코드': 1234567,
      '답변일': done ? '2026-09-01' : null,
      '범칙금_과태료': done && i.isEven ? '과태료' : null,
    });
  }
}

void main() {
  late Directory directory;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    directory = Directory.systemTemp.createTempSync('sr_map_spread_');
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

  test('전국 조회의 묶음 점은 묶인 신고들의 원좌표 범위를 함께 준다', () async {
    await _seedTwoRegions();
    final payload = ReportMapPayload.fromJson(
      await LocalDbService.computeReportMapStats(excludeWithdraw: true),
    );
    expect(payload.meta.geocodedReports, 231);
    expect(payload.points, hasLength(1));
    final point = payload.points.single;
    expect(point.isCluster, isTrue);
    final e = point.extent;
    expect(e.south, lessThanOrEqualTo(35.18 + 1e-9));
    expect(e.north, greaterThanOrEqualTo(37.55));
    expect(e.west, lessThanOrEqualTo(126.98 + 1e-9));
    expect(e.east, greaterThanOrEqualTo(129.07));
  });

  testWidgets('두 지역 자료: 지도와 점, 공유 시작 버튼이 남는다(빈 안내 아님)', (tester) async {
    await tester.runAsync(_seedTwoRegions);
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    final provider = _ScopeProvider(AppMode.standalone);
    final gate = _FakeMapGate(enter: false);
    addTearDown(provider.dispose);
    addTearDown(gate.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
        ],
        child: MaterialApp(
          theme: AppTheme.build(Brightness.dark),
          home: ReportMapScreen(
            locationGateway: _FakeLocation(),
            tileProvider: _BlankTileProvider(),
            communityPanelLoader: ({serverClient}) async => CommunityPanelData(
              clientMode: false,
              rawBackfill: const {
                'state': 'idle',
                'done': 0,
                'missing': 0,
                'total': 0,
              },
              lastProjection: null,
            ),
          ),
        ),
      ),
    );
    // 실제 DB 조회(첫 전국 조회 → onMapReady 250ms 뒤 화면 범위 조회)가 끝날 때까지 실제 시간을 준다.
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.textContaining('표시할 공식 좌표가 없습니다'), findsNothing);
    expect(find.byType(FlutterMap), findsOneWidget);
    final markers = tester
        .widget<MarkerClusterLayerWidget>(find.byType(MarkerClusterLayerWidget))
        .options
        .markers;
    expect(markers, isNotEmpty);
    expect(
      find.byKey(const ValueKey('map-share-setup-button')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
