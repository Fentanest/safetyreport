// 합성 자료로 실DB 전용 시험(test/widgets/report_map_viewport_real_db_test.dart)의
// 요구를 기본 실행에서 지킨다. 실제 좌표·주소·개인정보 없음. 가짜 타일과
// 영역에서 파생된 합성 핀으로 회전·디바운스·화면 종료 동작만 검증한다.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/report_map.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/report_map_screen.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/pump_until.dart';

class _TransparentTiles extends TileProvider {
  static final _bytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
  );
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) =>
      MemoryImage(_bytes);
}

class _SyntheticMapData {
  final requests = <List<double>?>[];
  ReportMapPayload? lastPayload;
  final anchor = const LatLng(37.5, 127.03);

  Future<ReportMapPayload> load({
    List<double>? bounds,
    required double zoom,
    String? year,
    required String category,
    required String pinBasis,
  }) async {
    requests.add(bounds == null ? null : List.of(bounds));
    // 합성 핀은 요청 영역에서 파생된다. 영역이 바뀌면 결과도 바뀐다.
    final south = bounds == null ? 33.0 : bounds[0];
    final west = bounds == null ? 124.0 : bounds[1];
    ReportMapPoint point(double lat, double lng, String address) =>
        ReportMapPoint(
          lat: lat,
          lng: lng,
          address: address,
          region: '합성시 합성구',
          total: 2,
          statusBreakdown: const [
            ReportMapBreakdownItem(label: '합성상태', count: 2, pct: 100),
          ],
          dispositionBreakdown: const [],
          agencyBreakdown: const [
            ReportMapAgencyItem(name: '합성기관', count: 2, pct: 100),
          ],
          categoryBreakdown: const [
            ReportMapBreakdownItem(label: '합성분류', count: 2, pct: 100),
          ],
        );
    return lastPayload = ReportMapPayload(
      points: [
        point(south + 0.01, west + 0.01, '합성 주소 1'),
        point(south + 0.02, west + 0.02, '합성 주소 2'),
      ],
      meta: ReportMapMeta(
        availableYears: const ['2026'],
        currentYear: year ?? 'all',
        selectedCategory: category,
        dedupeMode: 'raw',
        pinBasis: pinBasis,
        totalReports: 4,
        geocodedReports: 4,
        missingReports: 0,
        addressGroups: 2,
        agencyCount: 1,
      ),
    );
  }
}

List<double> _bounds(MapCamera camera) {
  final b = camera.visibleBounds;
  return [b.south, b.west, b.north, b.east];
}

bool _sameBounds(List<double>? a, List<double> b) =>
    a != null &&
    a.length == b.length &&
    Iterable.generate(b.length).every((i) => (a[i] - b[i]).abs() < 1e-9);

/// 지도가 요청한 영역을 읽어 그린 뒤 조회 횟수가 더 늘지 않는 상태를 기다린다.
/// 마지막 조회 뒤로 지도 디바운스(250ms)보다 긴 600ms 동안 조회가 없어야 끝난다 —
/// 조회 횟수의 정지가 이 시험들이 보는 완료 신호다.
Future<void> _settle(
  WidgetTester tester,
  _SyntheticMapData source, {
  int quietSteps = 6,
}) async {
  var last = source.requests.length;
  var quiet = 0;
  await pumpUntil(
    tester,
    () {
      final now = source.requests.length;
      if (now != last) {
        last = now;
        quiet = 0;
        return false;
      }
      quiet++;
      return quiet >= quietSteps;
    },
    reason: '지도 영역 조회가 더 늘지 않는 상태',
  );
}

Future<_SyntheticMapData> _pump(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final provider = ReportProvider();
  addTearDown(provider.dispose);
  final source = _SyntheticMapData();
  await tester.pumpWidget(
    ChangeNotifierProvider<ReportProvider>.value(
      value: provider,
      child: MaterialApp(
        theme: AppTheme.light(),
        home: ReportMapScreen(
          payloadLoader: source.load,
          tileProvider: _TransparentTiles(),
        ),
      ),
    ),
  );
  await _settle(tester, source);
  return source;
}

void main() {
  testWidgets('합성: 회전 후 넓어진 영역의 핀을 다시 읽고 응답 재빌드로 반복 조회하지 않는다', (
    tester,
  ) async {
    final errors = <FlutterErrorDetails>[];
    final oldError = FlutterError.onError;
    FlutterError.onError = errors.add;
    try {
      final source = await _pump(tester);
      // 첫 진입은 전국(bounds 없음) 조회 뒤 지도가 붙으면 현재 영역으로 한 번 더 읽는다.
      expect(source.requests.length, 2, reason: '첫 레이아웃은 전체 조회를 반복하지 않는다');
      final map = find.byType(FlutterMap);
      await tester.ensureVisible(find.byTooltip('현재 위치'));
      await _settle(tester, source);
      final controller = tester.widget<FlutterMap>(map).mapController!;
      controller.move(source.anchor, 15);
      await _settle(tester, source);
      await tester.drag(map, const Offset(50, 0));
      await _settle(tester, source);
      expect(source.requests.length, 3);
      final oldPoints = {
        for (final p in source.lastPayload!.points) (p.lat, p.lng),
      };
      final oldBounds = source.requests.last!;
      tester.view.physicalSize = const Size(800, 400);
      await _settle(tester, source);
      expect(source.requests.length, 4, reason: '회전된 지도 크기로 한 번 다시 조회한다');
      expect(
        _sameBounds(source.requests.last, _bounds(controller.camera)),
        isTrue,
        reason: '조회 범위가 화면의 현재 영역과 같아야 한다',
      );
      expect(_sameBounds(source.requests.last, oldBounds), isFalse);
      final newPoints = {
        for (final p in source.lastPayload!.points) (p.lat, p.lng),
      };
      expect(
        newPoints.difference(oldPoints).isNotEmpty,
        isTrue,
        reason: '새로 보이는 영역의 합성 좌표도 결과에 들어온다',
      );
      final count = source.requests.length;
      await tester.pump(const Duration(seconds: 2));
      await _settle(tester, source);
      expect(source.requests.length, count, reason: '응답/마커 재빌드로 조회가 반복되지 않는다');
      // 여러 크기 변경이 연달아 와도 마지막 범위만 읽는다.
      tester.view.physicalSize = const Size(720, 400);
      await tester.pump(const Duration(milliseconds: 80));
      tester.view.physicalSize = const Size(740, 400);
      await tester.pump(const Duration(milliseconds: 80));
      tester.view.physicalSize = const Size(760, 400);
      await _settle(tester, source);
      expect(source.requests.length, count + 1);
      expect(
        _sameBounds(source.requests.last, _bounds(controller.camera)),
        isTrue,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      expect(errors.length, 0, reason: '합성 지도 렌더 오류');
    } finally {
      FlutterError.onError = oldError;
    }
  });

  testWidgets('합성: 회전 debounce 중 화면을 닫으면 재조회하지 않는다', (tester) async {
    final source = await _pump(tester);
    final before = source.requests.length;
    tester.view.physicalSize = const Size(800, 400);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 6));
    expect(source.requests.length, before);
  });
}
