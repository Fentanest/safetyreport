import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_marker_cluster/flutter_map_marker_cluster.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report_map.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/report_map_screen.dart';
import 'package:safetyreport/screens/report_list_screen.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_assembly.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/theme/sr_colors.dart';
import 'package:safetyreport/widgets/report_map_overlays.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/ui_harness.dart' show loadGoldenFonts;
import '../support/pump_until.dart';
import '../community/auth/auth_fence_fixture.dart';
import '../community/fake_account.dart' show StubAuthService, testAuthConfig;

/// 지도 화면(WP5: SQ-U03·U10·U11·P05·U24) 회귀 테스트. 네트워크·위치 플러그인 없이 주입한 가짜로 돈다.

class _FakeLocation extends ReportMapLocationGateway {
  _FakeLocation({
    this.granted = false,
    this.result = LocationPermission.denied,
  });

  bool granted;
  LocationPermission result;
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
  _ScopeProvider(this.mode, [this.reports = const []]);

  final AppMode mode;
  final List<Report> reports;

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
  Future<({List<Report> reports, int total})> readServerPage(
    String category, {
    int offset = 0,
    int limit = 200,
    bool Function()? isCancelled,
  }) async {
    final rows = reports.where((r) => r.category == category).toList();
    return (
      reports: rows.skip(offset).take(limit).toList(),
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

ReportMapPoint _point(
  double lat,
  double lng,
  String address, {
  required int total,
  required int fines,
}) => ReportMapPoint(
  lat: lat,
  lng: lng,
  address: address,
  region: '',
  total: total,
  statusBreakdown: const [],
  dispositionBreakdown: [
    ReportMapBreakdownItem(
      label: '과태료',
      count: fines,
      pct: fines * 100 / total,
    ),
  ],
  agencyBreakdown: const [],
  categoryBreakdown: const [],
);

/// 첫 조회(화면 범위 없음)는 세계 좌표 격자라 한국 전체가 한 셀로 몰린다. 지도가 붙은 뒤의
/// 뷰포트 조회에서 서울 두 지점은 묶음 마커, 제주 한 지점(과태료 1/3 → 50% 미만)은 따로 보인다.
ReportMapPayload _payload({String pinBasis = 'coords'}) => ReportMapPayload(
  points: [
    _point(37.5, 127.03, '서울특별시 강남구 테헤란로 1', total: 5, fines: 4),
    _point(37.56, 126.9, '서울특별시 마포구 월드컵로 2', total: 2, fines: 1),
    _point(33.5, 126.53, '제주특별자치도 제주시 문연로 6', total: 3, fines: 1),
  ],
  meta: ReportMapMeta(
    availableYears: const ['2026'],
    currentYear: 'all',
    selectedCategory: 'all',
    dedupeMode: 'raw',
    pinBasis: pinBasis,
    totalReports: 10,
    geocodedReports: 10,
    missingReports: 0,
    addressGroups: 3,
    agencyCount: 0,
  ),
);

/// 좌표 있는 신고가 하나도 없는 자료의 meta(빈 안내가 나와야 하는 경우).
ReportMapMeta _noCoordinateMeta(ReportMapMeta meta) => ReportMapMeta(
  availableYears: meta.availableYears,
  currentYear: meta.currentYear,
  selectedCategory: meta.selectedCategory,
  dedupeMode: meta.dedupeMode,
  pinBasis: meta.pinBasis,
  totalReports: meta.totalReports,
  geocodedReports: 0,
  missingReports: meta.totalReports,
  addressGroups: 0,
  agencyCount: meta.agencyCount,
);

class _FakeMapGate extends CommunityGate {
  _FakeMapGate({required this.enter}) : super(configStatus: () => 'ok');

  bool enter;
  bool superseded = false;
  bool verifying = false;

  @override
  bool get canEnter => enter;

  @override
  bool get writerSuperseded => superseded;

  @override
  FutureOr<GateState> get deviceSharingVerdict => superseded
      ? super.deviceSharingVerdict
      : GateState(
          state: verifying ? 'verification_required' : enter ? 'ok' : 'sharing_unselected',
          canEnter: enter && !verifying,
        );

  @override
  bool get canBrowse => true;

  @override
  bool get isChecked => true;

  @override
  void startPolling() {}
}

class _Harness {
  _Harness({
    _FakeLocation? location,
    this.serverKnowsPinBasis = true,
    this.initialPinBasis = 'coords',
    this.mapPayload,
    this.failBasis,
    this.payloadLoader,
    List<Report> reports = const [],
    AppMode mode = AppMode.server,
    bool sharingActive = true,
  }) : location = location ?? _FakeLocation(),
       provider = _ScopeProvider(mode, reports),
       gate = _FakeMapGate(enter: sharingActive);

  /// false 면 구 서버처럼 pin_basis 를 무시하고 위도·경도 기준으로 답한다.
  final bool serverKnowsPinBasis;
  final String initialPinBasis;
  final ReportMapPayload? mapPayload;
  final String? failBasis;
  final ReportMapPayloadLoader? payloadLoader;

  final _FakeLocation location;
  final _ScopeProvider provider;
  final _FakeMapGate gate;
  final boundaryKey = GlobalKey();
  final brightness = ValueNotifier<Brightness>(Brightness.light);
  int loads = 0;
  String lastPinBasis = 'coords';
  List<double>? lastBounds;

  ThemeData _theme(Brightness value) {
    final theme = AppTheme.build(value);
    if (Platform.environment['SR_MAP_CAPTURE_DIR'] == null) return theme;
    // AppBar의 독립 TextStyle에도 캡처용 한글 폰트를 지정한다.
    return theme.copyWith(
      appBarTheme: theme.appBarTheme.copyWith(
        titleTextStyle: theme.appBarTheme.titleTextStyle!.copyWith(
          fontFamily: 'Roboto',
        ),
      ),
    );
  }

  Future<void> pump(
    WidgetTester tester, {
    Size size = const Size(420, 900),
    double textScale = 1,
    double bottomInset = 0,
    bool empty = false,
    bool fail = false,
    CommunityGate? communityGate,
  }) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = FakeViewPadding(top: 24, bottom: bottomInset);
    tester.view.viewPadding = FakeViewPadding(top: 24, bottom: bottomInset);
    addTearDown(tester.view.reset);
    addTearDown(provider.dispose);
    addTearDown(gate.dispose);
    addTearDown(brightness.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider<CommunityGate>.value(value: communityGate ?? gate),
        ],
        child: ValueListenableBuilder<Brightness>(
          valueListenable: brightness,
          builder: (context, value, _) => MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _theme(value),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(textScale)),
              child: RepaintBoundary(key: boundaryKey, child: child!),
            ),
            home: ReportMapScreen(
              initialPinBasis: initialPinBasis,
              locationGateway: location,
              tileProvider: _BlankTileProvider(),
              communityPanelLoader: ({serverClient}) async =>
                  CommunityPanelData(
                    clientMode: provider.appMode == AppMode.server,
                    rawBackfill: const {
                      'state': 'done',
                      'done': 2632,
                      'missing': 268,
                      'total': 2900,
                    },
                    lastProjection: 'published',
                  ),
              payloadLoader:
                  ({
                    bounds,
                    required zoom,
                    year,
                    required category,
                    required pinBasis,
                  }) async {
                    loads++;
                    lastPinBasis = pinBasis;
                    lastBounds = bounds;
                    if (fail || pinBasis == failBasis) {
                      throw StateError('지도 조회 테스트 오류');
                    }
                    if (payloadLoader case final loader?) {
                      return loader(
                        bounds: bounds,
                        zoom: zoom,
                        year: year,
                        category: category,
                        pinBasis: pinBasis,
                      );
                    }
                    final payload =
                        mapPayload ??
                        _payload(
                          pinBasis: serverKnowsPinBasis ? pinBasis : 'coords',
                        );
                    return empty
                        ? ReportMapPayload(
                            points: const [],
                            meta: _noCoordinateMeta(payload.meta),
                          )
                        : payload;
                  },
            ),
          ),
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> tapCurrentLocation(WidgetTester tester) async {
    await tester.ensureVisible(find.byTooltip('현재 위치'));
    await settle(tester);
    await tester.tap(find.byTooltip('현재 위치'));
  }

  Future<void> capture(WidgetTester tester, String name) async {
    final directory = Platform.environment['SR_MAP_CAPTURE_DIR'];
    if (directory == null) return;
    await tester.pump();
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(boundaryKey),
    );
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 1.5);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(directory).create(recursive: true);
      await File(
        '$directory/$name.png',
      ).writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  }
}

List<Marker> _clusterMarkers(WidgetTester tester) => tester
    .widget<MarkerClusterLayerWidget>(find.byType(MarkerClusterLayerWidget))
    .options
    .markers;

const _switchAddress = '제주특별자치도 제주시 문연로 6';

List<Report> _modeSwitchReports() => [
  for (final row in [
    ('same', 33.5, 126.53),
    ('near', 33.5000001, 126.53),
    ('missing', null, null),
  ])
    Report.fromJson({
      'ID': row.$1,
      '신고번호': row.$1,
      '신고명': '합성 신고 ${row.$1}',
      'category': 'traffic',
      '위반장소': _switchAddress,
      '위도': row.$2,
      '경도': row.$3,
    }),
];

ReportMapPayload _modeSwitchPayload(String basis) => ReportMapPayload(
  points: [
    _point(
      33.5,
      126.53,
      _switchAddress,
      total: basis == 'address' ? 3 : 1,
      fines: 1,
    ),
  ],
  meta: ReportMapMeta(
    availableYears: const ['2026'],
    currentYear: 'all',
    selectedCategory: 'all',
    dedupeMode: 'raw',
    pinBasis: basis,
    totalReports: 3,
    geocodedReports: basis == 'address' ? 3 : 2,
    missingReports: basis == 'address' ? 0 : 1,
    addressGroups: basis == 'address' ? 1 : 2,
    agencyCount: 0,
  ),
);

Future<void> _openModeSwitchSheet(
  WidgetTester tester,
  _Harness h,
  String basis,
) async {
  // 핀 기준 전환 뒤 화면 영역 재조회 debounce(300ms)와 두 번째 payload 반영을
  // 기다리는 시계 전진이다(제품 상태로 대신할 신호가 없다 — payload는 지도 내부 상태).
  await tester.pump(const Duration(seconds: 2));
  expect(
    find.descendant(
      of: find.byType(MarkerClusterLayerWidget),
      matching: find.text(basis == 'address' ? '3' : '1'),
    ),
    findsOneWidget,
  );
  final markerTap = tester
      .widgetList<GestureDetector>(
        find.ancestor(
          of: find.text('제주시'),
          matching: find.byType(GestureDetector),
        ),
      )
      .firstWhere((g) => g.onTap != null);
  markerTap.onTap!();
  await h.settle(tester);
  await tester.pump(const Duration(milliseconds: 400));
  expect(
    find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text(basis == 'address' ? '3건' : '1건'),
    ),
    findsOneWidget,
  );
}

Future<void> _checkModeSwitchList(
  WidgetTester tester,
  _Harness h,
  String basis,
) async {
  expect(
    find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text(basis == 'address' ? '3건' : '1건'),
    ),
    findsOneWidget,
  );
  await tester.ensureVisible(find.text('리스트 보기'));
  await tester.tap(find.text('리스트 보기'));
  await h.settle(tester);
  await tester.pump(const Duration(milliseconds: 400));
  final filter = tester
      .widget<ReportListScreen>(find.byType(ReportListScreen))
      .filter!;
  final count = basis == 'address' ? 3 : 1;
  if (basis == 'address') {
    expect(filter.location, _switchAddress);
    expect(filter.coordinates, isNull);
  } else {
    expect(filter.location, isEmpty);
    expect(filter.coordinates, (latitude: 33.5, longitude: 126.53));
  }
  expect(
    h.provider.reports
        .where((r) => h.provider.matchesFilter(r, filter: filter))
        .map((r) => r.id)
        .toSet(),
    basis == 'address' ? {'same', 'near', 'missing'} : {'same'},
  );
  final totalLabel = find.textContaining(RegExp('^전체 $count건 · '));
  await pumpUntil(
    tester,
    () => totalLabel.evaluate().isNotEmpty,
    reason: 'filtered list total count shown',
  );
  expect(totalLabel, findsOneWidget);
  expect(h.provider.filter, const ReportFilter());
  await tester.pageBack();
  await h.settle(tester);
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  setUpAll(() async {
    if (Platform.environment['SR_MAP_CAPTURE_DIR'] != null) {
      expect(await loadGoldenFonts(), isNull);
    }
  });

  group('지도 크기·화면 스크롤·시스템 내비게이션 여백', () {
    for (final mode in AppMode.values) {
      for (final brightness in Brightness.values) {
        for (final width in [360.0, 412.0]) {
          for (final scale in [1.0, 1.3, 2.0]) {
            final name =
                '${mode.name}-${brightness.name}-${width.toInt()}-$scale';
            testWidgets('큰 글꼴과 공유 카드 펼침에서도 지도를 줄이지 않는다 $name', (tester) async {
              final h = _Harness(mode: mode);
              h.brightness.value = brightness;
              const height = 800.0;
              const bottomInset = 48.0;
              await h.pump(
                tester,
                size: Size(width, height),
                textScale: scale,
                bottomInset: bottomInset,
              );
              expect(tester.takeException(), isNull);
              final map = find.byType(FlutterMap);
              final initialSize = tester.getSize(map);
              expect(initialSize.height, greaterThan(initialSize.width * 1.25));

              final page = tester
                  .state<ScrollableState>(
                    find
                        .descendant(
                          of: find.byType(Scrollbar),
                          matching: find.byType(Scrollable),
                        )
                        .first,
                  )
                  .position;
              await tester.drag(find.text('지도 필터'), const Offset(0, -200));
              await h.settle(tester);
              expect(page.pixels, greaterThan(0));

              await tester.ensureVisible(find.byType(ExpansionTile));
              await h.settle(tester);
              await tester.tap(find.byType(ExpansionTile));
              await tester.pumpAndSettle();
              expect(tester.takeException(), isNull);
              expect(tester.getSize(map), initialSize);
              await tester.ensureVisible(find.byTooltip('현재 위치'));
              await h.settle(tester);
              final viewportBottom = height - bottomInset;
              expect(
                tester.getRect(map).bottom,
                lessThanOrEqualTo(viewportBottom),
              );
              expect(
                tester.getRect(find.byTooltip('현재 위치')).bottom,
                lessThanOrEqualTo(viewportBottom),
              );
              expect(
                tester.getRect(find.byType(MapOsmAttribution)).bottom,
                lessThanOrEqualTo(viewportBottom),
              );
              void expectSeparateControls() => expect(
                tester
                    .getRect(find.byType(MapFineRateLegend))
                    .overlaps(
                      tester.getRect(find.byType(MapCommunityMapButton)),
                    ),
                isFalse,
              );
              expectSeparateControls();
              await h.capture(tester, 'map-$name');
              await tester.tap(find.text('과태료율'));
              await h.settle(tester);
              expectSeparateControls();
              expect(tester.takeException(), isNull);
              await tester.tap(find.text('마커 색 범례'));
              await h.settle(tester);

              // 지도 위 드래그는 지도 이동이고, 바깥 여백 드래그는 화면 스크롤이다.
              final mapWidget = tester.widget<FlutterMap>(map);
              final center = mapWidget.mapController!.camera.center;
              final pageOffset = page.pixels;
              await tester.drag(map, const Offset(0, -60));
              await h.settle(tester);
              expect(mapWidget.mapController!.camera.center, isNot(center));
              expect(page.pixels, pageOffset);
              await tester.dragFrom(
                Offset(8, height / 2),
                const Offset(0, 180),
              );
              await h.settle(tester);
              expect(page.pixels, lessThan(pageOffset));
              expect(tester.takeException(), isNull);
            });
          }
        }
      }
    }

    for (final inset in [48.0, 24.0]) {
      testWidgets('세로 화면 소프트키(${inset.toInt()}dp)가 지도·하단 버튼을 가리지 않는다', (
        tester,
      ) async {
        const size = Size(412, 915);
        final h = _Harness();
        await h.pump(tester, size: size, bottomInset: inset);
        expect(tester.takeException(), isNull);
        final limit = size.height - inset;
        final scrollable = find
            .descendant(
              of: find.byType(Scrollbar),
              matching: find.byType(Scrollable),
            )
            .first;
        // 화면 스크롤 영역이 소프트키 위에서 끝난다 — 그 아래로는 아무것도 그리지 않는다.
        expect(tester.getRect(scrollable).bottom, lessThanOrEqualTo(limit));
        await h.capture(tester, 'softkey-${inset.toInt()}-top');
        // 지도 하단의 현재 위치 버튼·출처 표시를 보이게 스크롤하면 소프트키 위에 온다.
        for (final finder in [
          find.byTooltip('현재 위치'),
          find.byType(MapOsmAttribution),
        ]) {
          await tester.ensureVisible(finder);
          await h.settle(tester);
          expect(
            tester.getRect(finder).bottom,
            lessThanOrEqualTo(limit),
            reason: '$finder 가 소프트키 영역에 걸친다',
          );
          expect(finder.hitTestable(), findsOneWidget);
        }
        await h.capture(tester, 'softkey-${inset.toInt()}-map-bottom');
        final page = tester.state<ScrollableState>(scrollable).position;
        page.jumpTo(page.maxScrollExtent);
        await h.settle(tester);
        expect(tester.takeException(), isNull);
        await h.capture(tester, 'softkey-${inset.toInt()}-page-bottom');
      });
    }

    testWidgets('가로 회전·제스처 내비게이션에서도 지도와 하단 버튼에 접근한다', (tester) async {
      final h = _Harness();
      await h.pump(tester, bottomInset: 24);
      tester.view.physicalSize = const Size(800, 400);
      tester.view.padding = const FakeViewPadding(
        left: 24,
        right: 24,
        bottom: 24,
      );
      tester.view.viewPadding = const FakeViewPadding(
        left: 24,
        right: 24,
        bottom: 24,
      );
      await h.settle(tester);
      await tester.ensureVisible(find.byTooltip('현재 위치'));
      await h.settle(tester);
      expect(tester.takeException(), isNull);
      final mapRect = tester.getRect(find.byType(FlutterMap));
      expect(mapRect.left, greaterThanOrEqualTo(24));
      expect(mapRect.right, lessThanOrEqualTo(776));
      expect(mapRect.bottom, lessThanOrEqualTo(376));
      expect(mapRect.top, greaterThanOrEqualTo(56));
    });

    for (final size in [
      const Size(320, 640),
      const Size(640, 320),
      const Size(800, 360),
    ]) {
      testWidgets('좁고 짧은 화면의 큰 범례는 하단 컨트롤을 가리지 않는다 $size', (tester) async {
        final h = _Harness();
        await h.pump(tester, size: size, textScale: 2, bottomInset: 48);
        await tester.ensureVisible(find.byType(FlutterMap));
        await h.settle(tester);
        await tester.tap(find.text('과태료율'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final controls = find.byKey(const ValueKey('map-overlay-controls'));
        final controlsRect = tester.getRect(controls);
        expect(
          controlsRect.bottom,
          lessThan(tester.getRect(find.byType(MapOsmAttribution)).top),
        );
        expect(
          controlsRect.bottom,
          lessThan(tester.getRect(find.byTooltip('현재 위치')).top),
        );
        // 짧으면 범례 안에서 스크롤해 마지막 항목까지 읽을 수 있어야 한다.
        await tester.ensureVisible(find.text('여러 지점 묶음'));
        await h.settle(tester);
        expect(find.text('여러 지점 묶음').hitTestable(), findsOneWidget);
        await h.capture(tester, 'map-expanded-${size.width}-${size.height}');
        await h.tapCurrentLocation(tester);
        await h.settle(tester);
        expect(find.text('위치 권한 안내'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    for (final expanded in [false, true]) {
      testWidgets('지도 상단 컨트롤 사이의 빈 공간에서도 지도를 이동한다: $expanded', (tester) async {
        final h = _Harness();
        await h.pump(tester);
        await tester.ensureVisible(find.byType(FlutterMap));
        await h.settle(tester);
        if (expanded) {
          await tester.tap(find.text('과태료율'));
          await h.settle(tester);
        }
        final legend = tester.getRect(find.byType(MapFineRateLegend));
        final community = tester.getRect(find.byType(MapCommunityMapButton));
        expect(legend.right, lessThan(community.left));
        final controller = tester
            .widget<FlutterMap>(find.byType(FlutterMap))
            .mapController!;
        final before = controller.camera.center;
        await tester.dragFrom(
          Offset((legend.right + community.left) / 2, legend.top + 20),
          const Offset(0, -60),
        );
        await h.settle(tester);
        expect(controller.camera.center, isNot(before));
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('두 손가락 확대는 화면을 스크롤하지 않는다', (tester) async {
      final h = _Harness();
      await h.pump(tester);
      await tester.ensureVisible(find.byType(FlutterMap));
      await h.settle(tester);
      final controller = tester
          .widget<FlutterMap>(find.byType(FlutterMap))
          .mapController!;
      final before = controller.camera.zoom;
      final page = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byKey(const ValueKey('report-map-page')),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      final pageBefore = page.pixels;
      final center = tester.getCenter(find.byType(FlutterMap));
      final first = await tester.startGesture(
        center + const Offset(-30, 0),
        pointer: 1,
      );
      final second = await tester.startGesture(
        center + const Offset(30, 0),
        pointer: 2,
      );
      await tester.pump();
      await first.moveBy(const Offset(-70, -30));
      await second.moveBy(const Offset(70, 30));
      await tester.pump();
      await first.up();
      await second.up();
      await h.settle(tester);
      expect(controller.camera.zoom, greaterThan(before));
      expect(page.pixels, pageBefore);
      expect(tester.takeException(), isNull);
    });

    for (final fail in [false, true]) {
      testWidgets('빈 지도·오류 안내도 큰 글꼴에서 스크롤할 수 있다: error=$fail', (tester) async {
        final h = _Harness(mode: AppMode.standalone);
        await h.pump(
          tester,
          size: const Size(360, 640),
          textScale: 2,
          bottomInset: 48,
          empty: true,
          fail: fail,
        );
        final emptyMessage = find.text(
          '표시할 공식 좌표가 없습니다.\n신고를 동기화한 뒤 다시 확인해 주세요.',
        );
        await tester.ensureVisible(emptyMessage);
        await h.settle(tester);
        expect(emptyMessage.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        if (fail) expect(find.textContaining('지도 조회 테스트 오류'), findsOneWidget);
      });
    }
  });

  group('SQ-U11 위치 권한은 버튼을 누르고 설명을 본 뒤에만 요청', () {
    testWidgets('화면 진입만으로는 권한을 요청하지 않는다', (tester) async {
      final h = _Harness();
      await h.pump(tester);
      expect(h.location.requests, 0);
      expect(find.byType(AlertDialog), findsNothing);
      // 권한이 없을 때 진입만으로 "위치 꺼짐" 오류 아이콘을 띄우지 않는다.
      expect(find.byIcon(Icons.my_location), findsOneWidget);
    });

    testWidgets('버튼 → 설명 창 → 취소면 요청하지 않고, 허용이면 요청한다', (tester) async {
      final h = _Harness(
        location: _FakeLocation(result: LocationPermission.whileInUse),
      );
      await h.pump(tester);

      await h.tapCurrentLocation(tester);
      await h.settle(tester);
      expect(find.text('지도에서 내 위치로 이동하려면 위치 권한이 필요합니다.'), findsOneWidget);
      await tester.tap(find.text('취소'));
      await h.settle(tester);
      expect(h.location.requests, 0);
      expect(find.byType(AlertDialog), findsNothing);

      await h.tapCurrentLocation(tester);
      await h.settle(tester);
      await tester.tap(find.text('허용'));
      await h.settle(tester);
      expect(h.location.requests, 1);
      expect(h.location.positions, 1);
      expect(h.lastBounds, isNotNull, reason: '현재 위치로 옮긴 뒤 새 영역의 핀을 읽는다');
    });

    testWidgets('영구 거부면 설정으로 가는 SnackBar 를 그대로 보인다', (tester) async {
      final h = _Harness(
        location: _FakeLocation(result: LocationPermission.deniedForever),
      );
      await h.pump(tester);
      await h.tapCurrentLocation(tester);
      await h.settle(tester);
      await tester.tap(find.text('허용'));
      await h.settle(tester);
      expect(h.location.requests, 1);
      expect(find.text('위치 권한이 차단되어 있습니다.'), findsOneWidget);
      expect(find.widgetWithText(SnackBarAction, '설정'), findsOneWidget);
    });

    testWidgets('이미 허용돼 있으면 설명 창 없이 현재 위치를 쓴다', (tester) async {
      final h = _Harness(location: _FakeLocation(granted: true));
      await h.pump(tester);
      expect(h.location.requests, 0);
      expect(h.location.positions, 1);
      await h.tapCurrentLocation(tester);
      await h.settle(tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(h.location.requests, 0);
      expect(h.location.positions, 2);
    });
  });

  group('SQ-P05 마커 캐시와 Provider 구독 축소', () {
    testWidgets('첫 진입은 제스처·위치 없이도 첫 프레임 뒤 뷰포트 조회를 정확히 1회 더 한다', (tester) async {
      final h = _Harness();
      await h.pump(tester);
      // 첫 조회는 전국(bounds 없음), 지도가 붙은 뒤 현재 영역으로 한 번 더 읽는다.
      await tester.pump(const Duration(seconds: 1));
      await h.settle(tester);
      expect(h.loads, 2);
      final b = h.lastBounds;
      expect(b, isNotNull, reason: '두 번째 조회는 뷰포트 bounds를 가져야 한다');
      expect(b, hasLength(4));
      // 더 이상 늘지 않는다(같은 영역 재예약 없음).
      await tester.pump(const Duration(seconds: 2));
      expect(h.loads, 2);
    });

    testWidgets('조회 결과가 같으면 다시 그려도 같은 마커 리스트 인스턴스를 쓴다', (tester) async {
      final h = _Harness();
      await h.pump(tester);
      final before = _clusterMarkers(tester);
      expect(before, hasLength(3));

      // 테마가 바뀌어 화면이 다시 build 되어도 조회 결과는 같다.
      h.brightness.value = Brightness.dark;
      await h.settle(tester);
      await tester.pump(const Duration(seconds: 1));
      expect(identical(_clusterMarkers(tester), before), isTrue);
      expect(h.loads, 2);
    });

    testWidgets('관련 없는 Provider 알림은 재조회하지 않고, 데이터 범위가 바뀌면 다시 조회한다', (
      tester,
    ) async {
      final h = _Harness();
      await h.pump(tester);
      final before = _clusterMarkers(tester);

      h.provider.notifyUnrelated();
      await h.settle(tester);
      expect(h.loads, 2);
      expect(identical(_clusterMarkers(tester), before), isTrue);

      h.provider.bumpEpoch();
      await h.settle(tester);
      expect(h.loads, 3);
      expect(identical(_clusterMarkers(tester), before), isFalse);
      expect(_clusterMarkers(tester), hasLength(3));
    });
  });

  group('SQ-P02 자료 변경 신호', () {
    testWidgets('통계 탭 진입 신호로는 다시 조회하지 않고, 실제 변경이면 한 번 다시 조회한다', (tester) async {
      final h = _Harness();
      await h.pump(tester);
      expect(h.loads, 2);

      h.provider.bumpStatsRefresh();
      await h.settle(tester);
      expect(h.loads, 2);

      h.provider.markDataChanged();
      await h.settle(tester);
      expect(h.loads, 3);
    });

    testWidgets('다른 화면에 가려진 동안의 변경은 다시 보일 때 한 번만 조회한다', (tester) async {
      final h = _Harness();
      await h.pump(tester);
      expect(h.loads, 2);

      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('위 화면')),
        ),
      );
      await tester.pumpAndSettle();
      h.provider.markDataChanged();
      h.provider.markDataChanged();
      await h.settle(tester);
      expect(h.loads, 2, reason: '가려진 지도는 조회하지 않는다');

      navigator.pop();
      await tester.pumpAndSettle();
      await h.settle(tester);
      expect(h.loads, 3);
    });
  });

  group('핀 기준 토글(위도·경도/주소)', () {
    testWidgets('전환하면 다시 조회하고 주소 모드 안내를 보인다', (tester) async {
      final h = _Harness();
      await h.pump(tester);
      expect(h.loads, 2);
      expect(h.lastPinBasis, 'coords');
      expect(find.text('핀 기준'), findsOneWidget);
      expect(
        find.text('같은 주소의 신고를 한 핀으로 묶고, 그 주소에서 가장 많이 신고된 공식 좌표에 표시합니다.'),
        findsNothing,
      );

      await tester.tap(find.widgetWithText(ChoiceChip, '주소'));
      await h.settle(tester);
      expect(h.loads, 3);
      expect(h.lastPinBasis, 'address');
      expect(
        find.text('같은 주소의 신고를 한 핀으로 묶고, 그 주소에서 가장 많이 신고된 공식 좌표에 표시합니다.'),
        findsOneWidget,
      );

      await tester.tap(find.widgetWithText(ChoiceChip, '위도·경도'));
      await h.settle(tester);
      expect(h.loads, 4);
      expect(h.lastPinBasis, 'coords');
      expect(
        find.text('같은 주소의 신고를 한 핀으로 묶고, 그 주소에서 가장 많이 신고된 공식 좌표에 표시합니다.'),
        findsNothing,
      );
    });
  });

  group('핀 기준: 구 서버(Sol 1차 M4)', () {
    testWidgets('주소 기준을 모르는 서버면 토글을 위도·경도로 되돌리고 안내한다', (tester) async {
      final h = _Harness(serverKnowsPinBasis: false);
      await h.pump(tester);
      await tester.tap(find.widgetWithText(ChoiceChip, '주소'));
      await h.settle(tester);
      expect(h.lastPinBasis, 'address');
      ChoiceChip chip(String label) =>
          tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, label));
      expect(chip('위도·경도').selected, isTrue);
      expect(chip('주소').selected, isFalse);
      expect(find.text('앱을 최신 버전으로 업데이트하면 주소 기준을 쓸 수 있어요.'), findsOneWidget);
      expect(
        find.text('같은 주소의 신고를 한 핀으로 묶고, 그 주소에서 가장 많이 신고된 공식 좌표에 표시합니다.'),
        findsNothing,
      );
      // 다시 주소를 누르면 서버에 다시 묻는다(서버가 업데이트됐을 수 있다).
      final before = h.loads;
      await tester.tap(find.widgetWithText(ChoiceChip, '주소'));
      await h.settle(tester);
      expect(h.loads, before + 1);
      expect(h.lastPinBasis, 'address');
    });
  });

  testWidgets('SQ-U10 지도에 OpenStreetMap 출처를 보인다', (tester) async {
    final h = _Harness();
    await h.pump(tester);
    expect(find.text('© OpenStreetMap contributors'), findsOneWidget);
    expect(find.bySemanticsLabel('OpenStreetMap 저작권 안내 열기'), findsOneWidget);
  });

  testWidgets('SQ-U03 다크 테마에서도 마커 라벨은 시·군·구 이름을 읽을 수 있는 대비로 보인다', (
    tester,
  ) async {
    final h = _Harness();
    h.brightness.value = Brightness.dark;
    await h.pump(tester);
    for (final name in ['강남구 외', '제주시']) {
      final finder = find.text(name);
      expect(finder, findsOneWidget);
      final paragraph = tester.renderObject<RenderParagraph>(finder);
      final style = paragraph.text.style!;
      expect(style.fontSize, greaterThanOrEqualTo(11));
      expect(
        contrastRatio(style.color!, MapMarkerRegionPill.background),
        greaterThanOrEqualTo(4.5),
      );
    }
    expect(find.textContaining('지도 구역 집계'), findsNothing);
  });

  testWidgets('SQ-U24 지도에 접이식 과태료율 범례가 있다', (tester) async {
    final semantics = tester.ensureSemantics();
    final h = _Harness();
    await h.pump(tester);
    expect(find.byType(MapFineRateLegend), findsOneWidget);
    expect(find.text('과태료율 60% 이상'), findsNothing);
    await tester.tap(find.text('과태료율'));
    await h.settle(tester);
    expect(find.text('과태료율 60% 이상'), findsOneWidget);
    expect(find.text('과태료율 50~60%'), findsOneWidget);
    expect(find.text('과태료율 50% 미만'), findsOneWidget);
    // 마커는 색 말고도 스크린리더 문구로 구간을 알린다.
    // 첫 화면 뒤 뷰포트 조회가 끝나면 가까운 서울 두 지점은 구 단위 묶음 마커가 된다.
    expect(find.bySemanticsLabel('강남구 외, 7건 묶음'), findsOneWidget);
    expect(find.bySemanticsLabel('제주시, 3건, 과태료율 50% 미만'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('MAP-P3-A 단일 핀의 과태료율 구간 semantics (묶음 아님)', (tester) async {
    final semantics = tester.ensureSemantics();
    final base = _payload();
    final h = _Harness(
      mapPayload: ReportMapPayload(
        points: [
          _point(37.5, 127.03, '서울특별시 강남구 테헤란로 1', total: 5, fines: 4),
          _point(33.5, 126.53, '제주특별자치도 제주시 문연로 6', total: 3, fines: 1),
        ],
        meta: base.meta,
      ),
    );
    await h.pump(tester);
    await tester.pump(const Duration(seconds: 1));
    await h.settle(tester);
    expect(find.bySemanticsLabel('강남구, 5건, 과태료율 60% 이상'), findsOneWidget);
    expect(find.bySemanticsLabel('제주시, 3건, 과태료율 50% 미만'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('SQ-U02 주소 모드 지도 "리스트 보기" 드릴다운은 공용 필터를 바꾸지 않는다', (tester) async {
    final h = _Harness(initialPinBasis: 'address');
    await h.pump(tester);
    expect(h.provider.filter, const ReportFilter());

    // 첫 클러스터 애니메이션이 끝나야 마커 탭을 받는다.
    await tester.pump(const Duration(seconds: 2));
    // 지도 제스처(두 번 탭 확대 등)와 경합하지 않도록 마커의 탭 처리기를 직접 부른다.
    final markerTap = tester
        .widgetList<GestureDetector>(
          find.ancestor(
            of: find.text('제주시'),
            matching: find.byType(GestureDetector),
          ),
        )
        .firstWhere((g) => g.onTap != null);
    markerTap.onTap!();
    await h.settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(find.text('리스트 보기'));
    await tester.tap(find.text('리스트 보기'));
    await h.settle(tester);
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('제주특별자치도 제주시 문연로 6 · 신고'), findsOneWidget);
    expect(find.text('위반장소: 제주특별자치도 제주시 문연로 6'), findsOneWidget);
    expect(h.provider.filter, const ReportFilter());
    expect(h.provider.hasFilter, isFalse);

    await tester.pageBack();
    await h.settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(h.provider.filter, const ReportFilter());
  });
  testWidgets('여러 좌표 셀 탭은 목록을 열지 않고 확대한다', (tester) async {
    final h = _Harness();
    await h.pump(tester);
    await tester.pump(const Duration(seconds: 2));
    final map = tester.widget<FlutterMap>(find.byType(FlutterMap));
    final before = map.mapController!.camera.zoom;
    final markerTap = tester
        .widgetList<GestureDetector>(
          find.ancestor(
            of: find.text('강남구 외'),
            matching: find.byType(GestureDetector),
          ),
        )
        .firstWhere((g) => g.onTap != null);
    markerTap.onTap!();
    await h.settle(tester);
    expect(map.mapController!.camera.zoom, greaterThan(before));
    expect(find.byType(ReportListScreen), findsNothing);
    expect(find.text('리스트 보기'), findsNothing);
  });

  testWidgets('좌표 핀의 리스트 보기는 주소 대신 원좌표 조건을 전달한다', (tester) async {
    final h = _Harness();
    await h.pump(tester);
    await tester.pump(const Duration(seconds: 2));
    final markerTap = tester
        .widgetList<GestureDetector>(
          find.ancestor(
            of: find.text('제주시'),
            matching: find.byType(GestureDetector),
          ),
        )
        .firstWhere((g) => g.onTap != null);
    markerTap.onTap!();
    await h.settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(find.text('리스트 보기'));
    await tester.tap(find.text('리스트 보기'));
    await h.settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    final filter = tester
        .widget<ReportListScreen>(find.byType(ReportListScreen))
        .filter!;
    expect(filter.coordinates, (latitude: 33.5, longitude: 126.53));
    expect(filter.location, isEmpty);
    expect(find.text('위도·경도: 33.5, 126.53'), findsOneWidget);
    expect(h.provider.filter, const ReportFilter());
  });

  testWidgets('라벨 off/on은 즉시 렌더와 터치 영역에 반영되고 원의 위치를 유지한다', (tester) async {
    final h = _Harness();
    await h.pump(tester);
    await tester.pump(const Duration(seconds: 2));
    final before = _clusterMarkers(tester);
    final circleCenter = tester.getCenter(find.text('3'));
    expect(find.byType(MapMarkerRegionPill), findsWidgets);
    final loads = h.loads;
    double top(Marker marker) => (marker.alignment!.y - 1) * marker.height / 2;
    await h.provider.setShowMapAddressLabels(false);
    await h.settle(tester);
    final after = _clusterMarkers(tester);
    expect(find.byType(MapMarkerRegionPill), findsNothing);
    expect(tester.getCenter(find.text('3')), circleCenter);
    expect(after.length, before.length);
    for (var i = 0; i < before.length; i++) {
      expect(after[i].point, before[i].point);
      expect(after[i].width, lessThan(before[i].width));
      expect(after[i].height, lessThan(before[i].height));
      expect(top(after[i]), closeTo(top(before[i]), 1e-10));
    }
    expect(h.loads, loads, reason: '표시 설정만으로 DB를 다시 읽지 않는다');
    final semantics = tester.ensureSemantics();
    expect(find.bySemanticsLabel('제주시, 3건, 과태료율 50% 미만'), findsOneWidget);
    semantics.dispose();
    await h.provider.setShowMapAddressLabels(true);
    await h.settle(tester);
    expect(find.byType(MapMarkerRegionPill), findsWidgets);
    expect(_clusterMarkers(tester).first.width, before.first.width);
  });
  testWidgets('가까운 핀을 묶은 클러스터 라벨도 설정에 따라 숨긴다', (tester) async {
    final semantics = tester.ensureSemantics();
    final h = _Harness(
      mapPayload: ReportMapPayload(
        points: [
          _point(-0.001, 0, '예시시 첫 주소', total: 1, fines: 0),
          _point(0.001, 0, '예시시 둘째 주소', total: 1, fines: 0),
        ],
        meta: _payload().meta,
      ),
    );
    await h.pump(tester);
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(MapMarkerRegionPill), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'2건 묶음$')), findsOneWidget);
    final center = tester.getCenter(find.text('2'));
    await h.provider.setShowMapAddressLabels(false);
    await h.settle(tester);
    expect(find.byType(MapMarkerRegionPill), findsNothing);
    expect(find.bySemanticsLabel(RegExp(r'2건 묶음$')), findsOneWidget);
    expect(tester.getCenter(find.text('2')), center);
    final options = tester
        .widget<MarkerClusterLayerWidget>(find.byType(MarkerClusterLayerWidget))
        .options;
    expect(options.size, const Size(62, 62));
    await h.provider.setShowMapAddressLabels(true);
    await h.settle(tester);
    expect(find.byType(MapMarkerRegionPill), findsOneWidget);
    semantics.dispose();
  });

  testWidgets(
    'review failed mode switch must not reinterpret visible address pin',
    (tester) async {
      final h = _Harness(initialPinBasis: 'address', failBasis: 'coords');
      await h.pump(tester);
      await tester.pump(const Duration(seconds: 2));
      await tester.tap(find.widgetWithText(ChoiceChip, '위도·경도'));
      await h.settle(tester);
      // Failed replacement query retains the address payload/markers.
      expect(h.lastPinBasis, 'coords');
      await tester.pump(const Duration(seconds: 2));
      final markerTap = tester
          .widgetList<GestureDetector>(
            find.ancestor(
              of: find.text('제주시'),
              matching: find.byType(GestureDetector),
            ),
          )
          .firstWhere((g) => g.onTap != null);
      markerTap.onTap!();
      await h.settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.ensureVisible(find.text('리스트 보기'));
      await tester.tap(find.text('리스트 보기'));
      await h.settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      final filter = tester
          .widget<ReportListScreen>(find.byType(ReportListScreen))
          .filter!;
      expect(
        filter.location,
        '제주특별자치도 제주시 문연로 6',
        reason:
            'The still-visible address pin must keep its address semantics, or be disabled until replacement succeeds.',
      );
      expect(filter.toSearchJson().containsKey('coordinates'), isFalse);
    },
  );
  for (final initial in ['address', 'coords']) {
    final target = initial == 'address' ? 'coords' : 'address';
    final targetLabel = target == 'coords' ? '위도·경도' : '주소';
    for (final outcome in ['success', 'delayed', 'failed']) {
      testWidgets('모드 전환 $initial → $target $outcome: 핀 건수와 목록 조건 일치', (
        tester,
      ) async {
        final replacement = Completer<ReportMapPayload>();
        final h = _Harness(
          initialPinBasis: initial,
          reports: _modeSwitchReports(),
          payloadLoader:
              ({
                bounds,
                required zoom,
                year,
                required category,
                required pinBasis,
              }) async {
                if (pinBasis == initial) return _modeSwitchPayload(initial);
                if (outcome == 'failed') throw StateError('replacement failed');
                if (outcome == 'delayed') return replacement.future;
                return _modeSwitchPayload(target);
              },
        );
        await h.pump(tester);
        await tester.pump(const Duration(seconds: 2));
        await tester.tap(find.widgetWithText(ChoiceChip, targetLabel));
        await h.settle(tester);
        expect(h.lastPinBasis, target);
        if (outcome == 'success') {
          await _openModeSwitchSheet(tester, h, target);
          await _checkModeSwitchList(tester, h, target);
        } else {
          // 지연·실패 뒤 남은 이전 payload의 건수·목록 조건을 확인한다.
          await _openModeSwitchSheet(tester, h, initial);
          await _checkModeSwitchList(tester, h, initial);
          if (outcome == 'delayed') {
            // 새 결과가 시트 뒤에서 도착해도 이미 열린 시트의 기준은 유지한다.
            await _openModeSwitchSheet(tester, h, initial);
            replacement.complete(_modeSwitchPayload(target));
            await h.settle(tester);
            await _checkModeSwitchList(tester, h, initial);
            // 교체된 새 핀만 새 payload의 기준·건수로 연다.
            await _openModeSwitchSheet(tester, h, target);
            await _checkModeSwitchList(tester, h, target);
          }
        }
        expect(tester.takeException(), isNull);
      });
    }
  }

  // S20-MAP-ENTRY: 공유 시작 버튼이 지도 겹침에만 있어, 지도가 빈 안내로 바뀌면 사라졌다.
  testWidgets('no coordinates: the empty notice still shows the share button', (
    tester,
  ) async {
    final h = _Harness(sharingActive: false, mode: AppMode.standalone);
    await h.pump(tester, empty: true);
    expect(
      find.text('표시할 공식 좌표가 없습니다.\n신고를 동기화한 뒤 다시 확인해 주세요.'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('map-share-setup-button')), findsOneWidget);
    expect(find.text('지도에 자료 공유하기'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // S20-MAP-ENTRY: 좌표 있는 신고가 있는데 이번 화면 범위에 점이 없으면 빈 안내로 지도를 없애지 않는다.
  // 지도를 없애면 다시 읽을 범위를 바꿀 방법이 없어 좁은 범위에 갇혔다.
  testWidgets('reports with coordinates but none in this view keep the map', (
    tester,
  ) async {
    final h = _Harness(
      sharingActive: false,
      mode: AppMode.standalone,
      payloadLoader:
          ({bounds, required zoom, year, required category, required pinBasis}) async =>
              ReportMapPayload(points: const [], meta: _payload().meta),
    );
    await h.pump(tester);
    expect(find.textContaining('표시할 공식 좌표가 없습니다'), findsNothing);
    expect(find.byType(FlutterMap), findsOneWidget);
    expect(find.byKey(const ValueKey('map-share-setup-button')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unselected phone shows the share button and opens setup', (
    tester,
  ) async {
    final h = _Harness(sharingActive: false);
    await h.pump(tester);
    expect(find.byKey(const ValueKey('map-share-setup-button')), findsOneWidget);
    expect(find.text('지도에 자료 공유하기'), findsOneWidget);
    expect(
      find.text('공유하지 않아도 앱을 계속 쓸 수 있어요.'),
      findsOneWidget,
    );
    expect(find.byType(MapCommunityMapButton), findsNothing);
    await tester.tap(find.byKey(const ValueKey('map-share-setup-button')));
    await h.settle(tester);
    expect(find.byType(SharingSetupScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('sharing phone keeps the community map button', (tester) async {
    final h = _Harness(sharingActive: true);
    await h.pump(tester);
    expect(find.byType(MapCommunityMapButton), findsOneWidget);
    expect(find.byKey(const ValueKey('map-share-setup-button')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('read-only Fold keeps the map and offers setup, unknown keeps reading', (tester) async {
    final h = _Harness(sharingActive: true, mode: AppMode.standalone);
    h.gate.superseded = true;
    await h.pump(tester);
    expect(find.byType(MapCommunityMapButton), findsOneWidget);
    expect(find.byKey(const ValueKey('map-share-setup-button')), findsOneWidget);
    expect(find.byType(SharingSetupScreen), findsNothing);
    h.gate.superseded = false;
    h.gate.verifying = true;
    h.gate.notifyListeners();
    await h.settle(tester);
    expect(find.byType(MapCommunityMapButton), findsOneWidget);
    expect(find.byKey(const ValueKey('map-share-setup-button')), findsNothing);
    expect(find.text('이 휴대폰의 공유 상태를 확인하고 있어요.'), findsOneWidget);
  });

  testWidgets('unavailable sharing startup is shown on the map and in settings', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.disconnected);
    final gate = CommunityGate(
      auth: auth,
      appMode: () => 'standalone',
      configStatus: () => 'ok',
      sharingStartup: SharingStartupPhase.waitingForWorker,
    );
    addTearDown(gate.dispose);
    final h = _Harness(mode: AppMode.standalone);
    await h.pump(tester, communityGate: gate, empty: true);
    expect(find.text('이 휴대폰의 공유 상태를 확인하고 있어요.'), findsOneWidget);

    gate.publishSharingStartup(SharingStartupPhase.unavailable);
    await h.settle(tester);
    final unavailable = find.text('이 휴대폰의 공유 준비를 마치지 못했어요.');
    expect(unavailable, findsOneWidget);
    expect(find.byKey(const ValueKey('map-share-setup-button')), findsNothing);
    expect(find.text('이 휴대폰의 공유 상태를 확인하고 있어요.'), findsNothing);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: CommunityAccountCard(service: auth, gate: gate)),
    ));
    await tester.pumpAndSettle();
    expect(unavailable, findsOneWidget);
    expect(find.text('공유 중'), findsNothing);
  });

  for (final fixture in ['E1 active XML and backup', 'E2 active backup only']) {
    testWidgets('$fixture stops checking after the startup reread fails', (tester) async {
      const channel = MethodChannel('com.fentanest.app_file_storage/files');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final dir = Directory.systemTemp.createTempSync('map-sharing-startup-');
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.disconnected);
      final gate = CommunityGate(
        auth: auth,
        appMode: () => 'standalone',
        configStatus: () => 'ok',
        sharingStartup: SharingStartupPhase.preparing,
      );
      CommunityAssembly.resetForTest();
      addTearDown(() {
        CommunityAssembly.resetForTest();
        messenger.setMockMethodCallHandler(channel, null);
        gate.dispose();
        dir.deleteSync(recursive: true);
      });
      final calls = <String>[];
      final phases = <SharingStartupPhase?>[];
      gate.addListener(() => phases.add(gate.sharingStartup));
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'transferFenceCommunity') return null;
        expect(call.method, 'transferEvidence');
        // Both device fixtures return this refusal before any move.
        throw PlatformException(code: 'RECOVERY_SOURCE', details: 'changedFamily');
      });
      final h = _Harness(mode: AppMode.standalone);
      await h.pump(tester, communityGate: gate, empty: true);
      final checking = find.text('이 휴대폰의 공유 상태를 확인하고 있어요.');
      final setup = find.text('공유 설정으로 이동');
      expect(checking, findsOneWidget);
      expect(setup, findsNothing);
      await tester.runAsync(() async {
        await CommunityAssembly.startForeground(
          gate: gate,
          runTransfer: (waiting) => TransferIntakeRunner(
            channel: channel,
            android: true,
            restartRequests: SharingRestartRequestStore(noBackupRoot: dir.path),
            onWorkerWait: waiting,
          ).run(),
          open: () async => fail('a refused intake cannot open shared storage'),
          startSharingWork: () async => fail('a refused intake cannot start sharing'),
        );
      });
      await h.settle(tester);
      expect(phases, contains(SharingStartupPhase.changedFamily));
      expect(checking, findsNothing);
      expect(find.text('이 휴대폰의 공유 준비를 마치지 못했어요.'), findsOneWidget);
      expect(gate.retrySharingStartup, isNotNull);
      expect(calls, [
        'transferFenceCommunity', 'transferEvidence',
        'transferFenceCommunity', 'transferEvidence',
      ]);
      expect(setup, findsOneWidget);
      messenger.setMockMethodCallHandler(channel, null);
      await tester.tap(setup);
      await h.settle(tester);
      expect(find.byType(SharingSetupScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'the completed fixed startup failure opens sharing entry and stops automatic installation retries',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: jsonEncode({
          'user_id': 'fixture-owner',
          'login_instance': 'fixture-login',
          'state': 'active',
          'access_token': 'synthetic',
          'refresh_token': 'synthetic',
          'expires_at': 4102444800,
        }),
      });
      final originalBootstrap = AuthCommitFenceBindings.productBootstrap;
      final originalTransitions = AuthCommitFenceBindings.sessionTransitions;
      AuthCommitFenceBindings.sessionTransitions = null;
      final attempts = <Completer<AuthProductResources>>[];
      AuthCommitFenceBindings.productBootstrap = () {
        final result = Completer<AuthProductResources>();
        attempts.add(result);
        return result.future;
      };
      final auth = CommunityAuthService(
        config: testAuthConfig(), storage: const FlutterSecureStorage(),
      );
      final gate = CommunityGate(
        auth: auth,
        appMode: () => 'standalone',
        configStatus: () => 'ok',
        sharingStartup: SharingStartupPhase.ready,
      );
      addTearDown(() {
        gate.dispose();
        auth.state.dispose();
        AuthCommitFenceBindings.productBootstrap = originalBootstrap;
        AuthCommitFenceBindings.sessionTransitions = originalTransitions;
      });
      const checking = '이 휴대폰의 공유 상태를 확인하고 있어요.';
      const repair = '이 휴대폰의 예전 공유 기록을 정리해야 공유를 이어 갈 수 있어요.';
      final mapButton = find.byKey(const ValueKey('map-share-setup-button'));
      final settingsButton = find.widgetWithText(TextButton, '지도에 자료 공유하기');
      final h = _Harness(mode: AppMode.standalone);
      final pending = auth.load();
      await h.pump(tester, communityGate: gate, empty: true);
      expect(attempts, hasLength(1));
      expect(mapButton, findsNothing);
      expect(find.text(checking), findsOneWidget);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: CommunityAccountCard(service: auth, gate: gate)),
      ));
      await tester.pumpAndSettle();
      expect(settingsButton, findsNothing);
      expect(find.text(checking), findsOneWidget);

      attempts.single.completeError(
        const AuthFenceWait('bootstrap_legacy_read_malformed'),
      );
      await pending;
      await tester.pumpAndSettle();
      expect(auth.verifiedGateSession, isNull);
      expect(gate.state.state, 'verification_required');
      expect(find.text(checking), findsNothing);
      expect(find.text(repair), findsOneWidget);
      expect(settingsButton, findsOneWidget);
      final restored = _Harness(mode: AppMode.standalone);
      await restored.pump(tester, communityGate: gate, empty: true);
      expect(mapButton, findsOneWidget);
      expect(find.text(repair), findsOneWidget);
      expect(find.text(checking), findsNothing);

      for (var i = 0; i < 4; i++) {
        gate.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await restored.settle(tester);
      }
      expect(attempts, hasLength(1));
      await tester.tap(mapButton);
      await restored.settle(tester);
      expect(find.byType(SharingSetupScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());

      // An explicit recovery action still retries. Its transient result
      // returns to checking and does not retain the prior fixed failure.
      final retry = auth.load();
      await tester.pump();
      expect(attempts, hasLength(2));
      attempts.last.completeError(const AuthStorageWait());
      await retry;
      expect(auth.fixedPreparationFailure, isNull);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: CommunityAccountCard(service: auth, gate: gate)),
      ));
      await tester.pumpAndSettle();
      expect(find.text(checking), findsOneWidget);
      expect(settingsButton, findsNothing);
    },
  );

  testWidgets('pending startup recovery keeps the map sharing entry and shows sign-in guidance', (tester) async {
    final fixture = FenceFixture();
    final before = await tester.runAsync(() async {
      await fixture.open();
      final target = AuthTransitionTarget.officialScope('A', 'A-1', 'a' * 64);
      await fixture.store.db.update('auth_authority', {
        'phase': 'transitioning',
        'pending_op_id': 'fixture-change',
        'transition_kind': target.kind.name,
        'target_descriptor': target.descriptor,
      });
      await fixture.store.setContext({'dataset_key': 'a' * 64});
      await fixture.store.setMeta('access_denial_revision_v1', '7');
      return await fixture.store.context();
    });
    addTearDown(fixture.close);
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode({
        'user_id': 'A',
        'login_instance': 'A-1',
        'state': 'active',
        'access_token': 'synthetic',
        'refresh_token': 'synthetic',
        'expires_at': 4102444800,
      }),
    });
    final auth = CommunityAuthService(
      config: testAuthConfig(),
      storage: const FlutterSecureStorage(),
      sessionTransitions: ControllerSessionTransitions(fixture.controller),
    );
    final gate = CommunityGate(
      auth: auth,
      store: fixture.store,
      appMode: () => 'standalone',
      configStatus: () => 'ok',
    );
    addTearDown(() {
      gate.dispose();
      auth.state.dispose();
    });
    final h = _Harness(mode: AppMode.standalone);
    await h.pump(tester, communityGate: gate, empty: true);
    final shareEntry = find.byKey(const ValueKey('map-share-setup-button'));
    expect(shareEntry, findsNothing, reason: 'storage has not been read yet');

    await tester.runAsync(() async {
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.reauthRequired);
      expect(auth.verifiedGateSession, isNull);
      expect((await gate.requireFreshSharing()).canEnter, isFalse);
      expect(await fixture.store.meta('access_explicit_denial_v1'), isNull);
      expect(await fixture.store.meta('access_denial_revision_v1'), '7');
      expect(await fixture.store.context(), before);
    });
    await h.settle(tester);
    final mapEntryVisible = shareEntry.evaluate().isNotEmpty;
    final mapExplainsLogin = find.text('공유하려면 다시 로그인해 주세요.').evaluate().isNotEmpty;

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: CommunityAccountCard(service: auth, gate: gate)),
    ));
    await tester.pumpAndSettle();
    expect(
      (mapEntryVisible, mapExplainsLogin, find.text('다시 로그인 필요').evaluate().isNotEmpty),
      (true, true, true),
    );
    expect(find.textContaining('지도 탭의 "지도에 자료 공유하기"'), findsOneWidget);
    expect(find.text('공유 중'), findsNothing);
  });

  testWidgets('첫 진입 맞춘 카메라 타일이 회색으로 고착되지 않는다', (tester) async {
    // 타일 PNG의 디코딩을 끝낸 뒤 지도를 띄워 앞 테스트의 이미지 캐시에 의존하지 않는다.
    await tester.pumpWidget(const SizedBox.shrink());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(
      () => precacheImage(MemoryImage(_transparentPng), context),
    );

    final base = _payload();
    final cluster = ReportMapPoint(
      isCluster: true,
      lat: 36.4,
      lng: 127.9,
      address: '전국 묶음',
      region: '',
      total: 10,
      minLat: 35.18,
      maxLat: 37.55,
      minLng: 126.98,
      maxLng: 129.07,
      statusBreakdown: const [],
      dispositionBreakdown: const [],
      agencyBreakdown: const [],
      categoryBreakdown: const [],
    );
    final h = _Harness(
      mapPayload: ReportMapPayload(
        points: [cluster],
        meta: ReportMapMeta(
          availableYears: base.meta.availableYears,
          currentYear: base.meta.currentYear,
          selectedCategory: base.meta.selectedCategory,
          dedupeMode: base.meta.dedupeMode,
          pinBasis: base.meta.pinBasis,
          totalReports: 10,
          geocodedReports: 10,
          missingReports: 0,
          addressGroups: 1,
          agencyCount: 0,
        ),
      ),
    );
    await h.pump(tester);
    await tester.pump(const Duration(seconds: 1));
    await h.settle(tester);
    await tester.pumpAndSettle();
    await h.settle(tester);

    // 틀이 붙은 뒤 처음 한 번만 현재 영역을 다시 읽는다.
    expect(h.loads, 2);
    final tileRaws = find.descendant(
      of: find.byType(TileLayer),
      matching: find.byType(RawImage),
    );
    expect(tileRaws, findsWidgets);
    for (final raw in tester.widgetList<RawImage>(tileRaws)) {
      expect(raw.image, isNotNull);
    }

    // 단일 묶음 점의 사전 추측 배율(14)보다 맞춘 뒤 배율이 작아야 한다.
    final controller = tester
        .widget<FlutterMap>(find.byType(FlutterMap))
        .mapController!;
    expect(controller.camera.zoom, lessThan(14.0));
    final fitted = controller.camera.visibleBounds;
    final second = h.lastBounds!;
    expect(second[0], closeTo(fitted.south, 1e-6));
    expect(second[1], closeTo(fitted.west, 1e-6));
    expect(second[2], closeTo(fitted.north, 1e-6));
    expect(second[3], closeTo(fitted.east, 1e-6));

    // 필터 전환으로 지도가 다시 붙어도 타일이 깨지지 않고 이전 범위를 유지한다.
    final boundsBefore = List<double>.of(second);
    await tester.tap(find.widgetWithText(ChoiceChip, '주소'));
    await tester.pump(const Duration(seconds: 1));
    await h.settle(tester);
    await tester.pumpAndSettle();
    await h.settle(tester);
    final remountedRaws = find.descendant(
      of: find.byType(TileLayer),
      matching: find.byType(RawImage),
    );
    expect(remountedRaws, findsWidgets);
    for (final raw in tester.widgetList<RawImage>(remountedRaws)) {
      expect(raw.image, isNotNull);
    }
    expect(h.lastBounds, boundsBefore);
    expect(tester.takeException(), isNull);
  });

  for (final brightness in Brightness.values) {
    for (final scale in [1.3, 2.0]) {
      testWidgets('좁은 화면 공유 안내는 표면 위·겹침 없이·짧은 라벨로 보인다 ${brightness.name}-$scale', (
        tester,
      ) async {
        const notice = '공유하지 않아도 앱을 계속 쓸 수 있어요.';
        final h = _Harness(sharingActive: false);
        h.brightness.value = brightness;
        await h.pump(
          tester,
          size: const Size(360, 800),
          textScale: scale,
        );
        await tester.pump(const Duration(seconds: 1));
        await h.settle(tester);
        expect(tester.takeException(), isNull);

        // 안내 문구는 표면(MapOverlayNotice) 안에 그려진다.
        expect(
          find.descendant(
            of: find.byType(MapOverlayNotice),
            matching: find.text(notice),
          ),
          findsOneWidget,
        );
        final noticeMaterial = tester.widget<Material>(
          find
              .descendant(
                of: find.byType(MapOverlayNotice),
                matching: find.byType(Material),
              )
              .first,
        );
        expect(noticeMaterial.color, isNotNull);
        expect(noticeMaterial.color!.a, greaterThan(0.9));
        expect(noticeMaterial.shape, isA<RoundedRectangleBorder>());

        // 범례·안내·공유 버튼이 서로 겹치지 않는다.
        final legendRect = tester.getRect(find.byType(MapFineRateLegend));
        final noticeRect = tester.getRect(find.byType(MapOverlayNotice));
        final shareRect = tester.getRect(
          find.byKey(const ValueKey('map-share-setup-button')),
        );
        expect(legendRect.overlaps(noticeRect), isFalse);
        expect(legendRect.overlaps(shareRect), isFalse);
        expect(noticeRect.overlaps(shareRect), isFalse);

        // 좁은 화면(compact)에서도 짧은 라벨이 보이고 탭하면 공유 설정이 열린다.
        expect(find.text('자료 공유하기'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('map-share-setup-button')));
        await h.settle(tester);
        expect(find.byType(SharingSetupScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

}
