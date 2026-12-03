import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report_map.dart';
import 'package:safetyreport/services/map_presentation.dart';
import 'package:safetyreport/theme/sr_colors.dart';
import 'package:safetyreport/widgets/report_map_overlays.dart';

import '../support/ui_harness.dart';

ReportMapPoint _p({
  String address = '',
  String region = '',
  bool cluster = false,
  int total = 1,
  double lat = 37.5,
  double lng = 127.0,
}) => ReportMapPoint(
  isCluster: cluster,
  lat: lat,
  lng: lng,
  address: address,
  region: region,
  total: total,
  statusBreakdown: const [],
  dispositionBreakdown: const [],
  agencyBreakdown: const [],
  categoryBreakdown: const [],
);

Color _textColor(WidgetTester tester, String text) =>
    tester.renderObject<RenderParagraph>(find.text(text)).text.style!.color!;

void main() {
  group('SQ-U03 마커 라벨 문구', () {
    test('주소·행정구역에서 시·군·구 이름을 뽑는다', () {
      expect(mapRegionShortLabel('서울특별시 강남구 테헤란로 1'), '강남구');
      expect(mapRegionShortLabel('서울 마포구 월드컵로 2'), '마포구');
      expect(mapRegionShortLabel('경기도 수원시 영통구 광교로 3'), '수원시 영통구');
      expect(mapRegionShortLabel('경기도 고양시 일산동구 중앙로 4'), '일산동구');
      expect(mapRegionShortLabel('충청남도 홍성군 홍성읍 5'), '홍성군');
      expect(mapRegionShortLabel('세종특별자치시 한누리대로 6'), '세종시');
      expect(mapRegionShortLabel('강남구 외'), '강남구 외');
      expect(mapRegionShortLabel('테헤란로 1'), '');
      expect(mapRegionShortLabel(''), '');
    });

    test('일반 집계 문구 대신 지역 이름이나 건수를 보인다', () {
      // 서버 클러스터(report_stats_service: region '영역 집계', address '이 영역의 신고').
      expect(
        mapMarkerRegionLabel(
          _p(cluster: true, region: '영역 집계', address: '이 영역의 신고', total: 12),
        ),
        '12건 묶음',
      );
      // 로컬 클러스터(local_statistics).
      expect(
        mapMarkerRegionLabel(
          _p(cluster: true, address: '지도 구역 집계 · 확대하여 주소 확인', total: 4),
        ),
        '4건 묶음',
      );
      expect(mapMarkerRegionLabel(_p(address: '부산광역시 해운대구 해운대해변로 2')), '해운대구');
      expect(
        mapMarkerRegionLabel(
          _p(region: '서울특별시 종로구', address: '서울특별시 중구 세종대로 1'),
        ),
        '종로구',
      );
      // 시·군·구를 못 찾으면 원문을 그대로 쓴다(말줄임은 라벨이 처리).
      expect(mapMarkerRegionLabel(_p(address: '테헤란로 1')), '테헤란로 1');
      expect(mapMarkerRegionLabel(_p(total: 2)), '2건');
    });

    test('여러 지점의 대표 지역은 신고가 가장 많은 곳, 둘 이상이면 "외"', () {
      expect(
        dominantMapRegionLabel([
          _p(address: '서울특별시 마포구 a', total: 2),
          _p(address: '서울특별시 강남구 b', total: 5),
        ]),
        '강남구 외',
      );
      expect(
        dominantMapRegionLabel([
          _p(address: '서울특별시 강남구 a', total: 1),
          _p(address: '서울특별시 강남구 b', total: 1),
        ]),
        '강남구',
      );
      expect(
        dominantMapRegionLabel([_p(cluster: true, region: '영역 집계', total: 3)]),
        '',
      );
    });

    test('2026-10-05 후속 B: 새 묶음 region 이 마커 라벨로 새어 나가지 않는다', () {
      // Standalone/서버 칸 묶음 점(실제 주소·region 보유)은 기존처럼 'N건 묶음'.
      ReportMapPoint cluster({
        required String address,
        required String region,
        required int total,
        int addressCount = 3,
      }) => ReportMapPoint(
        isCluster: true,
        lat: 37.5,
        lng: 127.0,
        address: address,
        region: region,
        total: total,
        addressCount: addressCount,
        statusBreakdown: const [],
        dispositionBreakdown: const [],
        agencyBreakdown: const [],
        categoryBreakdown: const [],
      );
      final multi = cluster(
        address: '서울 강서구 등촌동 101',
        region: '서울 강서구 등촌동 101 외 2곳',
        total: 5,
      );
      expect(mapPointRegionName(multi), '');
      expect(mapMarkerRegionLabel(multi), '5건 묶음');

      final singleAddress = cluster(
        address: '부산 해운대구 우동 1',
        region: '부산 해운대구 우동 1',
        total: 2,
        addressCount: 1,
      );
      expect(mapPointRegionName(singleAddress), '');
      expect(mapMarkerRegionLabel(singleAddress), '2건 묶음');

      final noAddress = cluster(address: '', region: '주소 정보 없음', total: 2);
      expect(mapPointRegionName(noAddress), '');
      expect(mapMarkerRegionLabel(noAddress), '2건 묶음');

      // 화면 범위 합성 셀(주소가 일반 문구)은 기존처럼 region 을 보인다.
      final merged = _p(
        cluster: true,
        address: '지도 구역 집계 · 확대하여 주소 확인',
        region: '강남구 외',
        total: 7,
      );
      expect(mapMarkerRegionLabel(merged), '강남구 외');

      // 단일 점은 새 region 규칙과 무관하게 시·군·구를 보인다.
      expect(
        mapMarkerRegionLabel(_p(address: '서울 강서구 등촌동 101', total: 1)),
        mapMarkerRegionLabel(_p(address: '서울 강서구 등촌동 101', total: 1)),
      );
    });
  });

  group('SQ-U24 과태료율 구간', () {
    test('경계값과 색은 예전 마커 색 규칙과 같다', () {
      expect(MapFineRateBand.of(100), MapFineRateBand.high);
      expect(MapFineRateBand.of(60), MapFineRateBand.high);
      expect(MapFineRateBand.of(59.9), MapFineRateBand.mid);
      expect(MapFineRateBand.of(50), MapFineRateBand.mid);
      expect(MapFineRateBand.of(49.9), MapFineRateBand.low);
      expect(MapFineRateBand.of(0), MapFineRateBand.low);
      expect(MapFineRateBand.high.color, const Color(0xFF2E7D32));
      expect(MapFineRateBand.mid.color, const Color(0xFFF57C00));
      expect(MapFineRateBand.low.color, const Color(0xFFC62828));
    });
  });

  for (final brightness in Brightness.values) {
    testWidgets('SQ-U03 마커 라벨 대비·크기 (${brightness.name})', (tester) async {
      final errors = await pumpThemed(
        tester,
        const Center(child: MapMarkerRegionPill(label: '강남구')),
        brightness: brightness,
      );
      expect(errors, isEmpty, reason: describeErrors(errors));
      final paragraph = tester.renderObject<RenderParagraph>(find.text('강남구'));
      expect(paragraph.text.style!.fontSize, greaterThanOrEqualTo(11));
      expect(
        contrastRatio(
          _textColor(tester, '강남구'),
          MapMarkerRegionPill.background,
        ),
        greaterThanOrEqualTo(4.5),
      );
    });

    testWidgets('SQ-U24 범례 접기·펼치기와 글자 대비 (${brightness.name})', (tester) async {
      final errors = await pumpThemed(
        tester,
        const Align(alignment: Alignment.topLeft, child: MapFineRateLegend()),
        brightness: brightness,
      );
      expect(errors, isEmpty, reason: describeErrors(errors));
      final sr = brightness == Brightness.dark ? SrColors.dark : SrColors.light;
      final legendBackground = sr.surface.withValues(alpha: 0.96);
      expect(find.text('과태료율'), findsOneWidget);
      expect(find.text('과태료율 60% 이상'), findsNothing);

      await tester.tap(find.text('과태료율'));
      await tester.pump();
      for (final band in MapFineRateBand.values) {
        expect(find.text(band.label), findsOneWidget);
        expect(
          contrastRatio(_textColor(tester, band.label), legendBackground),
          greaterThanOrEqualTo(4.5),
        );
      }
      expect(find.text('여러 지점 묶음'), findsOneWidget);
      // 접기 버튼 터치 영역.
      expect(
        tester.getSize(find.byType(InkWell).first).height,
        greaterThanOrEqualTo(44),
      );
    });

    testWidgets('SQ-U10 출처 표기 대비 (${brightness.name})', (tester) async {
      final errors = await pumpThemed(
        tester,
        const Align(
          alignment: Alignment.bottomLeft,
          child: MapOsmAttribution(),
        ),
        brightness: brightness,
      );
      expect(errors, isEmpty, reason: describeErrors(errors));
      final sr = brightness == Brightness.dark ? SrColors.dark : SrColors.light;
      expect(
        contrastRatio(
          _textColor(tester, MapOsmAttribution.text),
          sr.surface.withValues(alpha: 0.9),
        ),
        greaterThanOrEqualTo(4.5),
      );
    });
  }

  testWidgets('SQ-U03 큰 글꼴(2.0배)에서도 라벨이 넘치지 않는다', (tester) async {
    final errors = await pumpThemed(
      tester,
      const Center(
        child: SizedBox(
          width: 100,
          height: 30,
          child: MapMarkerRegionPill(label: '수원시 영통구'),
        ),
      ),
      brightness: Brightness.light,
      textScale: 2.0,
    );
    expect(errors, isEmpty, reason: describeErrors(errors));
  });

  for (final brightness in Brightness.values) {
    testWidgets('공유 안내 문구 표면 대비·좁은 폭 넘침 없음 (${brightness.name})', (
      tester,
    ) async {
      const notice = '공유하지 않아도 앱을 계속 쓸 수 있어요.';
      final errors = await pumpThemed(
        tester,
        const Align(
          alignment: Alignment.topRight,
          child: MapOverlayNotice(text: notice),
        ),
        brightness: brightness,
        textScale: 2.0,
        width: 260,
      );
      expect(errors, isEmpty, reason: describeErrors(errors));
      expect(
        find.descendant(
          of: find.byType(MapOverlayNotice),
          matching: find.text(notice),
        ),
        findsOneWidget,
      );
      final sr = brightness == Brightness.dark
          ? SrColors.dark
          : SrColors.light;
      expect(
        contrastRatio(
          _textColor(tester, notice),
          sr.surface.withValues(alpha: 0.96),
        ),
        greaterThanOrEqualTo(4.5),
      );
    });

    testWidgets('좁은 화면 공유 버튼은 짧은 라벨 알약형이다 (${brightness.name})', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final errors = await pumpThemed(
        tester,
        Align(
          alignment: Alignment.topRight,
          child: MapShareSetupButton(compact: true, onPressed: () {}),
        ),
        brightness: brightness,
        textScale: 2.0,
        width: 260,
      );
      expect(errors, isEmpty, reason: describeErrors(errors));
      // 아이콘만이 아니라 짧은 라벨을 함께 보인다.
      expect(find.text('자료 공유하기'), findsOneWidget);
      expect(
        tester
            .widget<Material>(find.ancestor(
              of: find.byKey(const ValueKey('map-share-setup-button')),
              matching: find.byType(Material),
            ).first)
            .shape,
        isA<RoundedRectangleBorder>(),
      );
      expect(find.bySemanticsLabel('지도에 자료 공유하기'), findsOneWidget);
      expect(
        tester.getSize(find.byKey(const ValueKey('map-share-setup-button'))).height,
        greaterThanOrEqualTo(44),
      );
      final sr = brightness == Brightness.dark
          ? SrColors.dark
          : SrColors.light;
      expect(
        contrastRatio(
          _textColor(tester, '자료 공유하기'),
          sr.surface.withValues(alpha: 0.96),
        ),
        greaterThanOrEqualTo(4.5),
      );
      semantics.dispose();
    });
  }
}
