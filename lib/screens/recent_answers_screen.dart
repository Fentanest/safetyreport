import 'package:flutter/material.dart';
import '../utils/report_display_text.dart';
import 'package:provider/provider.dart';
import '../models/report.dart';
import '../models/app_mode.dart';
import '../widgets/local_paged_report_list.dart';
import '../providers/report_provider.dart';
import '../server_palette.dart';
import '../theme/sr_colors.dart';
import '../widgets/report_detail_sheet.dart';
import '../widgets/report_list_card.dart' show fineEstimateSuffix;
import '../services/fine_estimate.dart' as fine_estimate;
import '../widgets/sr_empty_state.dart';
import '../widgets/sr_page_padding.dart';
import '../widgets/status_badge.dart';
import '../theme/sr_tokens.dart';

/// 대시보드의 "최근 답변 완료 (3일)" 더보기 화면.
/// Standalone은 정확한 로컬 페이지, Client는 서버가 제공한 미리보기다.
class RecentAnswersScreen extends StatefulWidget {
  const RecentAnswersScreen({super.key});

  @override
  State<RecentAnswersScreen> createState() => _RecentAnswersScreenState();
}

class _RecentAnswersScreenState extends State<RecentAnswersScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final provider = context.read<ReportProvider>();
      if (provider.appMode == AppMode.server) {
        await provider.refreshSummaryAndRecentAnswers();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ReportProvider>();
    if (provider.appMode == AppMode.standalone) {
      return Scaffold(
        appBar: AppBar(title: const Text('최근 답변 완료 (3일)')),
        body: LocalPagedReportList(
          scope: 'recent',
          itemBuilder: (_, report) => _RecentCard(report: report),
        ),
      );
    }
    final items = provider.recentAnswerReports;

    return Scaffold(
      appBar: AppBar(title: Text('최근 답변 완료 (3일) · 미리보기')),
      // 빈 미리보기와 조회 오류를 구분하고, 오류에는 "다시 시도"를 단다.
      body: items.isEmpty
          ? RefreshIndicator(
              onRefresh: provider.refreshSummaryAndRecentAnswers,
              child: provider.errorMessage != null
                  ? SrEmptyState.error(
                      title: '최근 답변을 불러오지 못했습니다',
                      message: '서버 연결을 확인한 뒤 다시 시도하세요.',
                      detail: provider.errorMessage,
                      onRetry: provider.refreshSummaryAndRecentAnswers,
                    )
                  : const SrEmptyState(
                      icon: Icons.notifications_off_outlined,
                      title: '최근 답변 미리보기가 없습니다',
                      message: '최근 3일 안에 답변이 완료된 신고가 여기에 보입니다.',
                    ),
            )
          : RefreshIndicator(
              onRefresh: provider.refreshSummaryAndRecentAnswers,
              child: ListView.separated(
                padding: srPagePadding(
                  context,
                  const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
                ),
                itemCount: items.length,
                separatorBuilder: (_, _) => const SizedBox(height: 6),
                itemBuilder: (context, i) => _RecentCard(report: items[i]),
              ),
            ),
    );
  }
}

class _RecentCard extends StatelessWidget {
  final Report report;
  const _RecentCard({required this.report});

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
              if (report.manager.isNotEmpty)
                _row(context, Icons.person_outline, '담당자', report.manager),
              if (report.fineInfo.isNotEmpty)
                _row(
                  context,
                  Icons.monetization_on_outlined,
                  '과태료/범칙금',
                  fine_estimate.fineTextForReport(report),
                  secondary: fineEstimateSuffix(report),
                ),
              if (report.carNumber.isNotEmpty)
                _row(
                  context,
                  Icons.directions_car_outlined,
                  '차량번호',
                  report.carNumber,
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
