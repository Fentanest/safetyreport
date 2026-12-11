import '../models/app_mode.dart';
import '../widgets/local_paged_report_list.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../providers/report_provider.dart';
import '../models/report.dart';
import '../models/report_sort.dart';
import '../widgets/report_detail_sheet.dart';
import '../widgets/report_list_card.dart';
import '../widgets/report_sort_button.dart';
import '../widgets/selection_action_bar.dart';
import '../widgets/sr_empty_state.dart';
import '../widgets/sr_page_padding.dart';

/// 대시보드/통계 카드 탭 시 해당 조건에 맞는 신고만 보여주는 화면
class FilteredListScreen extends StatefulWidget {
  final String title;
  final String? metric;

  /// 'all', 'traffic', 'parking', 'safety', 'living', 'other' (2026-10-11 5분류)
  final String category;

  /// 조회 뒤 거르는 Dart 조건(대시보드 지표). null 이면 [reportFilter] 만으로 조회한다 —
  /// 페이지 나눔·건수·서버 검색이 조회 조건 그대로 맞는다(통계 전체 탭 drilldown).
  final bool Function(Report)? filter;

  /// 전체 통계 드릴다운의 연도·법규·기관 조건. 공용 목록 필터와 독립적이다.
  final ReportFilter reportFilter;

  const FilteredListScreen({
    super.key,
    required this.title,
    this.metric,
    required this.category,
    this.filter,
    this.reportFilter = const ReportFilter(),
  });

  @override
  State<FilteredListScreen> createState() => _FilteredListScreenState();
}

class _FilteredListScreenState extends State<FilteredListScreen> {
  final Set<String> _selected = {};
  bool get _selectionMode => _selected.isNotEmpty;

  /// 보완요청 탭은 보완요청일 정렬(오래된 요청부터)을 고를 수 있고, 고른 값을 기억한다.
  bool get _supplementMode => widget.metric == '보완 요청';
  ReportSort _sort = ReportSort.defaults;

  @override
  void initState() {
    super.initState();
    _loadSort();
  }

  Future<void> _loadSort() async {
    if (!_supplementMode) return;
    final prefs = await SharedPreferences.getInstance();
    final scope = 'supplement';
    final restored = ReportSort.restore(
      prefs.getString('report_sort:$scope'),
      supplement: true,
    );
    if (!mounted) return;
    setState(() => _sort = restored);
  }

  Future<void> _changeSort(ReportSort sort) async {
    final scope = 'supplement';
    setState(() {
      _sort = sort;
      _selected.clear();
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('report_sort:$scope', sort.stored);
  }

  void _toggleSelect(String rn) => setState(() {
    _selected.contains(rn) ? _selected.remove(rn) : _selected.add(rn);
  });

  void _clearSelection() => setState(() => _selected.clear());

  List<Report> _getReports(ReportProvider provider) {
    final List<Report> base;
    if (widget.category == 'traffic') {
      base = provider.trafficReports;
    } else if (widget.category == 'parking') {
      base = provider.parkingReports;
    } else if (widget.category == 'safety') {
      base = provider.safetyReports;
    } else if (widget.category == 'living') {
      base = provider.livingReports;
    } else if (widget.category == 'other') {
      base = provider.otherReports;
    } else {
      base = [
        ...provider.trafficReports,
        ...provider.parkingReports,
        ...provider.safetyReports,
        ...provider.livingReports,
        ...provider.otherReports,
      ];
    }
    final filter = widget.filter;
    return filter == null ? base : base.where(filter).toList();
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ReportProvider>();
    if (provider.appMode == AppMode.standalone ||
        provider.appMode == AppMode.server) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.title)),
        body: Column(
          children: [
            if (_supplementMode)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: ReportSortButton(
                    sort: _sort,
                    supplementMode: true,
                    onChanged: _changeSort,
                  ),
                ),
              ),
            Expanded(
              child: LocalPagedReportList(
                category: widget.category,
                filter: widget.reportFilter,
                metric: widget.metric,
                sort: _sort,
                predicate:
                    (provider.appMode == AppMode.server ||
                        widget.metric == null)
                    ? widget.filter
                    : null,
              ),
            ),
          ],
        ),
      );
    }
    final reports = _getReports(provider);
    final selectedReports = reports
        .where((r) => _selected.contains(r.reportNumber))
        .toList();

    return Scaffold(
      appBar: _selectionMode
          ? AppBar(
              leading: IconButton(
                icon: const Icon(Icons.close),
                tooltip: '선택 취소',
                onPressed: _clearSelection,
              ),
              title: Text('${_selected.length}개 선택됨'),
              backgroundColor: Theme.of(context).colorScheme.primaryContainer,
              foregroundColor: Theme.of(context).colorScheme.onPrimaryContainer,
            )
          : AppBar(
              title: Text(widget.title),
              actions: [
                Padding(
                  padding: const EdgeInsets.only(right: 14),
                  child: Center(
                    child: Text(
                      '${reports.length}건',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
              ],
            ),
      body: Stack(
        children: [
          provider.isLoading && reports.isEmpty
              ? const Center(child: CircularProgressIndicator())
              : reports.isEmpty
              ? const SrEmptyState(
                  icon: Icons.inbox_outlined,
                  title: '해당하는 신고가 없습니다',
                )
              : ListView.builder(
                  padding: srPagePadding(
                    context,
                    EdgeInsets.fromLTRB(12, 8, 12, _selectionMode ? 100 : 20),
                  ),
                  itemCount: reports.length,
                  itemBuilder: (ctx, i) => _buildCard(reports[i]),
                ),
          if (_selectionMode)
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: SelectionActionBar(
                selectedReports: selectedReports,
                onCancel: _clearSelection,
                onActionDone: _clearSelection,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildCard(Report r) {
    final isSelected = _selected.contains(r.reportNumber);

    return ReportListCard(
      report: r,
      selectionMode: _selectionMode,
      isSelected: isSelected,
      onTap: _selectionMode
          ? () => _toggleSelect(r.reportNumber)
          : () => showReportDetailSheet(context, r),
      onLongPress: () {
        if (!_selectionMode) {
          setState(() => _selected.add(r.reportNumber));
        }
      },
      metaItems: [
        ReportCardMetaItem(
          icon: Icons.calendar_today,
          text: r.date.isNotEmpty ? '신고: ${r.date}' : '',
        ),
        ReportCardMetaItem(
          icon: Icons.event_available,
          text: r.responseDate.isNotEmpty ? '답변: ${r.responseDate}' : '',
        ),
        ReportCardMetaItem(icon: Icons.business, text: r.agency),
        ReportCardMetaItem(icon: Icons.person_outline, text: r.manager),
        ReportCardMetaItem.fine(r),
      ],
    );
  }
}
