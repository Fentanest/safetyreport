import '../community/gate/community_gate.dart';
import '../community/gate/personal_access.dart';
import '../community/update_requirement.dart';
import '../community/client_notice.dart';
import '../community/sharing/sharing_assembly.dart' show collectionCaptureJudge;
import 'rating_dialog.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../models/rating_batch_result.dart';
import '../providers/report_provider.dart';
import '../providers/notification_history_provider.dart';
import '../models/report.dart';
import '../services/rating_service.dart';
import '../services/standalone_auto_sync_service.dart';
import '../services/standalone_pending_queue_store.dart';
import '../services/sync_engine.dart';

import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';
import 'sr_snack_bar.dart';

const _permChannel = MethodChannel('com.fentanest.mysafetyreport/permissions');

/// 신고 카드 선택 모드에서 하단에 표시되는 액션 바
class SelectionActionBar extends StatefulWidget {
  final List<Report> selectedReports;
  final VoidCallback onCancel;
  final VoidCallback? onActionDone;

  const SelectionActionBar({
    super.key,
    required this.selectedReports,
    required this.onCancel,
    this.onActionDone,
  });

  @override
  State<SelectionActionBar> createState() => _SelectionActionBarState();
}

class _SelectionActionBarState extends State<SelectionActionBar> {
  bool _busy = false;

  List<Report> get reports => widget.selectedReports;
  int get count => reports.length;

  Future<void> _copyNumbers() async {
    final text = reports.map((r) => r.reportNumber).join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _snack('신고번호 $count건 복사됨', icon: Icons.copy);
  }

  /// 개인 접근이 막힌 이유(시작 못 함 안내용). 게이트가 없는 시험 화면은 일반 이유로 둔다.
  Future<LocalAccessBlock> _localAccessBlock() async {
    if (UpdateRequirement.isLocked) return LocalAccessBlock.updateRequired;
    if (ClientNotice.current.value?['level'] == 'required') {
      return LocalAccessBlock.noticeRequired;
    }
    CommunityGate? gate;
    try {
      gate = context.read<CommunityGate>();
    } catch (_) {}
    // canEnter 면 requireLocalAccess 가 개인 판정 없이 통과하므로 이유를 새로 확인하지 않는다.
    if (gate != null && !gate.canEnter) {
      try {
        await gate.refreshPersonal();
      } catch (_) {}
    }
    return switch (gate?.personalStatus) {
      PersonalAccessStatus.noOfficialAccount =>
        LocalAccessBlock.noOfficialAccount,
      PersonalAccessStatus.accountChangePending =>
        LocalAccessBlock.accountChangePending,
      PersonalAccessStatus.ownerEmpty => LocalAccessBlock.ownerEmpty,
      PersonalAccessStatus.ownerQuarantined =>
        LocalAccessBlock.ownerQuarantined,
      _ => LocalAccessBlock.unknown,
    };
  }

  Future<void> _sync() async {
    if (_busy) return;
    final startupBlock = SyncEngine.sharingStartupBlock;
    if (startupBlock != null) {
      _snack(startupBlock.message, icon: Icons.sync);
      return;
    }
    // 개인 접근이 막혀 있으면 그 이유를 drain 에 넘겨, 화면 안내와 작업 로그가 이유별로 남게 한다.
    setState(() => _busy = true);
    final provider = context.read<ReportProvider>();
    try {
      final localAccessBlock = await _localAccessBlock();
      if (!mounted) return;
      final reportNumbers = reports.map((r) => r.reportNumber).toList();
      final messenger = ScaffoldMessenger.of(context);
      // 선택된 신고번호를 pending 큐에 추가 후 drain. 고른 신고를 대기 목록의 앞선 항목보다 먼저 확인한다.
      StandaloneAutoSyncService.forgetOutcomes(reportNumbers);
      await StandalonePendingQueueStore.append(reportNumbers);
      if (!mounted) return;
      _snack('동기화 요청: ${reportNumbers.length}건', icon: Icons.sync);
      // 백그라운드 drain 시작 — 완료되면 refreshAll
      // 수집 판정은 이 isolate의 공유 판정 서비스(D235).
      final drain = collectionCaptureJudge()
          .then(
            (judge) => StandaloneAutoSyncService.drainIfPending(
              prefer: reportNumbers.toSet(),
              sharing: judge,
              localAccessBlock: localAccessBlock,
            ),
          )
          .then((_) => provider.refreshAll());
      // 결과를 알린다(선택 막대가 닫혀도 화면의 안내 줄로). 예전에는 요청 안내 뒤에 아무 결과가 없었다.
      // 다른 확인이 넘겨받았으면 그 확인(이어서 하는 확인 포함)이 끝난 뒤 실제 결과를 한 번 더 알린다.
      unawaited(() async {
        void show(SingleSyncSummary summary) {
          try {
            showSrSnackOn(
              messenger,
              summary.message,
              kind: summary.problem ? SrSnackKind.error : SrSnackKind.info,
            );
          } catch (_) {}
        }

        final first = await StandaloneAutoSyncService.waitForOutcomes(
          reportNumbers,
          drain,
        );
        show(first);
        if (!first.handedOver) return;
        final later = await StandaloneAutoSyncService.waitForOutcomes(
          reportNumbers,
          StandaloneAutoSyncService.idle,
        );
        show(later);
        await provider.refreshAll();
      }());
    } catch (e) {
      if (!mounted) return;
      _snack('동기화 요청 실패: $e', icon: Icons.warning_amber, error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    widget.onActionDone?.call();
  }

  Future<void> _watchlistAction(bool add) async {
    if (_busy) return;
    setState(() => _busy = true);
    final provider = context.read<ReportProvider>();
    final numbers = reports.map((r) => r.reportNumber).toList();
    try {
      if (add) {
        await provider.addToWatchlist(numbers);
        if (!mounted) return;
        _snack('감시 목록에 $count건 추가됨', icon: Icons.bookmark_added);
      } else {
        await provider.removeFromWatchlist(numbers);
        if (!mounted) return;
        _snack('감시 목록에서 $count건 해제됨', icon: Icons.bookmark_remove);
      }
      widget.onActionDone?.call();
    } catch (e) {
      if (!mounted) return;
      _snack('오류: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _rate() async {
    if (_busy) return;
    final reportProvider = context.read<ReportProvider>();
    final historyProvider = context.read<NotificationHistoryProvider>();
    setState(() => _busy = true);
    final picked = await _showRatingDialog(
      causeSupported: reportProvider.ratingCauseSupported,
    );
    if (mounted) setState(() => _busy = false);
    if (picked == null) return;
    if (!mounted) return;
    final pickedScore = picked.score;

    // 별점 batch 는 안전신문고 응답 + 서버 로그 폴링까지 수십 초~수 분이 걸릴 수 있다.
    // 이전엔 _busy=true 로 액션 바 전체가 잠겨 사용자에게 화면이 멈춘 듯한 인상을 줬음.
    // 이제는 fire-and-forget 으로 처리: 즉시 SnackBar 안내 → 선택 모드 종료 →
    // 완료 시 알림/히스토리/SnackBar(가능하면) 로 결과만 통지.
    final reportsCopy = List<Report>.unmodifiable(reports);
    final messenger = ScaffoldMessenger.of(context);
    _snack(
      '별점 $pickedScore점 처리 시작: ${reportsCopy.length}건. 완료 시 알림으로 결과를 알려드립니다.',
      icon: Icons.star_outline,
    );
    widget.onActionDone?.call();

    unawaited(() async {
      try {
        final result = await reportProvider.submitRatings(
          reportsCopy,
          score: pickedScore,
          cause: picked.cause,
        );
        historyProvider.setPreferredTabIndex(2, notify: false);
        await historyProvider.addRatingBatchResult(result);
        await _pushRatingNotification(result);
        try {
          showSrSnackOn(
            messenger,
            '별점 ${result.score}점 처리 완료: 성공 ${result.successCount}, 건너뜀 ${result.skipCount}, 실패 ${result.failureCount}',
            kind: result.failureCount > 0
                ? SrSnackKind.error
                : SrSnackKind.info,
          );
        } catch (_) {}
      } catch (e) {
        try {
          showSrSnackOn(messenger, '별점 주기 실패: $e', kind: SrSnackKind.error);
        } catch (_) {}
      }
    }());
  }

  Future<({int score, String cause})?> _showRatingDialog({
    required bool causeSupported,
  }) async {
    final provider = context.read<ReportProvider>();
    return showDialog<({int score, String cause})>(
      context: context,
      builder: (_) => RatingDialog(
        count: count,
        eligibleCount: reports
            .where((r) => RatingService.ineligibleReason(r) == null)
            .length,
        causeSupported: causeSupported,
        initialCause: provider.ratingCauseDraft,
        onDraftChanged: (value) => provider.ratingCauseDraft = value,
      ),
    );
  }

  Future<void> _pushRatingNotification(RatingBatchResult result) async {
    try {
      final title = result.failureCount > 0
          ? '⚠️ 별점 ${result.score}점 처리 완료'
          : '⭐ 별점 ${result.score}점 처리 완료';
      await _permChannel.invokeMethod('showNotification', {
        'title': title,
        'body': result.summary,
        'nav_tab': 4,
        'nav_subtab': 2,
        'event_type': 'rating_result',
      });
    } catch (_) {}
  }

  void _snack(String msg, {IconData? icon, bool error = false}) {
    showSrSnack(
      context,
      msg,
      icon: icon,
      kind: error ? SrSnackKind.error : SrSnackKind.info,
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final provider = context.watch<ReportProvider>();
    final watchlistNums = provider.watchlistNumbers;
    final allInWatchlist = reports.every(
      (r) => watchlistNums.contains(r.reportNumber),
    );
    final noneInWatchlist = reports.every(
      (r) => !watchlistNums.contains(r.reportNumber),
    );

    return Material(
      elevation: 12,
      color: cs.surface,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 상태 행
              Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: '선택 취소',
                    onPressed: widget.onCancel,
                    visualDensity: VisualDensity.compact,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '$count개 선택됨',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 15,
                    ),
                  ),
                  const Spacer(),
                  if (_busy)
                    const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              // 액션 버튼 행
              Row(
                children: [
                  _ActionBtn(
                    icon: Icons.copy,
                    label: '번호 복사',
                    onTap: _busy ? null : _copyNumbers,
                  ),
                  const SizedBox(width: 8),
                  _ActionBtn(
                    icon: Icons.sync,
                    label: '동기화',
                    onTap: _busy ? null : _sync,
                    color: cs.primary,
                  ),
                  const SizedBox(width: 8),
                  _ActionBtn(
                    icon: Icons.star_rate_rounded,
                    label: '별점 주기',
                    onTap: _busy ? null : _rate,
                    color: cs.secondary,
                  ),
                  const SizedBox(width: 8),
                  if (!allInWatchlist)
                    _ActionBtn(
                      icon: Icons.bookmark_add_outlined,
                      label: '감시 추가',
                      onTap: _busy ? null : () => _watchlistAction(true),
                      color: cs.tertiary,
                    ),
                  if (!allInWatchlist && !noneInWatchlist)
                    const SizedBox(width: 8),
                  if (!noneInWatchlist)
                    _ActionBtn(
                      icon: Icons.bookmark_remove_outlined,
                      label: '감시 해제',
                      onTap: _busy ? null : () => _watchlistAction(false),
                      color: cs.error,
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

class _ActionBtn extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final Color? color;

  const _ActionBtn({
    required this.icon,
    required this.label,
    required this.onTap,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final c = color ?? Theme.of(context).colorScheme.onSurface;
    return Expanded(
      child: Material(
        color: (color ?? context.sr.textSecondary).withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(SrRadius.lg),
        child: InkWell(
          borderRadius: BorderRadius.circular(SrRadius.lg),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 20,
                  color: onTap == null ? context.sr.textDisabled : c,
                ),
                const SizedBox(height: 3),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: SrFontSize.caption,
                    fontWeight: FontWeight.w600,
                    color: onTap == null ? context.sr.textSecondary : c,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
