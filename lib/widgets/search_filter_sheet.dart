import '../services/law_values.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/search_filter_layout.dart';
import '../providers/report_provider.dart';

import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';

/// 신고 리스트 / 검색탭 공용 상세검색 팝업
/// 상세 검색 시트를 연다. 키보드와 긴 내용 때문에 높이가 화면 끝까지 갈 수 있으므로
/// 상태 표시줄 아래에서 멈추게 한다(useSafeArea, SQ-U07). 손잡이·모서리는 테마를 따른다.
Future<void> showSearchFilterSheet(
  BuildContext context, {
  required ReportProvider provider,
  bool ratingManagementMode = false,
  ReportFilter? initialFilter,
  ValueChanged<ReportFilter>? onApply,
}) {
  // 저장된 주요 검색 배치를 미리 읽어 캐시를 데운다. 시트는 캐시/기본값으로 바로 열고,
  // 읽기가 끝나면 initState 의 setState 로 반영하므로 열기 자체를 막지 않는다.
  unawaited(SearchFilterLayoutStore.ensureLoaded());
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => SearchFilterSheet(
      provider: provider,
      ratingManagementMode: ratingManagementMode,
      initialFilter: initialFilter,
      onApply: onApply,
    ),
  );
}

class SearchFilterSheet extends StatefulWidget {
  final ReportProvider provider;
  final bool ratingManagementMode;

  /// [onApply] 가 있으면 공용 필터(provider.filter) 대신 이 조건으로 시작하고,
  /// 적용·초기화 결과를 [onApply] 로만 돌려준다(드릴다운 화면의 지역 조건, SQ-U02).
  final ReportFilter? initialFilter;
  final ValueChanged<ReportFilter>? onApply;
  const SearchFilterSheet({
    super.key,
    required this.provider,
    this.ratingManagementMode = false,
    this.initialFilter,
    this.onApply,
  });

  @override
  State<SearchFilterSheet> createState() => _SearchFilterSheetState();
}

class _SearchFilterSheetState extends State<SearchFilterSheet> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _numCtrl;
  late final TextEditingController _idCtrl;
  late final TextEditingController _ratingCauseCtrl;
  late final TextEditingController _agencyCtrl;
  late final TextEditingController _managerCtrl;
  late final TextEditingController _carCtrl;
  late final TextEditingController _locationCtrl;
  late final TextEditingController _fineCtrl;
  late final TextEditingController _supplementCountCtrl;
  late final TextEditingController _reportContentCtrl;
  late final TextEditingController _processContentCtrl;
  late final TextEditingController _occurTimeStartCtrl;
  late final TextEditingController _occurTimeEndCtrl;

  late List<String> _selectedStatuses;
  late List<String> _selectedRatings;
  late String _reportDateStart;
  late String _reportDateEnd;
  late String _occurDateStart;
  late String _occurDateEnd;
  late String _responseDateStart;
  late String _responseDateEnd;
  late bool _excludePolice;
  late bool _onlyPolice;
  late String _selectedLaw;
  // 드릴다운 기관·담당자 조건은 해당 이름을 바꾸지 않고 적용하면 유지한다.
  late ReportFilter _initialFilter;
  // 드릴다운(통계 막대·상세 링크)에서 받은 저장 키 소속 판정. 법규를 바꾸지 않고 적용하면 그대로 유지한다.
  late String _initialLaw;
  late bool _initialLawExact;
  late String _pollStatus;
  bool _statusExpanded = false;
  bool _ratingExpanded = false;

  /// "조건 더 보기" 펼침(SQ-U27). 접힌 칸에 값이 있으면 처음부터 펼친다.
  late bool _moreExpanded;

  /// 주요 검색 / 조건 더 보기 배치(저장된 구성). 시트가 열린 동안 즉시 반영된다.
  late SearchFilterLayout _layout;

  final FocusNode _selectionSubmitFocusNode = FocusNode();

  static const _fallbackStatusOptions = [
    '수용',
    '일부수용',
    '불수용',
    '처리중',
    '보완요청',
    '취하',
    '기타',
    '답변완료',
  ];
  static const _ratingOptions = <MapEntry<String, String>>[
    MapEntry('__none__', '없음'),
    MapEntry('1', '1점'),
    MapEntry('2', '2점'),
    MapEntry('3', '3점'),
    MapEntry('4', '4점'),
    MapEntry('5', '5점'),
  ];
  static const _pollStatusOptions = <String>['참여 완료', '참여 가능'];

  static String _canonicalStatusOption(String value) {
    final trimmed = value.trim();
    if (trimmed == '진행' ||
        trimmed == '진행중' ||
        trimmed == '검토중' ||
        trimmed == '처리중') {
      return '처리중';
    }
    return trimmed;
  }

  @override
  void initState() {
    super.initState();
    _layout = SearchFilterLayoutStore.current;
    final f = widget.initialFilter ?? widget.provider.filter;
    _initialFilter = f;
    _nameCtrl = TextEditingController(text: f.name);
    _numCtrl = TextEditingController(text: f.reportNumber);
    _idCtrl = TextEditingController(text: f.id);
    _ratingCauseCtrl = TextEditingController(
      text: widget.ratingManagementMode ? '' : f.ratingCause,
    );
    _agencyCtrl = TextEditingController(text: f.agency);
    _managerCtrl = TextEditingController(text: f.manager);
    _carCtrl = TextEditingController(text: f.carNumber);
    _locationCtrl = TextEditingController(text: f.location);
    _fineCtrl = TextEditingController(text: f.fine);
    _supplementCountCtrl = TextEditingController(text: f.supplementCount);
    _reportContentCtrl = TextEditingController(text: f.reportContent);
    _processContentCtrl = TextEditingController(text: f.processContent);
    _occurTimeStartCtrl = TextEditingController(text: f.occurTimeStart);
    _occurTimeEndCtrl = TextEditingController(text: f.occurTimeEnd);
    _selectedStatuses = f.statuses
        .map(_canonicalStatusOption)
        .where((v) => v.isNotEmpty)
        .toSet()
        .toList();
    _selectedRatings = widget.ratingManagementMode
        ? <String>[]
        : List<String>.from(f.ratings);
    _reportDateStart = f.reportDateStart;
    _reportDateEnd = f.reportDateEnd;
    _occurDateStart = f.occurDateStart;
    _occurDateEnd = f.occurDateEnd;
    _responseDateStart = f.responseDateStart;
    _responseDateEnd = f.responseDateEnd;
    _excludePolice = f.excludePolice;
    _onlyPolice = f.onlyPolice;
    // 법규 검색 v2 를 모르는 Client 서버는 저장값 완전 일치 — 원문 값을 정규화하지 않는다.
    _selectedLaw = widget.provider.lawKeySearchSupported
        ? canonicalLaw(f.law)
        : f.law.trim();
    _initialLaw = _selectedLaw;
    _initialLawExact = f.lawExact;
    _pollStatus = widget.ratingManagementMode ? '' : f.pollStatus;
    _moreExpanded = _hasHiddenValue;
    widget.provider.addListener(_metadataChanged);
    unawaited(widget.provider.fetchFilterOptions().catchError((Object _) {}));
    // showSearchFilterSheet 가 미리 읽지 못한 경우(직접 띄운 시험·다른 경로)에도 저장 구성을 반영한다.
    unawaited(
      SearchFilterLayoutStore.ensureLoaded().then((layout) {
        if (!mounted || layout == _layout) return;
        setState(() {
          _layout = layout;
          if (_hasHiddenValue) _moreExpanded = true;
        });
      }),
    );
  }

  /// 주요 검색에 보이는 항목(별점 관리 모드에서는 별점 관련 3항목을 숨긴다).
  List<SearchFilterSlot> get _primarySlots => [
    for (final slot in _layout.primary)
      if (_isSlotVisible(slot)) slot,
  ];

  /// "조건 더 보기"에 보이는 항목.
  List<SearchFilterSlot> get _moreSlots => [
    for (final slot in _layout.more)
      if (_isSlotVisible(slot)) slot,
  ];

  static const _ratingOnlySlots = <SearchFilterSlot>{
    SearchFilterSlot.ratings,
    SearchFilterSlot.pollStatus,
    SearchFilterSlot.ratingCause,
  };

  bool _isSlotVisible(SearchFilterSlot slot) =>
      !widget.ratingManagementMode || !_ratingOnlySlots.contains(slot);

  /// 지금 "조건 더 보기"에 배치된 항목 중 값이 있는 것이 있는지.
  bool get _hasHiddenValue => _moreSlots.any(_slotHasValue);

  bool _slotHasValue(SearchFilterSlot slot) {
    switch (slot) {
      case SearchFilterSlot.carNumber:
        return _carCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.reportNumber:
        return _numCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.statuses:
        return _selectedStatuses.isNotEmpty;
      case SearchFilterSlot.agency:
        return _agencyCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.id:
        return _idCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.manager:
        return _managerCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.fine:
        return _fineCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.ratings:
        return !widget.ratingManagementMode && _selectedRatings.isNotEmpty;
      case SearchFilterSlot.name:
        return _nameCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.law:
        return _selectedLaw.isNotEmpty;
      case SearchFilterSlot.location:
        return _locationCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.reportContent:
        return _reportContentCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.processContent:
        return _processContentCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.supplementCount:
        return _supplementCountCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.pollStatus:
        return !widget.ratingManagementMode && _pollStatus.isNotEmpty;
      case SearchFilterSlot.ratingCause:
        return !widget.ratingManagementMode &&
            _ratingCauseCtrl.text.trim().isNotEmpty;
      case SearchFilterSlot.policeFilter:
        return _excludePolice || _onlyPolice;
      case SearchFilterSlot.reportDate:
        return _reportDateStart.isNotEmpty || _reportDateEnd.isNotEmpty;
      case SearchFilterSlot.occurDate:
        return _occurDateStart.isNotEmpty || _occurDateEnd.isNotEmpty;
      case SearchFilterSlot.responseDate:
        return _responseDateStart.isNotEmpty || _responseDateEnd.isNotEmpty;
      case SearchFilterSlot.occurTime:
        return _occurTimeStartCtrl.text.trim().isNotEmpty ||
            _occurTimeEndCtrl.text.trim().isNotEmpty;
    }
  }

  static bool _isDateSlot(SearchFilterSlot slot) =>
      slot == SearchFilterSlot.reportDate ||
      slot == SearchFilterSlot.occurDate ||
      slot == SearchFilterSlot.responseDate ||
      slot == SearchFilterSlot.occurTime;

  void _metadataChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.provider.removeListener(_metadataChanged);
    for (final c in [
      _nameCtrl,
      _numCtrl,
      _idCtrl,
      _agencyCtrl,
      _managerCtrl,
      _carCtrl,
      _locationCtrl,
      _fineCtrl,
      _supplementCountCtrl,
      _reportContentCtrl,
      _ratingCauseCtrl,
      _processContentCtrl,
      _occurTimeStartCtrl,
      _occurTimeEndCtrl,
    ]) {
      c.dispose();
    }
    _selectionSubmitFocusNode.dispose();
    super.dispose();
  }

  Future<String?> _pickDate(String current) async {
    final now = DateTime.now();
    final init = current.isNotEmpty ? DateTime.tryParse(current) ?? now : now;
    final picked = await showDatePicker(
      context: context,
      initialDate: init,
      firstDate: DateTime(2020),
      lastDate: now,
    );
    if (picked == null) return null;
    return '${picked.year}-${picked.month.toString().padLeft(2, '0')}-'
        '${picked.day.toString().padLeft(2, '0')}';
  }

  void _apply() {
    final apply = widget.onApply ?? widget.provider.setFilter;
    apply(
      ReportFilter(
        name: _nameCtrl.text.trim(),
        reportNumber: _numCtrl.text.trim(),
        id: _idCtrl.text.trim(),
        ratings: widget.ratingManagementMode
            ? const <String>[]
            : List<String>.from(_selectedRatings),
        ratingCause: widget.ratingManagementMode
            ? ''
            : _ratingCauseCtrl.text.trim(),
        agency: _agencyCtrl.text.trim(),
        agencyKey: _agencyCtrl.text.trim() == _initialFilter.agency.trim()
            ? _initialFilter.agencyKey
            : '',
        manager: _managerCtrl.text.trim(),
        managerExact:
            _initialFilter.managerExact &&
            _managerCtrl.text.trim() == _initialFilter.manager.trim(),
        carNumber: _carCtrl.text.trim(),
        law: _selectedLaw,
        lawExact: _initialLawExact && _selectedLaw == _initialLaw,
        location: _locationCtrl.text.trim(),
        coordinates: _initialFilter.coordinates,
        fine: _fineCtrl.text.trim(),
        supplementCount: _supplementCountCtrl.text.trim(),
        reportContent: _reportContentCtrl.text.trim(),
        processContent: _processContentCtrl.text.trim(),
        statuses: List<String>.from(_selectedStatuses),
        reportDateStart: _reportDateStart,
        reportDateEnd: _reportDateEnd,
        occurDateStart: _occurDateStart,
        occurDateEnd: _occurDateEnd,
        responseDateStart: _responseDateStart,
        responseDateEnd: _responseDateEnd,
        occurTimeStart: _occurTimeStartCtrl.text.trim(),
        occurTimeEnd: _occurTimeEndCtrl.text.trim(),
        excludePolice: _excludePolice,
        onlyPolice: _onlyPolice,
        pollStatus: widget.ratingManagementMode ? '' : _pollStatus,
      ),
    );
    Navigator.pop(context);
  }

  void _clear() {
    final apply = widget.onApply;
    if (apply != null) {
      apply(const ReportFilter());
    } else {
      widget.provider.clearFilter();
    }
    Navigator.pop(context);
  }

  List<MapEntry<String, String>> get _statusOptions {
    final fromProvider = widget.provider.availableStatuses;
    final source = fromProvider.isNotEmpty
        ? fromProvider
        : _fallbackStatusOptions;
    final seen = <String>{};
    final values = <String>[...source, ..._selectedStatuses];
    return values
        .map(_canonicalStatusOption)
        .where((value) => value.isNotEmpty && seen.add(value))
        .map((value) => MapEntry(value, value))
        .toList();
  }

  List<String> get _lawOptions {
    final seen = <String>{};
    final values = <String>[...widget.provider.availableLaws, _selectedLaw];
    final keyed = widget.provider.lawKeySearchSupported;
    return values
        .map((value) => keyed ? canonicalLaw(value) : value.trim())
        .where((value) => value.isNotEmpty && seen.add(value))
        .toList();
  }

  String _singleSelectLabel(String value) {
    if (value == kEmptyLawFilterValue) return '없음';
    return value;
  }

  String _selectionSummary(
    List<MapEntry<String, String>> options,
    List<String> selectedValues,
  ) {
    final labels = options
        .where((option) => selectedValues.contains(option.key))
        .map((option) => option.value)
        .toList();
    if (labels.isEmpty) return '전체';
    if (labels.length <= 2) return labels.join(', ');
    return '${labels.first} 외 ${labels.length - 1}개';
  }

  void _toggleSelection(
    List<String> selectedValues,
    String value,
    List<MapEntry<String, String>> options,
  ) {
    final idx = selectedValues.indexOf(value);
    if (idx >= 0) {
      selectedValues.removeAt(idx);
    } else {
      selectedValues.add(value);
      final order = {
        for (var i = 0; i < options.length; i++) options[i].key: i,
      };
      selectedValues.sort(
        (a, b) => (order[a] ?? 999).compareTo(order[b] ?? 999),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final statusOptions = _statusOptions;
    final lawOptions = _lawOptions;
    var dateSectionShown = false;
    List<Widget> slotWidgets(List<SearchFilterSlot> slots) {
      final widgets = <Widget>[];
      for (final slot in slots) {
        if (_isDateSlot(slot) && !dateSectionShown) {
          widgets.add(_sectionLabel(context, '날짜 / 시각 범위'));
          widgets.add(const SizedBox(height: 8));
          dateSectionShown = true;
        }
        widgets.add(
          _slotWidget(
            context,
            slot,
            statusOptions: statusOptions,
            lawOptions: lawOptions,
          ),
        );
        widgets.add(const SizedBox(height: 8));
      }
      return widgets;
    }

    return Focus(
      focusNode: _selectionSubmitFocusNode,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        if (!_selectionSubmitFocusNode.hasPrimaryFocus ||
            event is! KeyDownEvent) {
          return KeyEventResult.ignored;
        }
        final key = event.logicalKey;
        if (key != LogicalKeyboardKey.enter &&
            key != LogicalKeyboardKey.numpadEnter) {
          return KeyEventResult.ignored;
        }
        _apply();
        return KeyEventResult.handled;
      },
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(context).viewInsets.bottom,
          left: 20,
          right: 20,
          // 손잡이는 테마(showDragHandle)가 그린다(SQ-U07).
          top: 0,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    '상세 검색',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                  TextButton(onPressed: _clear, child: const Text('전체 초기화')),
                ],
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(SrRadius.lg),
                  border: Border.all(color: context.sr.border),
                ),
                child: const Text(
                  "안내: '&'는 AND, ','는 OR 조건입니다.",
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(height: 12),

              // 자주 쓰는 4칸을 펼쳐 두고 나머지는 "조건 더 보기"에 접는다(SQ-U27).
              // 실제 배치는 저장된 주요 검색 구성(SearchFilterLayout)을 따른다.
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(child: _sectionLabel(context, '주요 검색')),
                  TextButton.icon(
                    key: const ValueKey('search-filter-edit-layout'),
                    onPressed: _editLayout,
                    icon: const Icon(Icons.tune, size: 16),
                    label: const Text('주요 검색 편집'),
                  ),
                ],
              ),
              ...slotWidgets(_primarySlots),
              _moreToggle(context),
              if (_moreExpanded) ...[
                const SizedBox(height: 4),
                _sectionLabel(context, '추가 조건'),
                ...slotWidgets(_moreSlots),
              ],
              const SizedBox(height: 20),
              FilledButton.icon(
                icon: const Icon(Icons.search, size: 18),
                label: const Text('검색 적용'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                onPressed: _apply,
              ),
              const SizedBox(height: 20),
            ],
          ),
        ),
      ),
    );
  }

  Widget _moreToggle(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final active = !_moreExpanded && _hasHiddenValue;
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        key: const ValueKey('search-filter-more'),
        onPressed: () => setState(() => _moreExpanded = !_moreExpanded),
        icon: Icon(_moreExpanded ? Icons.expand_less : Icons.expand_more),
        label: Text(
          _moreExpanded
              ? '조건 접기'
              : active
              ? '조건 더 보기 (적용 중)'
              : '조건 더 보기',
        ),
        style: TextButton.styleFrom(
          foregroundColor: scheme.primary,
          minimumSize: const Size(48, 48),
        ),
      ),
    );
  }

  /// 현재 배치(slot) 하나를 기존 입력 위젯 그대로 그린다.
  Widget _slotWidget(
    BuildContext context,
    SearchFilterSlot slot, {
    required List<MapEntry<String, String>> statusOptions,
    required List<String> lawOptions,
  }) {
    switch (slot) {
      case SearchFilterSlot.carNumber:
        return _input(_carCtrl, '차량번호', Icons.directions_car_outlined);
      case SearchFilterSlot.reportNumber:
        return _input(_numCtrl, '신고번호', Icons.tag);
      case SearchFilterSlot.statuses:
        return _multiSelectDropdown(
          context: context,
          label: '처리상태',
          icon: Icons.checklist_outlined,
          options: statusOptions,
          selectedValues: _selectedStatuses,
          expanded: _statusExpanded,
          onToggleExpanded: () => setState(() {
            _statusExpanded = !_statusExpanded;
            if (_statusExpanded) _ratingExpanded = false;
          }),
          onToggleValue: (value) {
            setState(() {
              _toggleSelection(_selectedStatuses, value, statusOptions);
            });
            _selectionSubmitFocusNode.requestFocus();
          },
          onClear: () {
            setState(() => _selectedStatuses.clear());
            _selectionSubmitFocusNode.requestFocus();
          },
        );
      case SearchFilterSlot.agency:
        return _input(_agencyCtrl, '처리기관', Icons.business_outlined);
      case SearchFilterSlot.id:
        // 신고번호(#)와 구분되는 아이콘(SQ-U27).
        return _input(_idCtrl, 'ID', Icons.fingerprint);
      case SearchFilterSlot.manager:
        return _input(_managerCtrl, '담당자', Icons.person_outline);
      case SearchFilterSlot.fine:
        return _input(_fineCtrl, '과태료/범칙금', Icons.monetization_on_outlined);
      case SearchFilterSlot.ratings:
        return _multiSelectDropdown(
          context: context,
          label: '별점',
          icon: Icons.star_outline,
          options: _ratingOptions,
          selectedValues: _selectedRatings,
          expanded: _ratingExpanded,
          onToggleExpanded: () => setState(() {
            _ratingExpanded = !_ratingExpanded;
            if (_ratingExpanded) _statusExpanded = false;
          }),
          onToggleValue: (value) {
            setState(() {
              _toggleSelection(_selectedRatings, value, _ratingOptions);
            });
            _selectionSubmitFocusNode.requestFocus();
          },
          onClear: () {
            setState(() => _selectedRatings.clear());
            _selectionSubmitFocusNode.requestFocus();
          },
        );
      case SearchFilterSlot.name:
        return _input(
          _nameCtrl,
          '신고명',
          Icons.description_outlined,
          preserveNewlines: true,
        );
      case SearchFilterSlot.law:
        return _singleSelectDropdown(
          context: context,
          label: '위반법규',
          icon: Icons.gavel_outlined,
          options: lawOptions,
          currentValue: _selectedLaw,
          onChanged: (value) {
            setState(() => _selectedLaw = value);
            _selectionSubmitFocusNode.requestFocus();
          },
        );
      case SearchFilterSlot.location:
        return _input(_locationCtrl, '위반장소', Icons.location_on_outlined);
      case SearchFilterSlot.reportContent:
        return _input(
          _reportContentCtrl,
          '신고내용',
          Icons.article_outlined,
          preserveNewlines: true,
        );
      case SearchFilterSlot.processContent:
        return _input(
          _processContentCtrl,
          '처리내용',
          Icons.task_alt_outlined,
          preserveNewlines: true,
        );
      case SearchFilterSlot.supplementCount:
        return _input(_supplementCountCtrl, '보완횟수', Icons.history_edu_outlined);
      case SearchFilterSlot.pollStatus:
        return _singleSelectDropdown(
          context: context,
          label: '만족도 조사 여부',
          icon: Icons.poll_outlined,
          options: _pollStatusOptions,
          currentValue: _pollStatus,
          onChanged: (value) {
            setState(() => _pollStatus = value);
            _selectionSubmitFocusNode.requestFocus();
          },
        );
      case SearchFilterSlot.ratingCause:
        return _input(
          _ratingCauseCtrl,
          '별점사유',
          Icons.comment_outlined,
          preserveNewlines: true,
        );
      case SearchFilterSlot.policeFilter:
        return _policeFilterRow(context);
      case SearchFilterSlot.reportDate:
        return _dateRange(
          context,
          '신고일',
          _reportDateStart,
          _reportDateEnd,
          Theme.of(context).colorScheme.primary,
          (d) => setState(() => _reportDateStart = d),
          (d) => setState(() => _reportDateEnd = d),
        );
      case SearchFilterSlot.occurDate:
        return _dateRange(
          context,
          '발생일',
          _occurDateStart,
          _occurDateEnd,
          Theme.of(context).colorScheme.secondary,
          (d) => setState(() => _occurDateStart = d),
          (d) => setState(() => _occurDateEnd = d),
        );
      case SearchFilterSlot.responseDate:
        return _dateRange(
          context,
          '답변일',
          _responseDateStart,
          _responseDateEnd,
          Theme.of(context).colorScheme.tertiary,
          (d) => setState(() => _responseDateStart = d),
          (d) => setState(() => _responseDateEnd = d),
        );
      case SearchFilterSlot.occurTime:
        return _occurTimeRow(context);
    }
  }

  Widget _policeFilterRow(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _toggleChip(context, '경찰기관 제외', _excludePolice, () {
            setState(() {
              _excludePolice = !_excludePolice;
              if (_excludePolice) _onlyPolice = false;
            });
            _selectionSubmitFocusNode.requestFocus();
          }),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _toggleChip(context, '경찰기관만', _onlyPolice, () {
            setState(() {
              _onlyPolice = !_onlyPolice;
              if (_onlyPolice) _excludePolice = false;
            });
            _selectionSubmitFocusNode.requestFocus();
          }),
        ),
      ],
    );
  }

  Widget _occurTimeRow(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 56,
          padding: const EdgeInsets.only(right: 8),
          child: Text(
            '발생시각',
            style: TextStyle(
              fontSize: 12,
              color: context.sr.textSecondary,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        Expanded(
          child: TextField(
            controller: _occurTimeStartCtrl,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(
              hintText: '14:30',
              border: OutlineInputBorder(),
              isDense: true,
              contentPadding: EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 10,
              ),
            ),
          ),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 6),
          child: Text('~'),
        ),
        Expanded(
          child: TextField(
            controller: _occurTimeEndCtrl,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _apply(),
            decoration: const InputDecoration(
              hintText: '15:00',
              border: OutlineInputBorder(),
              isDense: true,
              contentPadding: EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 10,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _editLayout() async {
    final next = await showModalBottomSheet<SearchFilterLayout>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _SearchFilterLayoutEditor(initial: _layout),
    );
    if (next == null || !mounted) return;
    await SearchFilterLayoutStore.save(next);
    if (!mounted) return;
    setState(() {
      _layout = next;
      if (_hasHiddenValue) _moreExpanded = true;
    });
  }

  Widget _sectionLabel(BuildContext context, String label) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.bold,
          color: context.sr.textSecondary,
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  Widget _input(
    TextEditingController ctrl,
    String label,
    IconData icon, {
    bool enabled = true,
    bool preserveNewlines = false,
  }) {
    return TextField(
      key: ValueKey('search-input-$label'),
      controller: ctrl,
      enabled: enabled,
      // maxLines=1은 붙여넣은 LF까지 지운다. 실제 여러 줄 필드만 원문을
      // 보존하고, 짧은 검색어의 검색 키/제출 동작은 그대로 유지한다.
      minLines: 1,
      maxLines: preserveNewlines ? 3 : 1,
      keyboardType: preserveNewlines
          ? TextInputType.multiline
          : TextInputType.text,
      textInputAction: TextInputAction.search,
      onSubmitted: (_) => _apply(),
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        prefixIcon: Icon(icon, size: 18),
        isDense: true,
      ),
    );
  }

  Widget _multiSelectDropdown({
    required BuildContext context,
    required String label,
    required IconData icon,
    required List<MapEntry<String, String>> options,
    required List<String> selectedValues,
    required bool expanded,
    required VoidCallback onToggleExpanded,
    required ValueChanged<String> onToggleValue,
    required VoidCallback onClear,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(SrRadius.md),
          onTap: onToggleExpanded,
          child: InputDecorator(
            decoration: InputDecoration(
              labelText: label,
              border: const OutlineInputBorder(),
              prefixIcon: Icon(icon, size: 18),
              suffixIcon: Icon(
                expanded ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
              ),
              isDense: true,
            ),
            child: Text(
              _selectionSummary(options, selectedValues),
              style: TextStyle(
                color: selectedValues.isEmpty ? context.sr.textSecondary : null,
              ),
            ),
          ),
        ),
        if (expanded) ...[
          const SizedBox(height: 6),
          Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(SrRadius.lg),
              border: Border.all(color: context.sr.border),
              color: Theme.of(context).colorScheme.surface,
            ),
            child: Column(
              children: [
                _multiSelectOption(
                  context: context,
                  label: '전체',
                  selected: selectedValues.isEmpty,
                  onTap: onClear,
                  onSubmit: _apply,
                ),
                Divider(height: 1, color: context.sr.border),
                ...options.map(
                  (option) => _multiSelectOption(
                    context: context,
                    label: option.value,
                    selected: selectedValues.contains(option.key),
                    onTap: () => onToggleValue(option.key),
                    onSubmit: _apply,
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _singleSelectDropdown({
    required BuildContext context,
    required String label,
    required IconData icon,
    required List<String> options,
    required String currentValue,
    required ValueChanged<String> onChanged,
  }) {
    return InputDecorator(
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        prefixIcon: Icon(icon, size: 18),
        isDense: true,
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: currentValue.isEmpty ? null : currentValue,
          hint: Text(
            '전체',
            style: TextStyle(color: context.sr.textSecondary, fontSize: 14),
          ),
          isExpanded: true,
          isDense: true,
          items: [
            const DropdownMenuItem(value: '', child: Text('전체')),
            ...options.map(
              (option) => DropdownMenuItem(
                value: option,
                child: Text(_singleSelectLabel(option)),
              ),
            ),
          ],
          onChanged: (value) => onChanged(value ?? ''),
        ),
      ),
    );
  }

  Widget _multiSelectOption({
    required BuildContext context,
    required String label,
    required bool selected,
    required VoidCallback onTap,
    VoidCallback? onSubmit,
  }) {
    return Focus(
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent) return KeyEventResult.ignored;
        final key = event.logicalKey;
        if (key != LogicalKeyboardKey.enter &&
            key != LogicalKeyboardKey.numpadEnter) {
          return KeyEventResult.ignored;
        }
        onTap();
        if (onSubmit != null) {
          onSubmit();
        }
        return KeyEventResult.handled;
      },
      child: InkWell(
        onTap: onTap,
        canRequestFocus: true,
        borderRadius: BorderRadius.circular(SrRadius.lg),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
              SizedBox(
                width: 18,
                child: Text(
                  selected ? 'v' : '',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.primary,
                    fontSize: 14,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _toggleChip(
    BuildContext context,
    String label,
    bool active,
    VoidCallback onTap,
  ) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          color: active
              ? Theme.of(context).colorScheme.primaryContainer
              : context.sr.surfaceAlt,
          borderRadius: BorderRadius.circular(SrRadius.md),
          border: Border.all(
            color: active
                ? Theme.of(context).colorScheme.primary
                : context.sr.border,
            width: 1.5,
          ),
        ),
        child: Center(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: active
                  ? Theme.of(context).colorScheme.onPrimaryContainer
                  : context.sr.textSecondary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _dateRange(
    BuildContext context,
    String label,
    String start,
    String end,
    Color color,
    ValueChanged<String> onStart,
    ValueChanged<String> onEnd,
  ) {
    return Row(
      children: [
        Container(
          width: 40,
          padding: const EdgeInsets.only(right: 8),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: color,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        Expanded(
          child: _dateTap(
            context,
            start.isEmpty ? '시작일' : start,
            color,
            () async {
              final d = await _pickDate(start);
              if (d != null) onStart(d);
            },
            start.isNotEmpty ? () => onStart('') : null,
          ),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 6),
          child: Text('~'),
        ),
        Expanded(
          child: _dateTap(context, end.isEmpty ? '종료일' : end, color, () async {
            final d = await _pickDate(end);
            if (d != null) onEnd(d);
          }, end.isNotEmpty ? () => onEnd('') : null),
        ),
      ],
    );
  }

  Widget _dateTap(
    BuildContext context,
    String label,
    Color color,
    VoidCallback onTap,
    VoidCallback? onClear,
  ) {
    final hasValue = label != '시작일' && label != '종료일';
    return OutlinedButton(
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        side: BorderSide(color: hasValue ? color : context.sr.border),
        foregroundColor: hasValue ? color : context.sr.textSecondary,
      ),
      onPressed: onTap,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Expanded(
            child: Text(
              label,
              style: const TextStyle(fontSize: 12),
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
            ),
          ),
          if (onClear != null)
            GestureDetector(
              onTap: onClear,
              child: Icon(Icons.close, size: 14, color: color),
            ),
        ],
      ),
    );
  }
}

/// 주요 검색 항목을 체크·해제하고 순서를 바꾸는 편집 시트.
///
/// 체크한 항목은 주요 검색에, 해제한 항목은 조건 더 보기에 둔다. 저장하면
/// [SearchFilterLayoutStore] 가 SharedPreferences 에 기록하고 열린 시트에 바로 반영한다.
class _SearchFilterLayoutEditor extends StatefulWidget {
  const _SearchFilterLayoutEditor({required this.initial});

  final SearchFilterLayout initial;

  @override
  State<_SearchFilterLayoutEditor> createState() =>
      _SearchFilterLayoutEditorState();
}

class _SearchFilterLayoutEditorState extends State<_SearchFilterLayoutEditor> {
  late List<SearchFilterSlot> _primary;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _primary = List<SearchFilterSlot>.of(widget.initial.primary);
  }

  void _toggle(SearchFilterSlot slot, bool checked) {
    if (checked) {
      if (_primary.contains(slot)) return;
      setState(() {
        _primary.add(slot);
        _notice = null;
      });
      return;
    }
    if (_primary.length <= 1) {
      setState(() => _notice = '주요 검색 항목은 1개 이상 남겨 주세요.');
      return;
    }
    setState(() {
      _primary.remove(slot);
      _notice = null;
    });
  }

  void _move(int index, int delta) {
    final target = index + delta;
    if (target < 0 || target >= _primary.length) return;
    setState(() {
      final slot = _primary.removeAt(index);
      _primary.insert(target, slot);
    });
  }

  void _resetDefaults() {
    setState(() {
      _primary = List<SearchFilterSlot>.of(defaultPrimarySlots);
      _notice = null;
    });
  }

  void _save() {
    Navigator.pop(context, SearchFilterLayout.fromPrimary(_primary));
  }

  @override
  Widget build(BuildContext context) {
    final remaining = <SearchFilterSlot>[
      for (final slot in SearchFilterSlot.values)
        if (!_primary.contains(slot)) slot,
    ];
    final ordered = <SearchFilterSlot>[..._primary, ...remaining];
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.8,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '주요 검색 편집',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 6),
              Text(
                '체크한 항목은 주요 검색에 바로 보이고, 체크를 풀면 조건 더 보기에 들어가요. '
                '위아래 버튼으로 순서도 바꿀 수 있어요.',
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.45,
                  color: context.sr.textSecondary,
                ),
              ),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _notice!,
                    key: const ValueKey('search-filter-layout-notice'),
                    style: TextStyle(fontSize: 12.5, color: scheme.error),
                  ),
                ),
              const SizedBox(height: 8),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: ordered.length,
                  itemBuilder: (context, index) {
                    final slot = ordered[index];
                    final primaryIndex = _primary.indexOf(slot);
                    final checked = primaryIndex >= 0;
                    return Row(
                      children: [
                        Checkbox(
                          key: ValueKey(
                            'search-filter-layout-check-${slot.name}',
                          ),
                          value: checked,
                          onChanged: (value) => _toggle(slot, value ?? false),
                        ),
                        Expanded(
                          child: Text(
                            slot.label,
                            style: const TextStyle(fontSize: 14),
                          ),
                        ),
                        if (checked)
                          IconButton(
                            key: ValueKey(
                              'search-filter-layout-up-${slot.name}',
                            ),
                            tooltip: '위로 이동',
                            icon: const Icon(Icons.keyboard_arrow_up),
                            onPressed: primaryIndex > 0
                                ? () => _move(primaryIndex, -1)
                                : null,
                          ),
                        if (checked)
                          IconButton(
                            key: ValueKey(
                              'search-filter-layout-down-${slot.name}',
                            ),
                            tooltip: '아래로 이동',
                            icon: const Icon(Icons.keyboard_arrow_down),
                            onPressed: primaryIndex < _primary.length - 1
                                ? () => _move(primaryIndex, 1)
                                : null,
                          ),
                      ],
                    );
                  },
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _resetDefaults,
                      child: const Text('기본 구성으로'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton(
                      onPressed: _save,
                      child: const Text('저장'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
