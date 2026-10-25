import '../models/report_sort.dart';
import '../services/report_sort_store.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/report.dart';
import '../models/app_mode.dart';
import '../services/rating_service.dart';
import '../services/client_report_scan.dart';
import '../services/performance_trace.dart';
import '../providers/report_provider.dart';
import '../services/local_db_service.dart';
import '../services/report_display_search.dart';
import 'report_detail_sheet.dart';
import 'report_list_card.dart';
import 'selection_action_bar.dart';
import 'selection_back_scope.dart';
import 'sr_empty_state.dart';
import 'sr_page_padding.dart';
import 'status_badge.dart';
import '../utils/format.dart';

/// 페이지 목록이 받은 전체 모집단 건수. [exact] 가 false 면 로컬 legacy predicate로
/// 현재 페이지를 추가 필터링해 조건에 맞는 전체 건수를 알 수 없다는 뜻이다.
typedef PagedReportTotal = ({int total, bool exact});

/// Keeps at most three pages, including a prefetched next page. Duplicate pages
/// contain whole vehicle groups (20 per page), so a large group is never split.
/// An optional legacy predicate streams candidates; its label never claims that
/// the current page is a whole-population total.
class LocalPagedReportList extends StatefulWidget {
  final String category, scope;
  final String? missingAddress, metric, answerYear;
  final ReportFilter filter;
  final ReportSort sort;
  final bool groupPage;
  final bool Function(Report)? predicate;
  final Future<void> Function(Report)? onRemove;
  final Widget Function(BuildContext, Report)? itemBuilder;

  /// 조회가 끝날 때마다 전체 건수를 알린다(오류면 null). 앱바 건수 배지가 쓴다(SQ-U01).
  final ValueChanged<PagedReportTotal?>? onTotalChanged;
  const LocalPagedReportList({
    super.key,
    this.category = 'all',
    this.scope = '',
    this.missingAddress,
    this.answerYear,
    this.metric,
    this.filter = const ReportFilter(),
    this.sort = ReportSort.defaults,
    this.groupPage = false,
    this.predicate,
    this.onRemove,
    this.itemBuilder,
    this.onTotalChanged,
  });
  @override
  State<LocalPagedReportList> createState() => _LocalPagedReportListState();
}

class _LocalPagedReportListState extends State<LocalPagedReportList>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  int _page = 0, _total = 0, _seq = 0;
  final _scrollController = ScrollController();
  int get _pageSize => widget.groupPage ? 20 : 200;
  ClientSortedReports? _clientSnapshot;
  Future<ClientSortedReports>? _buildingSnapshot;
  @override
  void dispose() {
    _generation++;
    _scrollController.dispose();
    final snapshot = _clientSnapshot;
    if (snapshot != null) unawaited(snapshot.close());
    super.dispose();
  }

  (int, bool, bool)? _datasetSettings;
  int? _revision;
  final _viewportKey = GlobalKey();
  final _centerKey = UniqueKey();
  final _rowKeys = <String, GlobalKey>{};
  String? _centerId;

  /// 현재 화면에 걸친 첫 카드와 viewport 안 위치. 행 높이를 추정하지 않는다.
  ({String id, double dy})? _visibleAnchor() {
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return null;
    for (final report in _reports) {
      final box = _rowKeys[report.id]?.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      final dy = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
      if (dy + box.size.height > 0 && dy < viewport.size.height) {
        return (id: report.id, dy: dy);
      }
    }
    return null;
  }

  void _resetPosition() {
    _centerId = null;
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
  }

  /// 숨은 탭(TickerMode 꺼짐)에서 자료가 바뀌면 표시만 해 두고, 다시 보일 때 한 번 읽는다(SQ-P02).
  /// 필터 변경으로 숨은 동안 미룬 전체 스캔도 같은 표시로 둔다(2026-10-17 명세 5절).
  bool _stale = false;

  /// 보이지 않는 동안 바뀐 검색 조건으로 미룬 다시 읽기. 보일 때 한 번 실행한다.
  bool _pendingFilter = false;
  List<Report> _reports = [];
  bool _loading = true;
  String? _error;
  bool _candidateCount = false;
  final _selected = <String>{};
  int _generation = 0;
  // Per visible list: current/previous/next. Normal pages hold at most 600 reports;
  // duplicate pages retain complete groups.
  final _pages = <int, ReportPage>{};
  final _pending = <int, Future<ReportPage>>{};

  void _invalidate({bool preserveSnapshot = false}) {
    if (!preserveSnapshot) {
      final snapshot = _clientSnapshot;
      _clientSnapshot = null;
      if (snapshot != null) unawaited(snapshot.close());
    }
    _buildingSnapshot = null;
    _generation++;
    _pages.clear();
    _pending.clear();
  }

  void _remember(int page, ReportPage result) {
    _pages.remove(page);
    _pages[page] = result;
    while (_pages.length > 3) {
      _pages.remove(_pages.keys.first);
    }
  }

  Future<void> _refresh() async {
    _invalidate();
    _resetPosition();
    await _load();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  /// build 에서 부른다(context.select 는 build 안에서만 쓸 수 있다).
  /// 이 목록이 쓰는 값만 구독한다(SQ-P07). 자료 변경은 dataRevision 으로만 본다 — 통계 탭 진입 신호는 보지 않는다(SQ-P02).
  /// 숨은 탭이면 표시만 해 두고, 다시 보일 때(TickerMode 켜짐) 한 번 읽는다.
  /// 미룬 필터 스캔(_pendingFilter)도 여기서 보일 때 한 번 실행한다(2026-10-17 명세 5절).
  void _watchDataset(BuildContext context) {
    final visible = TickerMode.valuesOf(context).enabled;
    final next = context.select<ReportProvider, (int, bool, bool)>(
      (p) => (p.datasetEpoch, p.excludeWithdraw, p.useRepresentativeRecords),
    );
    final revision = context.select<ReportProvider, int>((p) => p.dataRevision);
    final reset = _datasetSettings != null && _datasetSettings != next;
    if (reset || (_revision != null && _revision != revision)) {
      _invalidate();
      _seq++; // 이전 자료의 늦은 응답을 버린다.
      if (reset) {
        _reports = [];
        _page = 0;
        _centerId = null;
        _pendingFilter = true;
      }
      // revision 갱신은 기존 페이지와 행을 유지한다. 빈 로딩 행으로 바꾸면
      // scroll extent가 줄어 Flutter가 위치를 맨 위로 보정한다.
      _stale = true;
      _loading = false;
    }
    _datasetSettings = next;
    _revision = revision;
    if ((_stale || _pendingFilter) && visible) {
      final preservePosition = !_pendingFilter;
      _stale = false;
      _pendingFilter = false;
      _selected.clear();
      final seq = _seq;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || seq != _seq) return;
        if (!preservePosition) _resetPosition();
        _load(preservePosition: preservePosition);
      });
    }
  }

  @override
  void didUpdateWidget(LocalPagedReportList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sort != widget.sort ||
        oldWidget.groupPage != widget.groupPage ||
        oldWidget.filter != widget.filter ||
        oldWidget.category != widget.category ||
        oldWidget.scope != widget.scope ||
        oldWidget.answerYear != widget.answerYear ||
        oldWidget.missingAddress != widget.missingAddress ||
        oldWidget.metric != widget.metric ||
        oldWidget.predicate != widget.predicate) {
      _invalidate(
        preserveSnapshot:
            oldWidget.filter == widget.filter &&
            oldWidget.category == widget.category &&
            oldWidget.scope == widget.scope &&
            oldWidget.predicate == widget.predicate &&
            oldWidget.metric == widget.metric &&
            oldWidget.answerYear == widget.answerYear,
      );
      _seq++;
      _resetPosition();
      _page = 0;
      _selected.clear();
      final visible = TickerMode.valuesOf(context).enabled;
      if (!visible) {
        // 보이지 않는 동안은 전체 스캔을 시작하지 않고 미룬다. 보일 때 _watchDataset 이 한 번 실행한다.
        _pendingFilter = true;
        if (_loading) {
          setState(() => _loading = false);
        }
        return;
      }
      _load();
    }
  }

  Future<void> _load({bool preservePosition = false}) async {
    final seq = ++_seq;
    final p = context.read<ReportProvider>();
    final epoch = p.datasetEpoch;
    final revision = p.dataRevision;
    setState(() {
      _loading = true;
      _error = null;
      _selected.clear();
    });
    try {
      var result = _pages[_page] ?? await _readPage(_page);
      if (!mounted || seq != _seq) return;
      // 새 신고로 경계를 넘은 카드는 현재 페이지 ±1 안에서만 찾는다.
      // 최대 3페이지 캐시를 유지하며, 없거나 더 멀리 밀린 카드는 현재 페이지로 대체한다.
      var anchor = preservePosition ? _visibleAnchor() : null;
      var resultPage = _page;
      final lastPage = result.total > 0 ? (result.total - 1) ~/ _pageSize : 0;
      if (resultPage > lastPage) {
        resultPage = lastPage;
        result = await _readPage(resultPage);
        if (!mounted || seq != _seq) return;
      }
      if (anchor != null && !result.reports.any((r) => r.id == anchor!.id)) {
        for (final candidate in [_page + 1, _page - 1]) {
          if (candidate < 0 || candidate > lastPage) continue;
          final other = await _readPage(candidate);
          if (!mounted || seq != _seq) return;
          if (other.reports.any((r) => r.id == anchor!.id)) {
            result = other;
            resultPage = candidate;
            break;
          }
        }
        // 조회 중 사용자가 계속 스크롤했다면 오래된 카드 위치로 되돌리지 않는다.
        final latest = _visibleAnchor();
        if (latest?.id != anchor.id) {
          resultPage = _page.clamp(0, lastPage);
          result = _pages[resultPage] ?? await _readPage(resultPage);
        }
        anchor = latest;
      }
      _candidateCount =
          p.appMode == AppMode.standalone && widget.predicate != null;
      if (!mounted || seq != _seq) return;
      if (epoch != p.datasetEpoch || revision != p.dataRevision) {
        // 스캔 중 자료 세대가 바뀌어 결과를 버릴 때도 표시는 정상으로 돌린다.
        // 새 읽기가 이미 시작됐으면(seq 가 다르면 위에서 반환) 그 읽기가 표시를 맡는다.
        setState(() => _loading = false);
        _stale = true;
        return;
      }
      final nextReports =
          widget.predicate == null || p.appMode == AppMode.server
          ? result.reports
          : result.reports.where(widget.predicate!).toList();
      anchor = preservePosition ? _visibleAnchor() : null;
      // 보던 카드를 양방향 lazy sliver의 원점으로 삼는다. 순서가 같아도
      // 앞 카드의 답변/높이가 바뀔 수 있으므로 실제 화면 좌표를 기준으로 삼는다.
      if (anchor != null && nextReports.any((r) => r.id == anchor!.id)) {
        _centerId = anchor.id;
        final topPadding = nextReports.first.id == anchor.id
            ? srPagePadding(context, const EdgeInsets.all(12)).top
            : 0.0;
        _scrollController.jumpTo(topPadding - anchor.dy);
        // center가 바뀌기 전의 scroll bounds로 시작한 복귀 애니메이션을 취소한다.
        // 다음 레이아웃에서 새 양방향 sliver의 범위가 확정된다.
        (_scrollController.position as ScrollPositionWithSingleContext)
            .goIdle();
      } else if (_centerId != null &&
          !nextReports.any((r) => r.id == _centerId)) {
        _resetPosition();
      }
      setState(() {
        _page = resultPage;
        _reports = nextReports;
        final ids = _reports.map((r) => r.id).toSet();
        _rowKeys.removeWhere((id, _) => !ids.contains(id));
        _total = result.total;
        _loading = false;
      });
      widget.onTotalChanged?.call((total: _total, exact: !_candidateCount));
      if ((_page + 1) * _pageSize < _total) {
        // A speculative failure must not hide the current page; navigation retries.
        unawaited(
          _readPage(_page + 1).then<void>((_) {}, onError: (Object _) {}),
        );
      }
    } catch (e) {
      if (!mounted || seq != _seq) return;
      if (epoch != p.datasetEpoch || revision != p.dataRevision) {
        // 버려진 스캔의 오류 표시는 남기지 않고 로딩만 푼다. 보일 때 다시 읽는다.
        if (_loading) {
          setState(() => _loading = false);
        }
        _stale = true;
        return;
      }
      setState(() {
        _loading = false;
        _reports = [];
        _error = '$e';
      });
      widget.onTotalChanged?.call(null);
    }
  }

  Future<ReportPage> _readPage(int page) {
    final cached = _pages[page];
    if (cached != null) return Future.value(cached);
    return _pending[page] ??= _readPageOwned(page);
  }

  Future<ReportPage> _readPageOwned(int page) async {
    final p = context.read<ReportProvider>();
    final generation = _generation,
        epoch = p.datasetEpoch,
        revision = p.dataRevision;
    final query = widget;
    bool cancelled() =>
        !mounted ||
        generation != _generation ||
        epoch != p.datasetEpoch ||
        revision != p.dataRevision;
    final displaySearch = ReportDisplaySearch(query.filter);
    bool matches(Report report) =>
        p.matchesFilter(report, filter: displaySearch.rawFilter) &&
        displaySearch.matchesReport(report);
    try {
      final ReportPage result;
      if (p.appMode == AppMode.standalone) {
        result = await LocalDbService.getReportPage(
          compact: true,
          sort: query.sort,
          groupPage: query.groupPage,
          pageSize: _pageSize,
          category: query.category,
          scope: query.scope,
          metric: query.metric,
          missingAddress: query.missingAddress,
          answerYear: query.answerYear,
          filter: query.filter,
          page: page,
          isCancelled: cancelled,
          excludeWithdraw: p.excludeWithdraw,
          useRepresentativeRecords: p.useRepresentativeRecords,
        );
      } else if (query.sort != ReportSort.defaults) {
        final snapshot =
            _clientSnapshot ??
            await (_buildingSnapshot ??= ClientSortedReports.build(
              read: p.readServerPage,
              categories: query.category == 'all'
                  ? const ['traffic', 'parking', 'safety', 'living', 'other']
                  : [query.category],
              matches: (r) => matches(r) && (query.predicate?.call(r) ?? true),
              isCancelled: cancelled,
            ));
        if (cancelled()) {
          if (!identical(snapshot, _clientSnapshot)) await snapshot.close();
          throw const QueryCancelled();
        }
        _clientSnapshot = snapshot;
        result = await snapshot.page(query.sort, page);
      } else if (query.category != 'all' &&
          query.filter.isEmpty &&
          query.predicate == null &&
          query.scope.isEmpty) {
        result = await p.readServerPage(
          query.category,
          offset: page * 200,
          limit: 200,
          isCancelled: cancelled,
        );
      } else if (query.predicate == null &&
          !displaySearch.isActive &&
          query.scope.isEmpty &&
          query.metric == null &&
          query.answerYear == null &&
          query.missingAddress == null &&
          await p.supportsServerSearch(isCancelled: cancelled)) {
        result = await p.readServerSearchPage(
          query.category,
          offset: page * 200,
          limit: 200,
          filter: query.filter,
          isCancelled: cancelled,
        );
      } else {
        // Arbitrary Dart predicates (FilteredListScreen dashboard drilldowns)
        // and rating scope retain the exact, cancellable legacy scan.
        final window = await scanClientReports(
          read: p.readServerPage,
          // 2026-10-11 5분류('기타'→안전신고·생활불편·기타). Client 서버가 아직 구버전이면
          // readServerPage 가 던지는 오류를 이 위젯 _error 로만 보인다(앱 전체는 깨지지 않는다).
          categories: query.category == 'all'
              ? const ['traffic', 'parking', 'safety', 'living', 'other']
              : [query.category],
          matches: (r) =>
              matches(r) &&
              (query.scope != 'rating' || RatingService.isListEligible(r)) &&
              (query.predicate?.call(r) ?? true),
          isCancelled: cancelled,
          offset: page * 200,
        );
        if (cancelled()) throw const QueryCancelled();
        if (window.reports.length > 200) {
          _remember(page + 1, (
            reports: window.reports.skip(200).toList(),
            total: window.total,
          ));
        }
        result = (
          reports: window.reports.take(200).toList(),
          total: window.total,
        );
      }
      if (cancelled()) throw const QueryCancelled();
      _remember(page, result);
      return result;
    } finally {
      if (generation == _generation) _pending.remove(page);
    }
  }

  /// 빈 목록과 조회 오류를 구분한다. 오류는 오류 톤 + "다시 시도"(SQ-U21).
  Widget _buildEmptyOrError() {
    final error = _error;
    if (error != null) {
      return SrEmptyState.error(
        title: '목록을 불러오지 못했습니다',
        message: '아래로 당기거나 다시 시도를 누르세요.',
        detail: error,
        onRetry: _refresh,
      );
    }
    final filtered = !widget.filter.isEmpty || widget.predicate != null;
    return SrEmptyState(
      icon: filtered ? Icons.search_off_rounded : Icons.inbox_outlined,
      title: filtered ? '조건에 맞는 신고가 없습니다' : '해당하는 신고가 없습니다',
      message: filtered ? '검색 조건을 바꾸거나 초기화해 보세요.' : null,
    );
  }

  void _toggle(Report r) => setState(() {
    _selected.contains(r.reportNumber)
        ? _selected.remove(r.reportNumber)
        : _selected.add(r.reportNumber);
  });
  @override
  Widget build(BuildContext context) {
    super.build(context);
    _watchDataset(context);
    return _buildList(context);
  }

  Widget _buildList(BuildContext context) => SelectionBackScope(
    selectionMode: _selected.isNotEmpty,
    onCancel: () => setState(_selected.clear),
    child: Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            children: [
              Text(
                !_candidateCount
                    ? '${widget.groupPage ? '전체 ${formatNumber(_total)}개 차량' : '전체 ${formatCount(_total)}'} · ${_page + 1} / ${((_total - 1) ~/ _pageSize + 1).clamp(1, 100000)} 페이지'
                    : '전체 대상 ${formatCount(_total)} · ${_page + 1}페이지에서 조건에 맞는 ${formatCount(_reports.length)}',
              ),
              IconButton(
                tooltip: '이전 페이지',
                onPressed: _loading || _page == 0
                    ? null
                    : () {
                        _resetPosition();
                        _page--;
                        _load();
                      },
                icon: const Icon(Icons.chevron_left),
              ),
              IconButton(
                tooltip: '다음 페이지',
                onPressed: _loading || (_page + 1) * _pageSize >= _total
                    ? null
                    : () {
                        _resetPosition();
                        _page++;
                        _load();
                      },
                icon: const Icon(Icons.chevron_right),
              ),
              if (_selected.isNotEmpty)
                TextButton(
                  onPressed: () => setState(
                    () => _selected.addAll(_reports.map((r) => r.reportNumber)),
                  ),
                  child: const Text('현재 페이지 일괄 선택'),
                ),
            ],
          ),
        ),
        SizedBox(
          height: 4,
          child: _loading ? const LinearProgressIndicator() : null,
        ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _refresh,
            child: !_loading && _reports.isEmpty
                ? _buildEmptyOrError()
                : _buildScrollView(context),
          ),
        ),
        if (_selected.isNotEmpty)
          SelectionActionBar(
            selectedReports: _reports
                .where((r) => _selected.contains(r.reportNumber))
                .toList(),
            onCancel: () => setState(_selected.clear),
            onActionDone: () {
              setState(_selected.clear);
              _refresh();
            },
          ),
      ],
    ),
  );

  Widget _buildScrollView(BuildContext context) {
    final center = _reports.indexWhere((r) => r.id == _centerId);
    final split = center < 0 ? 0 : center;
    final padding = srPagePadding(context, const EdgeInsets.all(12));
    Widget row(BuildContext context, int index) => KeyedSubtree(
      key: _rowKeys.putIfAbsent(_reports[index].id, GlobalKey.new),
      child: _buildRow(context, index),
    );
    return CustomScrollView(
      key: _viewportKey,
      controller: _scrollController,
      center: _centerKey,
      physics: const AlwaysScrollableScrollPhysics(),
      semanticChildCount: _reports.length,
      slivers: [
        if (split > 0)
          SliverPadding(
            padding: EdgeInsets.only(
              left: padding.left,
              right: padding.right,
              top: padding.top,
            ),
            sliver: SliverList(
              key: ValueKey(_centerId),
              delegate: SliverChildBuilderDelegate(
                (context, index) => row(context, split - index - 1),
                childCount: split,
                semanticIndexCallback: (_, index) => split - index - 1,
              ),
            ),
          ),
        SliverPadding(
          key: _centerKey,
          padding: EdgeInsets.only(
            left: padding.left,
            right: padding.right,
            top: split == 0 ? padding.top : 0,
            bottom: padding.bottom,
          ),
          sliver: SliverList(
            key: ValueKey(_centerId),
            delegate: SliverChildBuilderDelegate(
              (context, index) => _reports.isEmpty
                  ? const Padding(
                      padding: EdgeInsets.all(24),
                      child: Text('불러오는 중…'),
                    )
                  : row(context, split + index),
              childCount: _reports.isEmpty ? 1 : _reports.length - split,
              semanticIndexOffset: split,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildRow(BuildContext context, int index) {
    final r = _reports[index];
    if (widget.itemBuilder != null) {
      return widget.itemBuilder!(context, r);
    }
    return ReportListCard(
      report: r,
      selectionMode: _selected.isNotEmpty,
      isSelected: _selected.contains(r.reportNumber),
      onTap: () =>
          _selected.isNotEmpty ? _toggle(r) : showReportDetailSheet(context, r),
      onLongPress: () => _toggle(r),
      headerSuffix: widget.onRemove != null
          ? IconButton(
              tooltip: '감시 목록에서 제거',
              icon: const Icon(Icons.bookmark_remove_outlined),
              onPressed: () async {
                await widget.onRemove!(r);
                if (mounted) _refresh();
              },
            )
          : r.totalCount > 0
          ? StatusBadge(
              label: '${r.validCount}/${r.totalCount}회',
              color: Theme.of(context).colorScheme.primary,
            )
          : null,
      metaItems: [
        ReportCardMetaItem(
          icon: Icons.calendar_today,
          text: r.date.isNotEmpty ? '신고: ${r.date}' : '',
          wrapText: true,
        ),
        // 답변 전에는 빈 아이콘 줄을 두지 않는다.
        if (r.responseDate.isNotEmpty)
          ReportCardMetaItem(
            icon: Icons.event_available,
            text: '답변: ${r.responseDate}',
            wrapText: true,
          ),
        ReportCardMetaItem(icon: Icons.business, text: r.agency),
        ReportCardMetaItem(icon: Icons.person_outline, text: r.manager),
        // 다른 목록 카드와 같이 과태료(금액 미확인이면 추정 보조 표기) — redroid 실기기 확인 2026-10-12
        ReportCardMetaItem.fine(r),
        ReportCardMetaItem(icon: Icons.location_on_outlined, text: r.location),
      ],
    );
  }
}
