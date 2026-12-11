import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/app_prefs_keys.dart';

/// 상세검색 시트의 필터 항목. 이름([name])은 저장값에 그대로 쓰이므로 바꾸지 않는다.
///
/// 선언 순서가 곧 "조건 더 보기"의 기본 순서다(기존 시트 배치와 같다).
enum SearchFilterSlot {
  carNumber('차량번호'),
  reportNumber('신고번호'),
  statuses('처리상태'),
  agency('처리기관'),
  id('ID'),
  manager('담당자'),
  fine('과태료/범칙금'),
  ratings('별점'),
  name('신고명'),
  law('위반법규'),
  location('위반장소'),
  reportContent('신고내용'),
  processContent('처리내용'),
  supplementCount('보완횟수'),
  pollStatus('만족도 조사 여부'),
  ratingCause('별점사유'),
  policeFilter('경찰기관 필터'),
  reportDate('신고일'),
  occurDate('발생일'),
  responseDate('답변일'),
  occurTime('발생시각');

  const SearchFilterSlot(this.label);

  /// 화면에 보이는 항목 이름.
  final String label;

  static SearchFilterSlot? byName(String value) {
    for (final slot in values) {
      if (slot.name == value) return slot;
    }
    return null;
  }
}

/// 기존 시트의 기본 주요 검색 4칸. 순서까지 그대로 유지한다.
const List<SearchFilterSlot> defaultPrimarySlots = <SearchFilterSlot>[
  SearchFilterSlot.carNumber,
  SearchFilterSlot.reportNumber,
  SearchFilterSlot.statuses,
  SearchFilterSlot.agency,
];

/// 기본 "조건 더 보기" 17칸. 기존 시트 배치 순서를 그대로 유지한다.
const List<SearchFilterSlot> defaultMoreSlots = <SearchFilterSlot>[
  SearchFilterSlot.id,
  SearchFilterSlot.manager,
  SearchFilterSlot.fine,
  SearchFilterSlot.ratings,
  SearchFilterSlot.name,
  SearchFilterSlot.law,
  SearchFilterSlot.location,
  SearchFilterSlot.reportContent,
  SearchFilterSlot.processContent,
  SearchFilterSlot.supplementCount,
  SearchFilterSlot.pollStatus,
  SearchFilterSlot.ratingCause,
  SearchFilterSlot.policeFilter,
  SearchFilterSlot.reportDate,
  SearchFilterSlot.occurDate,
  SearchFilterSlot.responseDate,
  SearchFilterSlot.occurTime,
];

/// 주요 검색에 올릴 항목(순서 포함)과 조건 더 보기에 남는 항목의 배치.
@immutable
class SearchFilterLayout {
  const SearchFilterLayout._(this.primary, this.more);

  /// 기본 구성(주요 4칸 + 조건 더 보기 17칸).
  factory SearchFilterLayout.defaults() =>
      SearchFilterLayout.fromPrimary(defaultPrimarySlots);

  /// [primary] 순서를 그대로 주요 검색으로 두고, 나머지는 enum 순서(기존 배치)로
  /// 조건 더 보기에 둔다. 비어 있으면 기본 구성으로 돌아간다.
  factory SearchFilterLayout.fromPrimary(Iterable<SearchFilterSlot> primary) {
    final ordered = <SearchFilterSlot>[];
    final seen = <SearchFilterSlot>{};
    for (final slot in primary) {
      if (seen.add(slot)) ordered.add(slot);
    }
    if (ordered.isEmpty) {
      ordered.addAll(defaultPrimarySlots);
      seen.addAll(defaultPrimarySlots);
    }
    final more = <SearchFilterSlot>[
      for (final slot in SearchFilterSlot.values)
        if (!seen.contains(slot)) slot,
    ];
    return SearchFilterLayout._(
      List<SearchFilterSlot>.unmodifiable(ordered),
      List<SearchFilterSlot>.unmodifiable(more),
    );
  }

  final List<SearchFilterSlot> primary;
  final List<SearchFilterSlot> more;

  /// 저장값(주요 검색 항목 이름 목록).
  List<String> get storedPrimaryNames => [
    for (final slot in primary) slot.name,
  ];

  @override
  bool operator ==(Object other) =>
      other is SearchFilterLayout &&
      listEquals(primary, other.primary) &&
      listEquals(more, other.more);

  @override
  int get hashCode => Object.hash(listHash(primary), listHash(more));

  static int listHash(List<SearchFilterSlot> values) => Object.hashAll(values);
}

/// 주요 검색 배치를 SharedPreferences 에 영구 저장하고 메모리에 캐시한다.
///
/// 시트를 열 때 [ensureLoaded] 로 한 번 읽어 두고 [current] 로 즉시 그리므로
/// 저장된 구성이 잠깐 기본값으로 보였다가 바뀌는 깜빡임이 없다.
class SearchFilterLayoutStore {
  SearchFilterLayoutStore._();

  static SearchFilterLayout? _cached;

  /// 마지막으로 읽거나 저장한 배치. 아직 읽지 않았으면 기본 구성.
  static SearchFilterLayout get current =>
      _cached ?? SearchFilterLayout.defaults();

  /// 저장된 배치를 읽어 캐시한다. 없거나 알 수 없는 값이면 기본 구성.
  static Future<SearchFilterLayout> ensureLoaded() async {
    final cached = _cached;
    if (cached != null) return cached;
    List<String>? stored;
    try {
      final prefs = await SharedPreferences.getInstance();
      stored = prefs.getStringList(AppPrefsKeys.searchFilterPrimarySlots);
    } catch (error) {
      // 위젯 시험처럼 SharedPreferences 플러그인이 없거나 저장소를 읽지 못하면
      // 화면 배치일 뿐인 이 설정은 기본 구성으로 둔다(시트 열기를 막지 않는다).
      debugPrint('search filter layout prefs unavailable: $error');
      stored = null;
    }
    final layout = parse(stored);
    // 읽는 동안 사용자가 편집해 저장했다면 그 값(save 가 캐시에 먼저 넣는다)을 지킨다.
    _cached ??= layout;
    return _cached!;
  }

  /// 저장 즉시 메모리 캐시에도 반영해 열려 있는 시트가 바로 새 배치를 쓴다.
  static Future<void> save(SearchFilterLayout layout) async {
    _cached = layout;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      AppPrefsKeys.searchFilterPrimarySlots,
      layout.storedPrimaryNames,
    );
  }

  static SearchFilterLayout parse(List<String>? values) {
    if (values == null || values.isEmpty) return SearchFilterLayout.defaults();
    final primary = <SearchFilterSlot>[];
    final seen = <SearchFilterSlot>{};
    for (final value in values) {
      final slot = SearchFilterSlot.byName(value);
      if (slot == null || !seen.add(slot)) continue;
      primary.add(slot);
    }
    if (primary.isEmpty) return SearchFilterLayout.defaults();
    return SearchFilterLayout.fromPrimary(primary);
  }

  @visibleForTesting
  static void resetCache() => _cached = null;
}
