import '../models/app_mode.dart';
import '../services/local_db_service.dart';
import '../widgets/local_paged_report_list.dart';
import 'package:flutter/material.dart';
import '../utils/report_display_text.dart';
import 'package:provider/provider.dart';
import '../models/report.dart';
import '../providers/report_provider.dart';
import '../server_palette.dart';
import '../services/repositories/watchlist_repository.dart';

import '../theme/sr_colors.dart';
import '../widgets/report_detail_sheet.dart';
import '../widgets/report_list_card.dart' show fineEstimateSuffix;
import '../services/fine_estimate.dart' as fine_estimate;
import '../widgets/sr_empty_state.dart';
import '../widgets/status_badge.dart';
import '../theme/sr_tokens.dart';
import '../widgets/sr_snack_bar.dart';

class WatchlistScreen extends StatelessWidget {
  const WatchlistScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('감시 목록')),
      body: const WatchlistPanel(),
    );
  }
}

class WatchlistPanel extends StatefulWidget {
  const WatchlistPanel({super.key});

  @override
  State<WatchlistPanel> createState() => _WatchlistPanelState();
}

class _WatchlistPanelState extends State<WatchlistPanel> {
  List<Report> _items = [];
  bool _loading = true;
  bool _clearing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    if (context.read<ReportProvider>().appMode == AppMode.standalone) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final repo = WatchlistRepository.fromProvider(
        context.read<ReportProvider>(),
      );
      final items = await repo.getReports();
      if (mounted) {
        setState(() {
          _items = items;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _remove(Report r) async {
    final provider = context.read<ReportProvider>();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('감시 목록에서 제거'),
        content: Text('${reportDisplayText(r.name)}\n\n감시 목록에서 제거하시겠습니까?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('제거'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await provider.removeFromWatchlist([r.reportNumber]);
      if (!mounted) return;
      setState(
        () => _items.removeWhere((i) => i.reportNumber == r.reportNumber),
      );
      if (mounted) {
        showSrSnack(context, '감시 목록에서 제거했습니다.');
      }
    } catch (e) {
      if (mounted) {
        showSrSnack(context, '오류: $e', kind: SrSnackKind.error);
      }
    }
  }

  Future<void> _removeAll() async {
    if (_clearing) return;
    final provider = context.read<ReportProvider>();
    final epoch = provider.datasetEpoch;
    setState(() => _clearing = true);
    try {
      final rnums = provider.appMode == AppMode.standalone
          ? await LocalDbService.getDisplayedWatchlistNumbers(
              excludeWithdraw: provider.excludeWithdraw,
              useRepresentativeRecords: provider.useRepresentativeRecords,
            )
          : _items.map((r) => r.reportNumber).toList();
      if (!mounted || rnums.isEmpty || epoch != provider.datasetEpoch) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('전체 해제'),
          content: Text('감시 목록 ${rnums.length}건을 모두 해제하시겠습니까?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('취소'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
              ),
              child: const Text('전체 해제'),
            ),
          ],
        ),
      );
      if (confirmed != true || epoch != provider.datasetEpoch) return;
      await provider.removeFromWatchlist(rnums);
      // 감시 목록이 바뀌었다 — 이 목록을 보여 주는 화면들이 다시 읽는다(SQ-P02, 통계 탭 신호가 아님).
      provider.markDataChanged();
      if (mounted) setState(() => _items.clear());
      if (mounted) {
        showSrSnack(context, '감시 목록이 모두 해제했습니다.');
      }
    } catch (e) {
      if (mounted) {
        showSrSnack(context, '오류: $e', kind: SrSnackKind.error);
      }
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (context.select<ReportProvider, AppMode>((p) => p.appMode) ==
        AppMode.standalone) {
      return Column(
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              icon: const Icon(Icons.delete_sweep, size: 18),
              label: const Text('전체 해제'),
              onPressed: _clearing ? null : _removeAll,
            ),
          ),
          Expanded(
            child: LocalPagedReportList(scope: 'watchlist', onRemove: _remove),
          ),
        ],
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '감시 목록${_items.isNotEmpty ? " (${_items.length})" : ""}',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              if (_items.isNotEmpty)
                TextButton.icon(
                  icon: const Icon(Icons.delete_sweep, size: 18),
                  label: const Text('전체 해제'),
                  onPressed: _removeAll,
                ),
            ],
          ),
        ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              // 공용 빈/오류 상태(SQ-U21).
              : _error != null
              ? SrEmptyState.error(
                  title: '감시 목록을 불러오지 못했습니다',
                  detail: _error,
                  onRetry: _load,
                )
              : _items.isEmpty
              ? RefreshIndicator(
                  onRefresh: _load,
                  child: const SrEmptyState(
                    icon: Icons.bookmark_border,
                    title: '감시 목록이 비어 있습니다.',
                    message:
                        '서버에서 감시 목록에 추가하거나\n신고리스트 다중 선택 모드에서 바로 추가할 수 있습니다.',
                  ),
                )
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView.separated(
                    padding: const EdgeInsets.symmetric(
                      vertical: 8,
                      horizontal: 12,
                    ),
                    itemCount: _items.length,
                    separatorBuilder: (_, index) => const SizedBox(height: 6),
                    itemBuilder: (context, i) => _WatchCard(
                      report: _items[i],
                      onRemove: () => _remove(_items[i]),
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

class _WatchCard extends StatelessWidget {
  final Report report;
  final VoidCallback onRemove;

  const _WatchCard({required this.report, required this.onRemove});

  Color _statusColor(String s) {
    return serverStatusColor(s);
  }

  @override
  Widget build(BuildContext context) {
    final color = _statusColor(report.status);
    return Card(
      margin: EdgeInsets.zero,
      child: InkWell(
        borderRadius: BorderRadius.circular(SrRadius.lg),
        onTap: () => showReportDetailSheet(context, report),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.bookmark,
                    size: 16,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      reportTitlePreview(report.name),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  StatusBadge(label: report.status, color: color),
                ],
              ),
              const SizedBox(height: 8),
              if (report.carNumber.isNotEmpty)
                _row(
                  context,
                  Icons.directions_car_outlined,
                  '차량번호',
                  report.carNumber,
                ),
              if (report.reportNumber.isNotEmpty)
                _row(context, Icons.tag, '신고번호', report.reportNumber),
              if (report.date.isNotEmpty)
                _row(context, Icons.calendar_today, '신고일', report.date),
              if (report.responseDate.isNotEmpty)
                _row(
                  context,
                  Icons.check_circle_outline,
                  '답변일',
                  report.responseDate,
                ),
              if (report.agency.isNotEmpty)
                _row(context, Icons.business, '처리기관', report.agency),
              if (report.fineInfo.isNotEmpty)
                _row(
                  context,
                  Icons.monetization_on_outlined,
                  '과태료/범칙금',
                  fine_estimate.fineTextForReport(report),
                  secondary: fineEstimateSuffix(report),
                ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  icon: const Icon(Icons.bookmark_remove, size: 16),
                  label: const Text('감시 해제'),
                  style: TextButton.styleFrom(
                    foregroundColor: Theme.of(context).colorScheme.error,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 32),
                  ),
                  onPressed: onRemove,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _row(
    BuildContext context,
    IconData icon,
    String label,
    String value, {
    String? secondary,
  }) {
    final hasSecondary = secondary != null && secondary.isNotEmpty;
    final valueText = hasSecondary
        ? Text.rich(
            TextSpan(
              children: [
                TextSpan(text: value),
                TextSpan(
                  text: ' $secondary',
                  style: TextStyle(
                    fontStyle: FontStyle.italic,
                    color: context.sr.textSecondary,
                  ),
                ),
              ],
            ),
            style: const TextStyle(fontSize: SrFontSize.caption),
            overflow: TextOverflow.ellipsis,
          )
        : Text(
            value,
            style: const TextStyle(fontSize: SrFontSize.caption),
            overflow: TextOverflow.ellipsis,
          );
    final row = Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Row(
        children: [
          Icon(icon, size: 12, color: context.sr.textSecondary),
          const SizedBox(width: 4),
          Text(
            '$label ',
            style: TextStyle(
              fontSize: SrFontSize.caption,
              color: context.sr.textSecondary,
            ),
          ),
          Expanded(child: valueText),
        ],
      ),
    );
    if (!hasSecondary) return row;
    return Semantics(
      label: '$label $value, 추정 금액 ${secondary.replaceFirst('추정 ', '')}',
      excludeSemantics: true,
      child: row,
    );
  }
}
