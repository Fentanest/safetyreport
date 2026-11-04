import 'dart:async';

import 'package:flutter/material.dart';
import '../utils/report_display_text.dart';
import 'package:provider/provider.dart';

import '../models/app_mode.dart';
import '../models/duplicate_group.dart';
import '../providers/report_provider.dart';
import '../services/api_service.dart';
import '../services/repositories/duplicate_repository.dart';
import '../theme/sr_colors.dart';
import '../widgets/dispose_on_unmount.dart';
import '../widgets/duplicate_group_detail_sheet.dart';
import '../widgets/report_detail_sheet.dart';
import '../widgets/sr_empty_state.dart';
import '../widgets/status_badge.dart';
import '../utils/format.dart';
import '../theme/sr_tokens.dart';
import '../widgets/sr_snack_bar.dart';

class DuplicateManagementPanel extends StatefulWidget {
  const DuplicateManagementPanel({super.key});

  @override
  State<DuplicateManagementPanel> createState() =>
      _DuplicateManagementPanelState();
}

class _DuplicateManagementPanelState extends State<DuplicateManagementPanel>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  bool _loading = true;
  String? _error;
  String? _infoMessage;
  String _statusFilter = '';
  List<DuplicateGroup> _groups = const [];
  Map<String, int> _statusCounts = {};
  int _page = 0;
  int _request = 0;
  bool _paged = false;

  /// 마지막으로 본 (datasetEpoch, dataRevision). 바뀌면 다시 읽는다 — 동기화가 끝난 뒤 당겨서 새로고침하지 않아도
  /// 반영되게(2026-10-26 사용자 보고). 숨은 탭이면 표시만 해 두고 다시 보일 때 읽는다(LocalPagedReportList 와 같음).
  (int, int)? _seenData;
  bool _stale = false;
  bool _datasetChanged = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  /// build 에서 부른다(context.select 는 build 안에서만 쓸 수 있다).
  void _watchData(BuildContext context) {
    final next = context.select<ReportProvider, (int, int)>(
      (p) => (p.datasetEpoch, p.dataRevision),
    );
    final seen = _seenData;
    if (seen != null && seen != next) {
      _stale = true;
      if (seen.$1 != next.$1) _datasetChanged = true;
    }
    _seenData = next;
    if (!_stale || !TickerMode.valuesOf(context).enabled) return;
    final datasetChanged = _datasetChanged;
    _stale = false;
    _datasetChanged = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 계정·자료가 바뀌면 처음부터, 같은 자료의 갱신이면 보던 페이지를 그대로 둔 채 조용히 다시 읽는다.
      if (datasetChanged) {
        _load();
      } else {
        _load(page: _page, silent: true);
      }
    });
  }

  /// [silent] 면 로딩 표시로 목록을 바꾸지 않는다(보던 위치 유지).
  Future<void> _load({int page = 0, bool silent = false}) async {
    final request = ++_request;
    setState(() {
      if (!silent) _loading = true;
      _error = null;
      _infoMessage = null;
    });
    final provider = context.read<ReportProvider>();
    final epoch = provider.datasetEpoch;
    try {
      final repo = DuplicateRepository.fromProvider(provider);
      final paged = provider.appMode == AppMode.standalone;
      final groups = await repo.getGroups(
        status: paged ? _statusFilter : null,
        page: page,
      );
      final counts = paged ? await repo.getStatusCounts() : <String, int>{};
      if (!mounted || request != _request || epoch != provider.datasetEpoch) {
        return;
      }
      // 다시 읽는 사이 그룹이 줄어 보던 페이지가 비면 첫 페이지로 돌아간다.
      if (silent && paged && groups.isEmpty && page > 0) {
        unawaited(_load(silent: true));
        return;
      }
      setState(() {
        _groups = groups;
        _statusCounts = counts;
        _page = page;
        _paged = paged;
        if (provider.appMode == AppMode.server && groups.isEmpty) {
          _infoMessage = '현재 표시할 중복 신고 그룹이 없습니다.';
        }
        _loading = false;
      });
    } on ApiFeatureUnavailableException catch (e) {
      if (!mounted || request != _request || epoch != provider.datasetEpoch) {
        return;
      }
      setState(() {
        _groups = const [];
        _infoMessage = e.message;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || request != _request || epoch != provider.datasetEpoch) {
        return;
      }
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  List<DuplicateGroup> get _filteredGroups {
    if (_paged || _statusFilter.isEmpty) return _groups;
    return _groups.where((group) => group.status == _statusFilter).toList();
  }

  int _countByStatus(String? status) {
    if (_paged) {
      if (status == null || status.isEmpty) {
        return _statusCounts.values.fold(0, (a, b) => a + b);
      }
      return _statusCounts[status] ?? 0;
    }
    if (status == null || status.isEmpty) return _groups.length;
    return _groups.where((group) => group.status == status).length;
  }

  void _filter(String value) {
    setState(() => _statusFilter = value);
    if (_paged) _load();
  }

  Future<void> _saveGroup(
    DuplicateGroup group, {
    required String duplicateStatus,
    required String representativeMode,
    required String representativeId,
    required String note,
    required int expectedEpoch,
  }) async {
    final provider = context.read<ReportProvider>();
    if (provider.datasetEpoch != expectedEpoch) {
      throw StateError('자료/계정이 바뀌었습니다. 중복 신고 화면을 다시 열어 주세요.');
    }
    final repo = DuplicateRepository.fromProvider(provider);
    await repo.updateGroup(
      group.groupId,
      duplicateStatus: duplicateStatus,
      representativeMode: representativeMode,
      representativeId: representativeId,
      note: note,
    );
    if (provider.datasetEpoch != expectedEpoch) return;
    await provider.refreshAll();
    await _load();
  }

  Future<void> _openEditor(DuplicateGroup group) async {
    final noteCtrl = TextEditingController(text: group.note);
    var duplicateStatus = group.status;
    var representativeMode = group.representativeMode;
    var representativeId = group.representativeId.isNotEmpty
        ? group.representativeId
        : (group.representative?.reportId ?? '');
    var saving = false;
    String? saveError;
    final provider = context.read<ReportProvider>();
    final epoch = provider.datasetEpoch;
    var candidates = group.members;
    var candidatePage = 0;
    var candidateLoading = false;
    String? candidateError;
    final repo = DuplicateRepository.fromProvider(
      context.read<ReportProvider>(),
    );
    final paged = context.read<ReportProvider>().appMode == AppMode.standalone;

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      // 전체 높이까지 끌어올려도 상태 표시줄 아래에서 멈춘다(SQ-U07).
      useSafeArea: true,
      // 시트가 완전히 닫힌 뒤 메모 컨트롤러를 해제한다(SQ-B14).
      builder: (sheetCtx) => DisposeOnUnmount(
        onDispose: noteCtrl.dispose,
        child: StatefulBuilder(
          builder: (sheetCtx, setSheetState) => DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.82,
            minChildSize: 0.5,
            maxChildSize: 0.95,
            builder: (_, controller) => ListView(
              controller: controller,
              // 손잡이는 테마(showDragHandle)가 그린다(SQ-U07).
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.content_copy,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        group.representative?.report.name.isNotEmpty == true
                            ? reportDisplayText(
                                group.representative!.report.name,
                              )
                            : '중복 신고 그룹',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () =>
                          showDuplicateGroupDetailSheet(sheetCtx, group),
                      child: const Text('상세 보기'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: duplicateStatus,
                  decoration: const InputDecoration(
                    labelText: '중복 상태',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: DuplicateStatuses.reviewRequired,
                      child: Text('검토 필요'),
                    ),
                    DropdownMenuItem(
                      value: DuplicateStatuses.confirmedDuplicate,
                      child: Text('중복 확정'),
                    ),
                    DropdownMenuItem(
                      value: DuplicateStatuses.notDuplicate,
                      child: Text('중복 아님'),
                    ),
                  ],
                  onChanged: (value) {
                    if (value == null) return;
                    setSheetState(() => duplicateStatus = value);
                  },
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: representativeMode,
                  decoration: const InputDecoration(
                    labelText: '대표건 선정',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: RepresentativeModes.auto,
                      child: Text('자동 선정'),
                    ),
                    DropdownMenuItem(
                      value: RepresentativeModes.manual,
                      child: Text('수동 고정'),
                    ),
                  ],
                  onChanged: (value) {
                    if (value == null) return;
                    setSheetState(() => representativeMode = value);
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: noteCtrl,
                  decoration: const InputDecoration(
                    labelText: '비고',
                    border: OutlineInputBorder(),
                  ),
                  maxLines: 2,
                ),
                const SizedBox(height: 16),
                const Text(
                  '대표 후보',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                RadioGroup<String>(
                  groupValue: representativeId,
                  onChanged: (value) {
                    if (value == null) return;
                    setSheetState(() {
                      representativeId = value;
                      representativeMode = RepresentativeModes.manual;
                    });
                  },
                  child: Column(
                    children: [
                      for (final member in candidates)
                        Card(
                          margin: const EdgeInsets.only(bottom: 8),
                          child: RadioListTile<String>(
                            value: member.reportId,
                            title: Text(
                              member.report.reportNumber.isNotEmpty
                                  ? member.report.reportNumber
                                  : member.reportId,
                            ),
                            subtitle: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (member.report.name.isNotEmpty)
                                  Text(
                                    reportTitlePreview(member.report.name),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                Text(
                                  '${member.entryValue.isNotEmpty ? member.entryValue : member.category} · ${member.report.statusWithFine}',
                                ),
                                if (member.report.agency.isNotEmpty)
                                  Text(
                                    member.report.agency,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                              ],
                            ),
                            secondary: IconButton(
                              icon: const Icon(Icons.open_in_new),
                              tooltip: '상세 보기',
                              onPressed: () =>
                                  showReportDetailSheet(context, member.report),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (paged && group.memberCount > 50) ...[
                  Text(
                    '대표 후보 ${candidatePage * 50 + 1}–${candidatePage * 50 + candidates.length} / 전체 ${formatCount(group.memberCount)} · 선택 $representativeId',
                  ),
                  if (candidateError != null)
                    Text(
                      candidateError!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      for (final step in [-1, 1])
                        TextButton(
                          onPressed:
                              candidateLoading ||
                                  saving ||
                                  candidatePage + step < 0 ||
                                  (candidatePage + step) * 50 >=
                                      group.memberCount
                              ? null
                              : () async {
                                  setSheetState(() {
                                    candidateLoading = true;
                                    candidateError = null;
                                  });
                                  try {
                                    if (provider.datasetEpoch != epoch) {
                                      throw StateError(
                                        '자료/계정이 바뀌었습니다. 화면을 다시 열어 주세요.',
                                      );
                                    }
                                    final rows = await repo.getMembers(
                                      group.groupId,
                                      page: candidatePage + step,
                                    );
                                    if (sheetCtx.mounted &&
                                        provider.datasetEpoch == epoch) {
                                      setSheetState(() {
                                        candidates = rows;
                                        candidatePage += step;
                                      });
                                    }
                                  } catch (e) {
                                    if (sheetCtx.mounted) {
                                      setSheetState(
                                        () => candidateError = '$e',
                                      );
                                    }
                                  } finally {
                                    if (sheetCtx.mounted) {
                                      setSheetState(
                                        () => candidateLoading = false,
                                      );
                                    }
                                  }
                                },
                          child: Text(step < 0 ? '이전 후보' : '다음 후보'),
                        ),
                    ],
                  ),
                ],
                if (saveError != null)
                  Text(
                    saveError!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: saving || candidateLoading
                      ? null
                      : () async {
                          setSheetState(() {
                            saving = true;
                            saveError = null;
                          });
                          try {
                            await _saveGroup(
                              group,
                              duplicateStatus: duplicateStatus,
                              representativeMode: representativeMode,
                              representativeId: representativeId,
                              note: noteCtrl.text.trim(),
                              expectedEpoch: epoch,
                            );
                            if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                          } catch (e) {
                            if (!sheetCtx.mounted) return;
                            showSrSnack(
                              sheetCtx,
                              '저장 실패: $e',
                              kind: SrSnackKind.error,
                            );
                          } finally {
                            if (sheetCtx.mounted) {
                              setSheetState(() => saving = false);
                            }
                          }
                        },
                  icon: saving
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
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    _watchData(context);
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      // 공용 오류 상태(SQ-U21).
      return SrEmptyState.error(
        title: '중복 신고를 불러오지 못했습니다',
        detail: _error,
        onRetry: _load,
      );
    }

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
        children: [
          const Text(
            '중복 신고',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: _StatusCard(
                  label: '전체',
                  count: _countByStatus(null),
                  selected: _statusFilter.isEmpty,
                  onTap: () => _filter(''),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _StatusCard(
                  label: '검토 필요',
                  count: _countByStatus(DuplicateStatuses.reviewRequired),
                  selected: _statusFilter == DuplicateStatuses.reviewRequired,
                  onTap: () => _filter(DuplicateStatuses.reviewRequired),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: _StatusCard(
                  label: '중복 확정',
                  count: _countByStatus(DuplicateStatuses.confirmedDuplicate),
                  selected:
                      _statusFilter == DuplicateStatuses.confirmedDuplicate,
                  onTap: () => _filter(DuplicateStatuses.confirmedDuplicate),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _StatusCard(
                  label: '중복 아님',
                  count: _countByStatus(DuplicateStatuses.notDuplicate),
                  selected: _statusFilter == DuplicateStatuses.notDuplicate,
                  onTap: () => _filter(DuplicateStatuses.notDuplicate),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (_filteredGroups.isEmpty)
            SrEmptyState(
              icon: Icons.content_copy_outlined,
              title: _infoMessage ?? '현재 조건에 맞는 중복 신고 그룹이 없습니다.',
              scrollable: false,
            )
          else
            ..._filteredGroups.map(
              (group) => _DuplicateGroupCard(
                group: group,
                onTap: () => _openEditor(group),
              ),
            ),
          if (_paged && _countByStatus(_statusFilter) > 50)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                TextButton(
                  onPressed: _page > 0 ? () => _load(page: _page - 1) : null,
                  child: const Text('이전 그룹'),
                ),
                Text(
                  '${_page + 1} / ${(_countByStatus(_statusFilter) + 49) ~/ 50}',
                ),
                TextButton(
                  onPressed: (_page + 1) * 50 < _countByStatus(_statusFilter)
                      ? () => _load(page: _page + 1)
                      : null,
                  child: const Text('다음 그룹'),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;

  const _StatusCard({
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      color: selected ? Theme.of(context).colorScheme.primaryContainer : null,
      child: InkWell(
        borderRadius: BorderRadius.circular(SrRadius.lg),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: TextStyle(fontSize: 12, color: context.sr.textSecondary),
              ),
              const SizedBox(height: 8),
              Text(
                formatCount(count),
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DuplicateGroupCard extends StatelessWidget {
  final DuplicateGroup group;
  final VoidCallback onTap;

  const _DuplicateGroupCard({required this.group, required this.onTap});

  Color _statusColor(BuildContext context, String value) {
    switch (value) {
      case DuplicateStatuses.confirmedDuplicate:
        return context.semantic(SrTone.success);
      case DuplicateStatuses.notDuplicate:
        return context.semantic(SrTone.neutral);
      default:
        return context.semantic(SrTone.warning);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rep = group.representative;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        title: Text(
          rep?.report.name.isNotEmpty == true
              ? reportTitlePreview(rep!.report.name)
              : (rep?.report.reportNumber ?? '중복 신고 그룹'),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (rep != null)
                Text(
                  '대표 신고번호 ${rep.report.reportNumber} · ${rep.report.statusWithFine}',
                  style: const TextStyle(fontSize: 12),
                ),
              Text(
                '묶인 신고 ${formatCount(group.memberCount)} · ${group.representativeModeLabel}',
                style: const TextStyle(fontSize: 12),
              ),
              if (rep?.report.agency.isNotEmpty == true)
                Text(
                  rep!.report.agency,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12),
                ),
            ],
          ),
        ),
        trailing: StatusBadge(
          label: group.statusLabel,
          color: _statusColor(context, group.status),
        ),
        onTap: onTap,
      ),
    );
  }
}
