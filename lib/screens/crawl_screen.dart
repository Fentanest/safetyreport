import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/report_provider.dart';
import '../services/auto_rating_service.dart';
import '../services/local_db_service.dart';
import '../services/sync_engine.dart';
import '../community/sharing/sharing_assembly.dart';
import '../services/standalone_auto_sync_service.dart';
import '../community/gate/community_gate.dart';
import '../widgets/auth_status_notice.dart';
import '../widgets/sync_exit_guard.dart';
import '../widgets/rebuild_progress_card.dart';
import '../community/rebuild/standalone_rebuild_runner.dart';
import '../widgets/sr_app_bar_actions.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';
import '../widgets/sr_snack_bar.dart';

class CrawlScreen extends StatefulWidget {
  const CrawlScreen({super.key, this.startSync});

  @visibleForTesting
  final Future<SyncRunResult> Function({
    required bool fullSync,
    required LocalCaptureJudge sharing,
    bool readAllFinished,
  })?
  startSync;

  @override
  State<CrawlScreen> createState() => CrawlScreenState();
}

class CrawlScreenState extends State<CrawlScreen> with WidgetsBindingObserver {
  bool _isRunning = false;
  void _setRunning(bool val) {
    if (!mounted || _isRunning == val) return;
    setState(() => _isRunning = val);
    context.read<ReportProvider>().setSyncing(val);
  }

  bool _loading = true;

  final List<String> _logLines = [];
  final ScrollController _logScroll = ScrollController();
  final GlobalKey _topAreaKey = GlobalKey();

  // ── 스탠드어론 모드 상태 ─────────────────────────────────────────────────────
  int _localCount = 0;
  String? _lastSyncTime;
  int _syncProgress = 0;
  int _syncTotal = 0;
  StreamSubscription<SyncEvent>? _syncSub;
  String? _pendingQuickAction;

  /// 「끝난 신고까지 모두 확인」 — 매번 꺼진 상태로 시작하고 저장하지 않는다.
  bool _readAllFinished = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _init();
    });
  }

  @override
  void dispose() {
    _syncSub?.cancel();
    SyncEngine.runStateChanges.removeListener(_onSyncRunningChanged);
    _logScroll.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    if (!mounted) return;
    await _loadStandaloneInfo();
    if (!mounted) return;
    await _runPendingQuickActionIfNeeded();
  }

  Future<void> handleQuickAction(String eventType) async {
    if (!mounted) return;
    if (eventType != 'quick_sync' && eventType != 'quick_crawl') return;
    if (_loading) {
      _pendingQuickAction = eventType;
      return;
    }
    await _executeQuickAction(eventType);
  }

  Future<void> _runPendingQuickActionIfNeeded() async {
    final pending = _pendingQuickAction;
    if (pending == null) return;
    _pendingQuickAction = null;
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      handleQuickAction(pending);
    });
  }

  Future<void> _executeQuickAction(String eventType) async {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    switch (eventType) {
      case 'quick_sync':
        if (context.read<ReportProvider>().isStandaloneDemo) {
          if (messenger != null) {
            showSrSnackOn(messenger, '데모 모드에서는 동기화를 할 수 없어요.');
          }
          return;
        }
        if (SyncEngine.isRunning || _isRunning) {
          if (messenger != null) showSrSnackOn(messenger, '이미 동기화가 진행 중이에요.');
          return;
        }
        await _startSync(fullSync: false);
        return;
      case 'quick_crawl':
        // 모바일 일원화(2026-10-24): 옛 크롤링 바로가기도 동기화로 처리한다.
        return handleQuickAction('quick_sync');
    }
  }

  // ── 스탠드어론 ───────────────────────────────────────────────────────────────

  int _pendingInfoLoads = 0;

  @visibleForTesting
  bool get infoLoadsIdleForTest => _pendingInfoLoads == 0;

  Future<void> _loadStandaloneInfo() async {
    _pendingInfoLoads++;
    try {
      int count = _localCount;
      String? syncTime = _lastSyncTime;
      String? loadError;
      try {
        // DB 가 다른 작업 (drainIfPending 의 upsert, refreshAll 의 computeSummary 등)
        // 으로 바쁘면 직렬 큐에서 대기. 10초 timeout 으로 spinner 영구 잠금 방지.
        count = await LocalDbService.getTotalCount().timeout(
          const Duration(seconds: 10),
        );
        syncTime = await SyncEngine.getLastSyncTime().timeout(
          const Duration(seconds: 10),
        );
      } catch (e) {
        loadError = e.toString();
      }
      if (!mounted) return;
      setState(() {
        _localCount = count;
        _lastSyncTime = syncTime;
        _loading = false;
        if (loadError != null) {
          _logLines.add('[불러오기 지연·오류] $loadError');
        }
      });
      // 항상 구독 — drainIfPending 이 뒤늦게 시작하는 sync 이벤트도 수신
      if (_syncSub == null) _subscribeToSyncEvents();
      _onSyncRunningChanged();
    } finally {
      _pendingInfoLoads--;
    }
  }

  void _onSyncRunningChanged() {
    if (mounted) {
      _setRunning(SyncEngine.isRunning || StandaloneAutoSyncService.isRunning);
    }
  }

  void _subscribeToSyncEvents() {
    _syncSub?.cancel();
    SyncEngine.runStateChanges.removeListener(_onSyncRunningChanged);
    SyncEngine.runStateChanges.addListener(_onSyncRunningChanged);
    _syncSub = SyncEngine.events.listen((event) {
      if (!mounted) return;
      setState(() {
        switch (event.type) {
          case SyncEventType.log:
            // A late log after completion must not restart the progress UI.
            _logLines.add(event.message);
            if (_logLines.length > 300) {
              _logLines.removeRange(0, _logLines.length - 300);
            }
          case SyncEventType.progress:
            _syncProgress = event.current;
            _syncTotal = event.total;
          case SyncEventType.done:
            _setRunning(false);
            _syncProgress = event.current;
            _syncTotal = event.total;
            // 자료 다시 읽기는 ReportProvider 가 엔진이 멈출 때 한다(이 화면을 닫아도 반영되게).
            _loadStandaloneInfo();
          case SyncEventType.error:
            _setRunning(false);
            _logLines.add('[오류] ${event.message}');
        }
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_logScroll.hasClients) {
          _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
        }
      });
    });
  }

  Future<void> _startSync({
    required bool fullSync,
    bool readAllFinished = false,
  }) async {
    if (SyncEngine.isRunning) return;
    // 신고 내역 다시 불러오기(1회)가 진행 중이거나 끝나지 않았으면 일반 동기화는 시작하지 않는다 — 이유를 먼저 보인다
    // (시작해도 SyncEngine 이 같은 판정으로 거절한다).
    final blocked =
        SyncEngine.sharingStartupBlock?.message ??
        StandaloneRebuildRunner.instance.syncBlockReason();
    if (blocked != null) {
      showSrSnack(context, blocked);
      return;
    }

    setState(() {
      _logLines.clear();
      _syncProgress = 0;
      _syncTotal = 0;
    });
    _setRunning(true);

    _subscribeToSyncEvents();

    // 끝날 때까지 기다리지 않는다(바로가기 처리 등이 동기화 내내 묶이지 않게).
    unawaited(
      _runRequestedSync(fullSync: fullSync, readAllFinished: readAllFinished),
    );
  }

  Future<void> _runRequestedSync({
    required bool fullSync,
    required bool readAllFinished,
  }) async {
    try {
      // 연동한 폰의 수동 수집은 공유 기록도 만든다(미연동이면 개인 수집만). 수집
      // 판정은 이 isolate의 판정(D235) — 판정을 얻지 못하면 이유를 가진 개인 전용 값.
      // 판정부터 try 안에 둔다: 판정이 예외로 끝나도 진행 표시를 풀고 안내한다.
      final judge = await collectionCaptureJudge();
      final isDemo = mounted
          ? context.read<ReportProvider>().isStandaloneDemo
          : false;
      // 사용자가 직접 누른 동기화만 자동 별점을 실행한다(백그라운드·알림 동기화 제외).
      final result = widget.startSync != null
          ? await widget.startSync!(
              fullSync: fullSync,
              sharing: judge,
              readAllFinished: readAllFinished,
            )
          : await SyncEngine.start(
              fullSync: fullSync,
              sharing: judge,
              readAllFinished: readAllFinished,
              runAutoRating: true,
              isStandaloneDemo: isDemo,
            );
      if (!mounted) return;
      // 다른 요청이 이미 실제 엔진을 돌리는 중이면 그 엔진의 종료 이벤트를 기다린다.
      if (result.busy && SyncEngine.isRunning) return;
      _onSyncRunningChanged();
      final notice = await result.startNotice();
      if (!mounted || notice == null) return;
      setState(() => _logLines.add('[안내] ${notice.message}'));
      if (notice.refreshAccount) {
        // 기존 앱 관문이 로그인·동의 화면을 결정한다. 여기서 권한 판정을 바꾸지 않는다.
        await context.read<CommunityGate>().refreshNow();
      }
    } catch (error, stack) {
      if (mounted) {
        _onSyncRunningChanged();
        setState(
          () => _logLines.add('[오류] ${SyncStartNotice.unexpected.message}'),
        );
      }
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'sync start',
          context: ErrorDescription('동기화 시작 요청과 계정 재확인 처리'),
        ),
      );
    }
  }

  void _stopSync() {
    // 지금 도는 수집이 다시 불러오기면 일반 중지 대신 그 작업을 일시정지한다(같은 run 으로 이어서 진행 가능).
    final runner = StandaloneRebuildRunner.instance;
    if (runner.isExecuting) {
      runner.requestPause();
      return;
    }
    SyncEngine.stop();
    _syncSub?.cancel();
    _setRunning(false);
  }

  @override
  Widget build(BuildContext context) {
    return SyncExitGuard(
      child: _loading
          ? const Scaffold(body: Center(child: CircularProgressIndicator()))
          : _buildStandalone(),
    );
  }

  // ── 스탠드어론 UI ────────────────────────────────────────────────────────────

  Widget _buildStandalone() {
    final isDemo = context.select<ReportProvider, bool>(
      (p) => p.isStandaloneDemo,
    );
    return Scaffold(
      appBar: AppBar(
        title: const Text('데이터 동기화'),
        actions: [const SettingsActionButton()],
      ),
      body: _withLogPanel(
        // 상태 카드는 내용 높이만 쓰고 남는 세로 공간은 로그 창이 받는다.
        topMaxFraction: 0.5,
        top: RefreshIndicator(
          onRefresh: _loadStandaloneInfo,
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const ReloginRequiredBanner(),
                const RebuildProgressCard(),
                _autoRatingSummaryCard(),
                _infoCard(),
                if (isDemo) ...[SizedBox(height: 12), _demoInfoCard()],
                SizedBox(height: 8),
                _readAllFinishedOption(),
                SizedBox(height: 8),
                if (_isRunning && _syncTotal > 0) ...[
                  _progressBar(),
                  SizedBox(height: 16),
                ],
                _syncButtons(),
                const SizedBox(height: 8),
                _autoRatingSubmitButton(isDemo),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _autoRatingSummaryCard() {
    return ValueListenableBuilder<AutoRatingRunSummary?>(
      valueListenable: AutoRatingService.lastSummary,
      builder: (context, summary, _) {
        if (summary == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Card(
            key: const Key('crawl-auto-rating-summary'),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    summary.stoppedByRateLimit || summary.stoppedByError
                        ? Icons.error_outline
                        : Icons.star_outline,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      summary.message,
                      style: const TextStyle(height: 1.5),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _autoRatingSubmitButton(bool isDemo) {
    return ValueListenableBuilder<bool>(
      valueListenable: AutoRatingService.isRunning,
      builder: (context, running, _) => SizedBox(
        width: double.infinity,
        child: OutlinedButton.icon(
          key: const Key('crawl-auto-rating-submit'),
          icon: const Icon(Icons.star_outline),
          label: const Text('자동 별점 제출하기'),
          onPressed: _isRunning || running || isDemo ? null : _submitAutoRating,
        ),
      ),
    );
  }

  Future<void> _submitAutoRating() async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final summary = await AutoRatingService.runManualBatch(
      isStandaloneDemo: context.read<ReportProvider>().isStandaloneDemo,
      onLog: (message) {
        if (!mounted) return;
        setState(() {
          _logLines.add(message);
          if (_logLines.length > 300) {
            _logLines.removeRange(0, _logLines.length - 300);
          }
        });
      },
    );
    if (!mounted || summary == null) return;
    if (summary.didRun) {
      await context.read<ReportProvider>().refreshAll();
    }
    if (mounted && messenger != null) {
      showSrSnackOn(messenger, summary.message);
    }
  }

  /// 상단 제어 영역 + 로그 창. 상단은 내용 높이만 차지하되 [topMaxFraction] 을 넘으면 스크롤되고,
  /// 로그 창은 남은 높이를 모두 쓴다. 로그가 한 줄도 없으면 로그 창은 한 줄 높이로 접히고
  /// 상단이 남는 높이를 쓴다(SQ-U18). edge-to-edge 에서 로그 마지막 줄이 시스템 내비게이션 바에
  /// 가리지 않도록 하단 안전 영역 위에서 끝낸다.
  Widget _withLogPanel({required Widget top, required double topMaxFraction}) {
    final hasLogs = _logLines.isNotEmpty;
    // 로그가 생겨 배치가 바뀌어도 제어 영역(스크롤·입력 포커스) 상태를 유지한다.
    top = KeyedSubtree(key: _topAreaKey, child: top);
    return SafeArea(
      top: false,
      child: LayoutBuilder(
        builder: (context, constraints) => Column(
          children: [
            if (hasLogs)
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: constraints.maxHeight * topMaxFraction,
                ),
                child: top,
              )
            else
              Expanded(child: top),
            const Divider(height: 1),
            if (hasLogs) Expanded(child: _logPanel()) else _logPanel(),
          ],
        ),
      ),
    );
  }

  Widget _infoCard() {
    final displayTime = _lastSyncTime != null
        ? _formatSyncTime(_lastSyncTime!)
        : '없음';

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '마지막 동기화',
                    style: TextStyle(
                      fontSize: SrFontSize.caption,
                      color: context.sr.textSecondary,
                    ),
                  ),
                  SizedBox(height: 4),
                  Text(
                    displayTime,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
            ),
            SizedBox(width: 16),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  '저장된 신고',
                  style: TextStyle(
                    fontSize: SrFontSize.caption,
                    color: context.sr.textSecondary,
                  ),
                ),
                SizedBox(height: 4),
                Text(
                  '$_localCount건',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _progressBar() {
    final pct = _syncTotal > 0 ? _syncProgress / _syncTotal : 0.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              '상세 조회 중...',
              style: TextStyle(fontSize: 12, color: context.sr.textSecondary),
            ),
            Text(
              '$_syncProgress / $_syncTotal',
              style: TextStyle(fontSize: 12, color: context.sr.textSecondary),
            ),
          ],
        ),
        SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(SrRadius.sm),
          child: LinearProgressIndicator(value: pct, minHeight: 6),
        ),
      ],
    );
  }

  Widget _demoInfoCard() {
    return Card(
      color: context.tone(SrTone.warning).background,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.visibility_outlined,
              color: context.tone(SrTone.warning).foreground,
            ),
            SizedBox(width: 12),
            const Expanded(
              child: Text(
                '현재 Demo 보기 모드입니다. 동기화 없이 가상 신고 100건을 표시합니다.',
                style: TextStyle(height: 1.5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 「끝난 신고까지 모두 확인」 — 매번 꺼진 상태로 시작한다(저장하지 않음).
  Widget _readAllFinishedOption() {
    return Card(
      child: CheckboxListTile(
        key: const Key('crawl-read-all-finished'),
        value: _readAllFinished,
        onChanged: _isRunning
            ? null
            : (value) => setState(() => _readAllFinished = value ?? false),
        controlAffinity: ListTileControlAffinity.leading,
        title: const Text('끝난 신고까지 모두 확인'),
        subtitle: Text(
          _readAllFinished
              ? '답변이 끝난 신고까지 목록 끝까지 다시 확인해요. 시간이 오래 걸릴 수 있어요.'
              : '처리 중인 신고가 더 없으면 거기서 멈춰요.',
        ),
      ),
    );
  }

  Widget _syncButtons() {
    final isDemo = context.select<ReportProvider, bool>(
      (p) => p.isStandaloneDemo,
    );
    return Row(
      children: [
        Expanded(
          child: FilledButton.icon(
            icon: Icon(Icons.sync),
            label: const Text('동기화'),
            onPressed: _isRunning || isDemo
                ? null
                : () => _startSync(
                    fullSync: false,
                    readAllFinished: _readAllFinished,
                  ),
          ),
        ),
        SizedBox(width: 8),
        Expanded(
          child: OutlinedButton.icon(
            icon: Icon(Icons.refresh),
            label: const Text('전체 재동기화'),
            onPressed: _isRunning || isDemo ? null : () => _confirmFullSync(),
          ),
        ),
        if (_isRunning) ...[
          SizedBox(width: 8),
          IconButton.filled(
            icon: Icon(Icons.stop),
            style: IconButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: _stopSync,
            tooltip: '동기화 중지',
          ),
        ],
      ],
    );
  }

  Future<void> _confirmFullSync() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('전체 재동기화'),
        content: const Text(
          '모든 신고를 다시 받아 갱신하고, 휴대폰에 있는 공유용 사본을 새로 만들어요. '
          '직접 수정한 값, 감시 목록, 서버에 공유한 자료는 그대로 남아요.\n계속할까요?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('재동기화'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) _startSync(fullSync: true);
  }

  String _formatSyncTime(String iso) {
    try {
      final dt = DateTime.parse(iso).toLocal();
      final now = DateTime.now();
      final diff = now.difference(dt);
      if (diff.inMinutes < 1) return '방금 전';
      if (diff.inHours < 1) return '${diff.inMinutes}분 전';
      if (diff.inDays < 1) return '${diff.inHours}시간 전';
      return '${dt.month}/${dt.day} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    } catch (_) {
      return iso;
    }
  }

  // ── 공통 로그 패널 ───────────────────────────────────────────────────────────

  /// 로그 창은 앱 테마와 관계없이 늘 어둡다. 글자색은 이 배경을 기준으로 맞춘다(SQ-U18).
  static const _logPanelColor = SrColors.logPanel;
  static final Color _logTextColor = StatusTone.of(
    SrColors.dark.success,
    brightness: Brightness.dark,
    surface: _logPanelColor,
  ).foreground;
  static final Color _logMutedColor = SrColors.dark.textSecondary;
  static const double _logFontSize = 12;

  Widget _logPanel() {
    final hasLogs = _logLines.isNotEmpty;
    final header = Padding(
      padding: EdgeInsets.fromLTRB(12, 8, 12, hasLogs ? 4 : 8),
      child: Row(
        children: [
          if (_isRunning) ...[
            SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: _logTextColor,
              ),
            ),
            SizedBox(width: 8),
          ],
          Text(
            _isRunning ? '실행 중' : '대기 중',
            style: TextStyle(
              color: _isRunning ? _logTextColor : _logMutedColor,
              fontSize: _logFontSize,
              fontWeight: FontWeight.bold,
            ),
          ),
          if (!hasLogs) ...[
            const Spacer(),
            Text(
              '로그 없음',
              style: TextStyle(color: _logMutedColor, fontSize: _logFontSize),
            ),
          ],
        ],
      ),
    );
    return Container(
      key: const Key('crawl-log-panel'),
      color: _logPanelColor,
      child: !hasLogs
          ? header
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                header,
                Expanded(
                  child: ListView.builder(
                    controller: _logScroll,
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                    itemCount: _logLines.length,
                    itemBuilder: (_, i) => Text(
                      _logLines[i],
                      style: TextStyle(
                        color: _logTextColor,
                        fontSize: _logFontSize,
                        fontFamily: 'monospace',
                        height: 1.4,
                      ),
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  // ── 헬퍼 위젯 ────────────────────────────────────────────────────────────────
}
