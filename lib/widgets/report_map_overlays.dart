import 'package:flutter/material.dart';

import '../models/report_map.dart';
import '../services/map_presentation.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';

/// 지도 마커 색 구간(과태료율). 경계값은 예전 `_mapPointColorForFineRate` 와 같다.
enum MapFineRateBand {
  // sr-allow: 지도 타일은 테마와 무관하게 밝아 마커 색을 고정한다(아래 color 주석).
  high('과태료율 60% 이상', Color(0xFF2E7D32)), // sr-allow
  mid('과태료율 50~60%', Color(0xFFF57C00)), // sr-allow
  low('과태료율 50% 미만', Color(0xFFC62828)); // sr-allow

  const MapFineRateBand(this.label, this.color);

  /// 범례·스크린리더에 쓰는 짧은 설명.
  final String label;

  /// 마커 원 채움색. 지도 타일은 테마와 무관하게 늘 밝으므로 테마별로 바꾸지 않는다.
  final Color color;

  static MapFineRateBand of(double fineRate) {
    if (fineRate >= 60) return MapFineRateBand.high;
    if (fineRate >= 50) return MapFineRateBand.mid;
    return MapFineRateBand.low;
  }
}

/// 여러 지점을 묶은(클러스터) 원 채움색.
const Color kMapClusterColor = Color(0xFF0D47A1); // sr-allow: 지도 고정색

/// 마커 아래 라벨에 보일 이름. 시·군·구 이름이 있으면 그것을, 없으면 의미 있는 대체 문구를 돌려준다.
/// 일반 문구("지도 구역 집계 …", "영역 집계")는 보이지 않는다.
String mapMarkerRegionLabel(ReportMapPoint point) {
  final name = mapPointRegionName(point);
  if (name.isNotEmpty) return name;
  if (point.isCluster) return '${point.total}건 묶음';
  return '${point.total}건';
}

/// 지도 마커 라벨. 지도 타일이 늘 밝은 색이라 라벨도 테마와 상관없이 밝은 바탕·어두운 글자로 고정한다
/// (다크 테마의 밝은 글자색을 물려받으면 흰 바탕에 흰 글자가 된다 — SQ-U03).
class MapMarkerRegionPill extends StatelessWidget {
  const MapMarkerRegionPill({
    super.key,
    required this.label,
    this.maxWidth = 92,
  });

  final String label;
  final double maxWidth;

  /// 라이트 팔레트 고정: 지도 타일 위에 놓이므로 앱 테마를 따르지 않는다.
  static Color get background => SrColors.light.surface.withValues(alpha: 0.94);
  static Color get foreground => SrColors.light.textPrimary;
  static const double fontSize = SrFontSize.caption;

  @override
  Widget build(BuildContext context) {
    // 마커 상자 높이가 고정이라 큰 글꼴에서 넘치지 않게 배율을 1.5배로 제한한다.
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.5,
      child: Container(
        constraints: BoxConstraints(maxWidth: maxWidth),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(SrRadius.pill),
          border: Border.all(color: SrColors.light.border),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: foreground,
            fontSize: fontSize,
            fontWeight: FontWeight.w700,
            height: 1.1,
          ),
        ),
      ),
    );
  }
}

/// 마커 색 범례(접이식). 색만으로 구분하지 않도록 구간 문구를 함께 보인다.
class MapFineRateLegend extends StatefulWidget {
  const MapFineRateLegend({super.key, this.initiallyExpanded = false});

  final bool initiallyExpanded;

  @override
  State<MapFineRateLegend> createState() => _MapFineRateLegendState();
}

class _MapFineRateLegendState extends State<MapFineRateLegend> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final sr = context.sr;
    final textStyle = TextStyle(
      fontSize: 12,
      fontWeight: FontWeight.w600,
      color: sr.textPrimary,
      height: 1.2,
    );
    return Semantics(
      container: true,
      child: Material(
        color: sr.surface.withValues(alpha: 0.96),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(SrRadius.lg),
          side: BorderSide(color: sr.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              button: true,
              expanded: _expanded,
              label: _expanded ? '마커 색 범례 접기' : '마커 색 범례 펼치기',
              onTap: () => setState(() => _expanded = !_expanded),
              excludeSemantics: true,
              child: InkWell(
                onTap: () => setState(() => _expanded = !_expanded),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 44),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (!_expanded) ...[
                          for (final band in MapFineRateBand.values)
                            Padding(
                              padding: const EdgeInsets.only(right: 3),
                              child: _Swatch(color: band.color, size: 10),
                            ),
                          const SizedBox(width: 4),
                        ],
                        Flexible(
                          child: Text(
                            _expanded ? '마커 색 범례' : '과태료율',
                            style: textStyle,
                          ),
                        ),
                        Icon(
                          _expanded ? Icons.expand_less : Icons.expand_more,
                          size: 18,
                          color: sr.textSecondary,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (_expanded)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 12, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final band in MapFineRateBand.values)
                      _LegendRow(
                        color: band.color,
                        label: band.label,
                        style: textStyle,
                      ),
                    _LegendRow(
                      color: kMapClusterColor,
                      label: '여러 지점 묶음',
                      style: textStyle,
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _LegendRow extends StatelessWidget {
  const _LegendRow({
    required this.color,
    required this.label,
    required this.style,
  });

  final Color color;
  final String label;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _Swatch(color: color, size: 14),
          const SizedBox(width: 8),
          Flexible(child: Text(label, style: style)),
        ],
      ),
    );
  }
}

/// 마커와 같은 모양(흰 테두리 원). 테두리가 있어 어두운 범례 바탕에서도 색 칸 경계가 보인다.
class _Swatch extends StatelessWidget {
  const _Swatch({required this.color, required this.size});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(color: SrColors.light.surface, width: 1.5),
      ),
    );
  }
}

/// OpenStreetMap 출처 표기(SQ-U10, ODbL·OSMF 타일 정책의 필수 조건).
/// flutter_map 의 `SimpleAttributionWidget` 은 줄바꿈 없는 Row 라 좁은 폭·큰 글꼴에서 넘치므로,
/// 테마 색을 쓰고 두 줄까지 접히는 작은 표기를 직접 둔다. 누르면 [onTap](저작권 안내 페이지 열기).
class MapOsmAttribution extends StatelessWidget {
  const MapOsmAttribution({super.key, this.onTap});

  static const String text = '© OpenStreetMap contributors';

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final sr = context.sr;
    return Semantics(
      link: true,
      label: 'OpenStreetMap 저작권 안내 열기',
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        color: sr.surface.withValues(alpha: 0.9),
        borderRadius: BorderRadius.circular(SrRadius.md),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: SrFontSize.caption,
                height: 1.2,
                color: sr.textPrimary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 지도 위에 직접 그리는 짧은 안내 문구. 타일·마커 이름표와 겹쳐도 읽히도록
/// 기존 오버레이와 같은 재질(반투명 표면·테두리·둥근 모서리)을 쓴다.
class MapOverlayNotice extends StatelessWidget {
  const MapOverlayNotice({super.key, required this.text, this.textAlign = TextAlign.end});

  final String text;
  final TextAlign textAlign;

  @override
  Widget build(BuildContext context) {
    final sr = context.sr;
    return Material(
      color: sr.surface.withValues(alpha: 0.96),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SrRadius.lg),
        side: BorderSide(color: sr.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Text(
          text,
          textAlign: textAlign,
          style: TextStyle(fontSize: 12, color: sr.textPrimary, height: 1.3),
        ),
      ),
    );
  }
}

/// 신고 지도 오른쪽 위의 '지도에 자료 공유하기' 버튼. 공유를 선택하지 않은 폰에만 보인다.
/// 같은 재질(반투명 표면·테두리·둥근 모서리, 높이 44). [compact] 면 짧은 라벨('자료 공유하기')의 알약형으로 보인다.
class MapShareSetupButton extends StatelessWidget {
  const MapShareSetupButton({
    super.key,
    required this.onPressed,
    this.compact = false,
  });

  final VoidCallback onPressed;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final sr = context.sr;
    final icon = Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(color: sr.brandSoft, shape: BoxShape.circle),
      alignment: Alignment.center,
      child: Icon(Icons.ios_share, size: 17, color: sr.brand),
    );
    return Tooltip(
      message: '지도에 자료 공유하기',
      child: Semantics(
        button: true,
        label: '지도에 자료 공유하기',
        excludeSemantics: true,
        child: Material(
          color: sr.surface.withValues(alpha: 0.96),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(999),
            side: BorderSide(color: sr.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey('map-share-setup-button'),
            onTap: onPressed,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44, minWidth: 44),
              child: Padding(
                padding: compact
                    ? const EdgeInsets.fromLTRB(6, 4, 10, 4)
                    : const EdgeInsets.fromLTRB(8, 4, 12, 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    icon,
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        compact ? '자료 공유하기' : '지도에 자료 공유하기',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: sr.textPrimary,
                          height: 1.2,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 신고 지도 오른쪽 위의 '커뮤니티 지도'(safemap.worklazy.net) 바로가기.
/// 범례와 같은 재질(반투명 표면·테두리·둥근 모서리, 높이 44). [compact] 면 아이콘만 둥글게 보인다(좁은 화면).
class MapCommunityMapButton extends StatelessWidget {
  const MapCommunityMapButton({
    super.key,
    required this.onPressed,
    this.compact = false,
  });

  final VoidCallback onPressed;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final sr = context.sr;
    final icon = Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(color: sr.brandSoft, shape: BoxShape.circle),
      alignment: Alignment.center,
      child: Icon(Icons.public, size: 17, color: sr.brand),
    );
    return Tooltip(
      message: '커뮤니티 지도 열기 (safemap.worklazy.net)',
      child: Semantics(
        button: true,
        link: true,
        label: '커뮤니티 지도 열기, safemap.worklazy.net, 브라우저에서 열림',
        excludeSemantics: true,
        child: Material(
          color: sr.surface.withValues(alpha: 0.96),
          shape: compact
              ? CircleBorder(side: BorderSide(color: sr.border))
              : RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(999),
                  side: BorderSide(color: sr.border),
                ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey('map-community-map-button'),
            onTap: onPressed,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44, minWidth: 44),
              child: compact
                  ? Center(
                      widthFactor: 1,
                      heightFactor: 1,
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: icon,
                      ),
                    )
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(8, 0, 12, 0),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          icon,
                          const SizedBox(width: 8),
                          Text(
                            '커뮤니티 지도',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: sr.textPrimary,
                              height: 1.2,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Icon(
                            Icons.open_in_new,
                            size: 14,
                            color: sr.textSecondary,
                          ),
                        ],
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
