import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/editor_schema.dart';
import '../models/report.dart';
import '../providers/report_provider.dart';
import '../server_palette.dart';
import '../services/api_service.dart';
import '../services/repositories/editor_repository.dart';
import '../theme/sr_colors.dart';
import '../widgets/search_filter_sheet.dart';
import '../widgets/local_paged_report_list.dart';
import '../widgets/sr_app_bar_actions.dart';
import '../widgets/status_badge.dart';
import '../theme/sr_tokens.dart';
import '../widgets/sr_snack_bar.dart';
import '../utils/report_display_text.dart';

/// 데이터 수정 탭의 상세 검색(신고내역과 같은 공용 조건). 신고관리 앱바의 검색/필터 아이콘이 부른다(SQ-U16).
void openDataEditorFilterSheet(BuildContext context) {
  showSearchFilterSheet(context, provider: context.read<ReportProvider>());
}

class DataEditorPanel extends StatefulWidget {
  const DataEditorPanel({super.key});

  @override
  State<DataEditorPanel> createState() => _DataEditorPanelState();
}

class _DataEditorPanelState extends State<DataEditorPanel> {
  // 2026-10-11 사용자 지시로 '기타' 를 안전신고·생활불편·기타로 세분화(5분류).
  static const _categories = <String>[
    'traffic',
    'parking',
    'safety',
    'living',
    'other',
  ];
  String _selectedCategory = _categories.first;

  String _categoryLabel(String category) {
    switch (category) {
      case 'parking':
        return '주정차';
      case 'safety':
        return '안전신고';
      case 'living':
        return '생활불편';
      case 'other':
        return '기타';
      default:
        return '교통위반';
    }
  }

  Future<void> _openEditor(Report report) async {
    final provider = context.read<ReportProvider>();
    final epoch = provider.datasetEpoch;
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _EditableRecordSheet(
        report: report,
        category: report.category.isEmpty ? _selectedCategory : report.category,
      ),
    );
    if (saved != true || !mounted || epoch != provider.datasetEpoch) return;
    await provider.refreshAll();
    if (!mounted) return;
    showSrSnack(context, '수정 내용이 저장되었습니다.');
  }

  @override
  Widget build(BuildContext context) {
    // 검색 조건만 구독한다(SQ-P07). 목록은 LocalPagedReportList 가 자료 변경을 따로 본다.
    context.select<ReportProvider, ReportFilter>((p) => p.filter);
    final provider = context.read<ReportProvider>();
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '데이터 수정',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '신고번호 역순으로 정렬되며, 상단 검색/필터로 신고내역과 같은 상세검색을 쓸 수 있습니다.',
                      style: TextStyle(
                        fontSize: 12,
                        color: context.sr.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        ActiveFilterChipBar(
          conditions: provider.filter.activeConditions,
          onRemove: (field) {
            final p = context.read<ReportProvider>();
            p.setFilter(p.filter.without(field));
          },
          onClear: () => context.read<ReportProvider>().clearFilter(),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final category in _categories)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(_categoryLabel(category)),
                    selected: _selectedCategory == category,
                    onSelected: (_) =>
                        setState(() => _selectedCategory = category),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: LocalPagedReportList(
            category: _selectedCategory,
            filter: provider.filter,
            itemBuilder: (context, report) => _EditableReportCard(
              report: report,
              categoryLabel: _categoryLabel(_selectedCategory),
              onTap: report.id.isEmpty ? null : () => _openEditor(report),
            ),
          ),
        ),
      ],
    );
  }
}

class _EditableReportCard extends StatelessWidget {
  final Report report;
  final String categoryLabel;
  final VoidCallback? onTap;

  const _EditableReportCard({
    required this.report,
    required this.categoryLabel,
    required this.onTap,
  });

  Color _statusColor(String status) {
    return serverStatusColor(status);
  }

  @override
  Widget build(BuildContext context) {
    final statusColor = _statusColor(report.status);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(SrRadius.lg),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      report.name.isEmpty
                          ? '(제목 없음)'
                          : reportTitlePreview(report.name),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  StatusBadge(
                    label: report.status.isEmpty ? '처리상태 없음' : report.status,
                    color: statusColor,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  _InfoPill(label: categoryLabel),
                  _InfoPill(label: '신고번호 ${report.reportNumber}'),
                  _InfoPill(label: 'ID ${report.id}'),
                  if (report.date.isNotEmpty)
                    _InfoPill(label: '신고일 ${report.date}'),
                ],
              ),
              const SizedBox(height: 8),
              if (report.carNumber.isNotEmpty)
                Text(
                  '차량번호: ${report.carNumber}',
                  style: const TextStyle(fontSize: 12),
                ),
              if (report.agency.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '처리기관: ${report.agency}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: context.sr.textPrimary,
                    ),
                  ),
                ),
              if (report.manager.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '담당자: ${report.manager}',
                    style: TextStyle(
                      fontSize: 12,
                      color: context.sr.textPrimary,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InfoPill extends StatelessWidget {
  final String label;

  const _InfoPill({required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(SrRadius.pill),
      ),
      child: Text(label, style: const TextStyle(fontSize: SrFontSize.caption)),
    );
  }
}

/// 수정 시트의 실제 입력칸. 본문·첨부·법규는 화면뿐 아니라 키보드도 여러
/// 줄 입력으로 설정해 완료 키가 줄바꿈을 대신하지 않게 한다.
class ReportEditorTextField extends StatelessWidget {
  final String field;
  final TextEditingController controller;
  final bool readOnly;
  final InputDecoration decoration;

  const ReportEditorTextField({
    super.key,
    required this.field,
    required this.controller,
    required this.decoration,
    this.readOnly = false,
  });

  static const _multilineFields = <String>{
    '신고내용',
    '처리내용',
    '첨부사진',
    '첨부파일',
    '위반법규',
  };

  @override
  Widget build(BuildContext context) {
    final isMultiline = _multilineFields.contains(field);
    return TextField(
      key: ValueKey('editor-input-$field'),
      controller: controller,
      readOnly: readOnly,
      minLines: isMultiline ? 3 : 1,
      maxLines: isMultiline ? 5 : 1,
      keyboardType: isMultiline
          ? TextInputType.multiline
          : field == '발생시각'
          ? TextInputType.datetime
          : TextInputType.text,
      textInputAction: isMultiline ? TextInputAction.newline : null,
      decoration: decoration,
    );
  }
}

class _EditableRecordSheet extends StatefulWidget {
  final Report report;
  final String category;

  const _EditableRecordSheet({required this.report, required this.category});

  @override
  State<_EditableRecordSheet> createState() => _EditableRecordSheetState();
}

class _EditableRecordSheetState extends State<_EditableRecordSheet> {
  final Map<String, TextEditingController> _controllers = {};
  late final EditorRepository _repository;
  EditorSchema _schema = EditorSchema.fallback();
  Map<String, dynamic>? _record;
  Map<String, String?> _siteValues = const {};
  bool _loading = true;
  bool _saving = false;
  String? _error;

  static const _statusOptions = <String>[
    '',
    '처리중',
    '보완요청',
    '수용',
    '일부수용',
    '불수용',
    '기타',
    '답변완료',
    '취하',
    '이송',
  ];
  late final ReportProvider _provider;
  late final int _datasetEpoch;

  void _checkDataset() {
    if (_provider.datasetEpoch != _datasetEpoch) {
      throw StateError('계정이나 자료가 바뀌었습니다. 수정 화면을 다시 열어 주세요.');
    }
  }

  static const _finishOptions = <String>['', 'Y', 'N'];
  static const _dateFields = <String>{'답변일', '발생일자'};

  @override
  void initState() {
    super.initState();
    _provider = context.read<ReportProvider>();
    _datasetEpoch = _provider.datasetEpoch;
    _repository = EditorRepository.fromProvider(_provider);
    _load();
  }

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      _checkDataset();
      final schema = await _repository.getSchema();
      _checkDataset();
      final record = await _repository.getRecord(
        widget.category,
        widget.report.id,
      );
      if (record == null) {
        throw Exception('수정할 신고 데이터를 찾을 수 없습니다.');
      }
      final siteValues = await _repository.getSiteValuesOfEditedFields(
        widget.category,
        widget.report.id,
      );
      if (!mounted) return;
      _checkDataset();
      for (final controller in _controllers.values) {
        controller.dispose();
      }
      _controllers.clear();
      for (final field in schema.detailFields) {
        _controllers[field] = TextEditingController(
          text: record[field]?.toString() ?? '',
        );
      }
      if (!mounted) return;
      setState(() {
        _schema = schema;
        _record = record;
        _siteValues = siteValues;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e is ApiFeatureUnavailableException ? e.message : e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _pickDate(String field) async {
    final controller = _controllers[field];
    if (controller == null) return;
    final now = DateTime.now();
    final current = DateTime.tryParse(controller.text.trim()) ?? now;
    final picked = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(2020),
      lastDate: DateTime(now.year + 1),
    );
    if (picked == null) return;
    controller.text =
        '${picked.year}-${picked.month.toString().padLeft(2, '0')}-'
        '${picked.day.toString().padLeft(2, '0')}';
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      _checkDataset();
      final values = <String, dynamic>{
        for (final field in _schema.detailFields)
          field: _controllers[field]?.text.trim() ?? '',
      };
      final updated = await _repository.saveRecord(
        widget.category,
        widget.report.id,
        values,
      );
      _checkDataset();
      if (!updated) {
        throw Exception('저장 대상이 존재하지 않습니다.');
      }
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      showSrSnack(context, '저장 실패: $e', kind: SrSnackKind.error);
      setState(() => _saving = false);
    }
  }

  Widget _buildReadOnlySummary() {
    final record = _record!;
    final titleFields = _schema.titleFields;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(SrRadius.lg),
        border: Border.all(color: context.sr.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('신고 기본 정보', style: TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _InfoPill(
                label: 'ID ${record['ID']?.toString() ?? widget.report.id}',
              ),
              for (final field in titleFields)
                if ((record[field]?.toString().trim() ?? '').isNotEmpty)
                  _InfoPill(label: '$field ${record[field].toString().trim()}'),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildField(String field) {
    final controller = _controllers[field]!;
    if (field == '처리상태') {
      return _buildDropdownField(field, controller, _statusOptions);
    }
    if (field == '종결여부') {
      return _buildDropdownField(field, controller, _finishOptions);
    }

    final isDate = _dateFields.contains(field);

    return ReportEditorTextField(
      field: field,
      controller: controller,
      readOnly: isDate,
      decoration: InputDecoration(
        label: _fieldLabel(field),
        helperText:
            _originalHint(field) ??
            (field == '범칙금_과태료' ? _schema.fineInfoExample : null),
        helperMaxLines: 3,
        suffixIcon: isDate
            ? IconButton(
                icon: const Icon(Icons.calendar_today_outlined, size: 18),
                tooltip: '날짜 선택',
                onPressed: () => _pickDate(field),
              )
            : _revertButton(field),
      ),
    );
  }

  bool _isEdited(String field) => _siteValues.containsKey(field);

  /// 고친 필드는 이름 옆에 "수정됨"(다시 동기화해도 유지되는 사용자 수정값 — 결정 D-1).
  Widget _fieldLabel(String field) {
    if (!_isEdited(field)) return Text(field);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(field),
        const SizedBox(width: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.tertiaryContainer,
            borderRadius: BorderRadius.circular(SrRadius.md),
          ),
          child: Text(
            '수정됨',
            style: TextStyle(
              fontSize: SrFontSize.caption,
              fontWeight: FontWeight.w700,
              color: Theme.of(context).colorScheme.onTertiaryContainer,
            ),
          ),
        ),
      ],
    );
  }

  String? _originalHint(String field) {
    if (!_isEdited(field)) return null;
    final original = _siteValues[field];
    return '원본(안전신문고): ${original == null || original.isEmpty ? '(비어 있음)' : original}';
  }

  Widget? _revertButton(String field) {
    if (!_isEdited(field)) return null;
    return IconButton(
      tooltip: '원본으로 되돌리기 (저장하면 적용)',
      icon: const Icon(Icons.undo, size: 18),
      onPressed: () => setState(() {
        _controllers[field]?.text = _siteValues[field] ?? '';
      }),
    );
  }

  Widget _buildDropdownField(
    String field,
    TextEditingController controller,
    List<String> options,
  ) {
    final current = options.contains(controller.text) ? controller.text : '';
    return DropdownButtonFormField<String>(
      key: ValueKey('$field:$current'), // 되돌리기로 값이 바뀌면 다시 그린다
      initialValue: current,
      decoration: InputDecoration(
        label: _fieldLabel(field),
        helperText: _originalHint(field),
        helperMaxLines: 3,
        suffixIcon: _revertButton(field),
      ),
      items: options
          .map(
            (option) => DropdownMenuItem<String>(
              value: option,
              child: Text(option.isEmpty ? '(없음)' : option),
            ),
          )
          .toList(),
      onChanged: (value) {
        controller.text = value ?? '';
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 8,
          bottom: MediaQuery.of(context).viewInsets.bottom + 16,
        ),
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.9,
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.error_outline,
                        size: 48,
                        color: Theme.of(context).colorScheme.error,
                      ),
                      const SizedBox(height: 12),
                      Text(_error!, textAlign: TextAlign.center),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: _load,
                        icon: const Icon(Icons.refresh),
                        label: const Text('다시 시도'),
                      ),
                    ],
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      widget.report.reportNumber.isEmpty
                          ? '데이터 수정'
                          : '데이터 수정 · ${widget.report.reportNumber}',
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '수정할 항목을 보여 줍니다. 저장하면 바로 반영됩니다.',
                      style: TextStyle(
                        fontSize: 12,
                        color: context.sr.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Expanded(
                      child: ListView(
                        children: [
                          _buildReadOnlySummary(),
                          const SizedBox(height: 12),
                          ..._schema.detailFields.map(
                            (field) => Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: _buildField(field),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      onPressed: _saving ? null : _save,
                      icon: _saving
                          ? SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Theme.of(context).colorScheme.onPrimary,
                              ),
                            )
                          : const Icon(Icons.save_outlined),
                      label: const Text('저장'),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}
