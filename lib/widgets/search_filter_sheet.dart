import '../services/law_values.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
}) => showModalBottomSheet<void>(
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
  }

  /// 기본으로 접혀 있는 칸(주요 4칸: 차량번호·신고번호·처리상태·처리기관 밖) 중 값이 있는 것이 있는지.
  bool get _hasHiddenValue {
    final rating = widget.ratingManagementMode;
    return [
          _idCtrl,
          _managerCtrl,
          _fineCtrl,
          _nameCtrl,
          _locationCtrl,
          _reportContentCtrl,
          _processContentCtrl,
          _supplementCountCtrl,
          _occurTimeStartCtrl,
          _occurTimeEndCtrl,
          if (!rating) _ratingCauseCtrl,
        ].any((c) => c.text.trim().isNotEmpty) ||
        (!rating && _selectedRatings.isNotEmpty) ||
        (!rating && _pollStatus.isNotEmpty) ||
        _selectedLaw.isNotEmpty ||
        _excludePolice ||
        _onlyPolice ||
        [
          _reportDateStart,
          _reportDateEnd,
          _occurDateStart,
          _occurDateEnd,
          _responseDateStart,
          _responseDateEnd,
        ].any((v) => v.isNotEmpty);
  }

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

              // 자주 쓰는 4칸만 펼쳐 두고 나머지는 "조건 더 보기"에 접는다(SQ-U27).
              _sectionLabel(context, '주요 검색'),
              _input(_carCtrl, '차량번호', Icons.directions_car_outlined),
              const SizedBox(height: 8),
              _input(_numCtrl, '신고번호', Icons.tag),
              const SizedBox(height: 8),
              _multiSelectDropdown(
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
              ),
              const SizedBox(height: 8),
              _input(_agencyCtrl, '처리기관', Icons.business_outlined),
              const SizedBox(height: 4),
              _moreToggle(context),
              if (_moreExpanded) ...[
                const SizedBox(height: 8),
                // PC main 통계표의 공통 열 순서: 기관 → 담당자 → 과태료 → 처분 → 별점.
                _sectionLabel(context, '추가 조건'),
                // 신고번호(#)와 구분되는 아이콘(SQ-U27).
                _input(_idCtrl, 'ID', Icons.fingerprint),
                const SizedBox(height: 8),
                _input(_managerCtrl, '담당자', Icons.person_outline),
                const SizedBox(height: 8),
                _input(_fineCtrl, '과태료/범칙금', Icons.monetization_on_outlined),
                if (!widget.ratingManagementMode) ...[
                  const SizedBox(height: 8),
                  _multiSelectDropdown(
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
                        _toggleSelection(
                          _selectedRatings,
                          value,
                          _ratingOptions,
                        );
                      });
                      _selectionSubmitFocusNode.requestFocus();
                    },
                    onClear: () {
                      setState(() => _selectedRatings.clear());
                      _selectionSubmitFocusNode.requestFocus();
                    },
                  ),
                ],

                const SizedBox(height: 8),
                _input(
                  _nameCtrl,
                  '신고명',
                  Icons.description_outlined,
                  preserveNewlines: true,
                ),
                const SizedBox(height: 8),
                _singleSelectDropdown(
                  context: context,
                  label: '위반법규',
                  icon: Icons.gavel_outlined,
                  options: lawOptions,
                  currentValue: _selectedLaw,
                  onChanged: (value) {
                    setState(() => _selectedLaw = value);
                    _selectionSubmitFocusNode.requestFocus();
                  },
                ),
                const SizedBox(height: 8),
                _input(_locationCtrl, '위반장소', Icons.location_on_outlined),
                const SizedBox(height: 8),
                _input(
                  _reportContentCtrl,
                  '신고내용',
                  Icons.article_outlined,
                  preserveNewlines: true,
                ),
                const SizedBox(height: 8),
                _input(
                  _processContentCtrl,
                  '처리내용',
                  Icons.task_alt_outlined,
                  preserveNewlines: true,
                ),
                const SizedBox(height: 8),
                _input(
                  _supplementCountCtrl,
                  '보완횟수',
                  Icons.history_edu_outlined,
                ),
                if (!widget.ratingManagementMode) ...[
                  const SizedBox(height: 8),
                  _singleSelectDropdown(
                    context: context,
                    label: '만족도 조사 여부',
                    icon: Icons.poll_outlined,
                    options: _pollStatusOptions,
                    currentValue: _pollStatus,
                    onChanged: (v) {
                      setState(() => _pollStatus = v);
                      _selectionSubmitFocusNode.requestFocus();
                    },
                  ),
                  const SizedBox(height: 8),
                  _input(
                    _ratingCauseCtrl,
                    '별점사유',
                    Icons.comment_outlined,
                    preserveNewlines: true,
                  ),
                ],
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: _toggleChip(
                        context,
                        '경찰기관 제외',
                        _excludePolice,
                        () {
                          setState(() {
                            _excludePolice = !_excludePolice;
                            if (_excludePolice) _onlyPolice = false;
                          });
                          _selectionSubmitFocusNode.requestFocus();
                        },
                      ),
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
                ),

                const SizedBox(height: 16),

                // ── 날짜/시각 범위 ───────────────────────────
                _sectionLabel(context, '날짜 / 시각 범위'),
                _dateRange(
                  context,
                  '신고일',
                  _reportDateStart,
                  _reportDateEnd,
                  Theme.of(context).colorScheme.primary,
                  (d) => setState(() => _reportDateStart = d),
                  (d) => setState(() => _reportDateEnd = d),
                ),
                const SizedBox(height: 8),
                _dateRange(
                  context,
                  '발생일',
                  _occurDateStart,
                  _occurDateEnd,
                  Theme.of(context).colorScheme.secondary,
                  (d) => setState(() => _occurDateStart = d),
                  (d) => setState(() => _occurDateEnd = d),
                ),
                const SizedBox(height: 8),
                _dateRange(
                  context,
                  '답변일',
                  _responseDateStart,
                  _responseDateEnd,
                  Theme.of(context).colorScheme.tertiary,
                  (d) => setState(() => _responseDateStart = d),
                  (d) => setState(() => _responseDateEnd = d),
                ),
                const SizedBox(height: 8),
                // 발생시각
                Row(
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
                ),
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
