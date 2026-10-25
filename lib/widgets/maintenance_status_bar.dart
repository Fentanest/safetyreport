// 업데이트 뒤 한 번 훑기 작업 진행 — 화면 하단(탭 위) 한 줄 박스. 서버 웹 base.html 의 #srJobBar 와 같은 모양·문구.
// 작업이 없으면 아무것도 그리지 않는다. 끝나면 "완료"를 잠깐 보여 주고 사라진다.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../services/db_optimize_state.dart';
import '../services/maintenance_service.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';

class MaintenanceStatusBar extends StatefulWidget {
  const MaintenanceStatusBar({super.key, this.fetchServerStatus});

  /// Client 모드: 서버 진행 상태를 읽는 함수(`ApiService.fetchMaintenanceStatus`). null 이면 Standalone(로컬 작업).
  final Future<Map<String, dynamic>?> Function()? fetchServerStatus;

  @override
  State<MaintenanceStatusBar> createState() => _MaintenanceStatusBarState();
}

class _MaintenanceStatusBarState extends State<MaintenanceStatusBar>
    with WidgetsBindingObserver {
  List<MaintenanceJob> _jobs = const [];
  bool _wasActive = false;
  String? _doneText;
  List<String> _doneLogs = const [];
  bool _doneIsError = false;
  bool _doneIsPartial = false;
  Timer? _timer;
  Timer? _hideTimer;

  // 완료 문구를 지워도 소비한 회차는 기억한다. 앱 복귀·주기 확인은 새 완료가 아니다.
  final Set<(String, String)> _seenCompletions = {};
  final Set<(String, String)> _visibleCompletions = {};
  List<MaintenanceJob> _latestJobs = const [];

  /// 앱이 보이는가. hidden/paused 면 확인을 멈추고 resumed 에서 즉시 한 번 확인한다(SQ-P04).
  bool _foreground = true;
  bool _inFlight = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    MaintenanceService.photoJob.addListener(_refreshLocal);
    DbOptimizeState.revision.addListener(_refreshLocal);
    _foreground = !_isBackground(WidgetsBinding.instance.lifecycleState);
    // 마지막 최적화 오류 복원은 `ReportProvider.init` 이 맡는다(실제 DB 열기 뒤, 실제
    // 비동기 구간). 위젯 initState 에서는 DB 를 열지 않는다 — 시험 FakeAsync zone 에서
    // 정적 캐시 비동기 초기화가 영원히 대기한다(community/gate_passed_hooks_test.dart 앞
    // 주석과 같은 이유). 복원되면 revision 이 올라 여기서 다시 그린다.
    if (_foreground) _tick();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    MaintenanceService.photoJob.removeListener(_refreshLocal);
    DbOptimizeState.revision.removeListener(_refreshLocal);
    _timer?.cancel();
    _hideTimer?.cancel();
    super.dispose();
  }

  static bool _isBackground(AppLifecycleState? state) =>
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.detached;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_foreground) return;
      _foreground = true;
      _tick();
    } else if (_isBackground(state)) {
      _foreground = false;
      _timer?.cancel();
      _timer = null;
    }
  }

  void _refreshLocal() {
    if (widget.fetchServerStatus == null) {
      _apply(MaintenanceService.localJobs());
    }
  }

  Future<void> _tick() async {
    // 복귀 확인과 예약 확인이 겹치면 진행 중인 요청 하나가 끝난 뒤 다음 주기를 잡는다.
    if (_inFlight || !mounted) return;
    _timer?.cancel();
    _timer = null;
    List<MaintenanceJob>? jobs;
    final fetch = widget.fetchServerStatus;
    _inFlight = true;
    try {
      jobs = fetch == null
          ? MaintenanceService.localJobs()
          : MaintenanceService.jobsFromServer(await fetch());
    } catch (_) {
      jobs = null; // 일시 오류 — 표시는 그대로 두고 다음 주기에 다시 본다.
    } finally {
      _inFlight = false;
    }
    if (!mounted) return;
    if (jobs != null) _apply(jobs);
    // 백그라운드로 간 사이 끝난 요청은 다음 주기를 예약하지 않는다(복귀 때 즉시 확인).
    if (!_foreground) return;
    final active = jobs?.any((j) => j.active) ?? _wasActive;
    _timer?.cancel();
    _timer = Timer(
      active ? const Duration(seconds: 2) : const Duration(seconds: 30),
      _tick,
    );
  }

  static bool _sameJobs(List<MaintenanceJob> a, List<MaintenanceJob> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i], y = b[i];
      if (x.key != y.key ||
          x.label != y.label ||
          x.state != y.state ||
          x.total != y.total ||
          x.done != y.done ||
          x.current != y.current ||
          x.message != y.message ||
          x.stage != y.stage ||
          x.log.length != y.log.length ||
          (x.log.isNotEmpty && y.log.isNotEmpty && x.log.last != y.log.last)) {
        return false;
      }
    }
    return true;
  }

  /// 표시가 실제로 바뀔 때만 다시 그린다(같은 결과면 setState 하지 않는다).
  void _apply(List<MaintenanceJob> jobs) {
    if (!mounted) return;
    _latestJobs = jobs;
    // finished_at 없는 구서버는 관측한 새 실행 전환으로만 다음 완료를 구분한다.
    for (final job in jobs.where((j) => j.active)) {
      _seenCompletions.remove((job.key, ''));
    }
    final active = jobs.any((j) => j.active);
    if (active) {
      final activeJobs = jobs.where((j) => j.active).toList();
      if (_wasActive && _doneText == null && _sameJobs(activeJobs, _jobs)) {
        return;
      }
      _hideTimer?.cancel();
      _visibleCompletions.clear();
      setState(() {
        _jobs = activeJobs;
        _doneText = null;
        _doneLogs = const [];
        _doneIsError = false;
        _doneIsPartial = false;
        _wasActive = true;
      });
    } else if (_wasActive ||
        _doneText != null ||
        jobs.any(
          (j) =>
              j.state == 'error' ||
              j.state == 'completed' ||
              j.state == 'partial',
        )) {
      // error 상태로 처음 마운트돼도 '오류'와 로그를 보인다. 다음 상태 변화 전까지
      // 유지한다(6초 자동 숨김 없음 — 완료만 잠깐 보였다 사라진다).
      // partial(보류만 남음, 실행 중 아님)도 조용히 사라지지 않고 보인다 —
      // 다음 회차 시작·완료·중단 때 바뀐다(명세 7-1).
      final done = jobs.where((j) {
        final identity = (j.key, j.finishedAt);
        return j.state == 'completed' &&
            (!_seenCompletions.contains(identity) ||
                _visibleCompletions.contains(identity));
      }).toList();
      final hasNewCompletion = done.any(
        (j) => !_seenCompletions.contains((j.key, j.finishedAt)),
      );
      // 작업 예외(error)는 '작업 완료'가 아닌 '오류'와 로그로 보인다(서버 표시줄과 같음).
      final errors = jobs.where((j) => j.state == 'error').toList();
      final partials = jobs.where((j) => j.state == 'partial').toList();
      if (done.isEmpty && errors.isEmpty && partials.isEmpty) {
        if (_wasActive || _doneIsPartial) {
          // idle 정리(복원·닫기로 멈춤) — '작업 완료'로 보이지 않게 조용히 지운다.
          // error 표시는 다음 상태 변화 전까지 유지한다(기존 동작).
          _hideTimer?.cancel();
          _visibleCompletions.clear();
          setState(() {
            _jobs = const [];
            _doneText = null;
            _doneLogs = const [];
            _doneIsError = false;
            _doneIsPartial = false;
            _wasActive = false;
          });
        }
        // 표시 중인 완료는 타이머가 지우고, 오류는 다음 상태 변화까지 유지한다.
        return;
      }
      final errorText = errors
          .map(
            (j) =>
                '오류 · ${j.label}${j.message.isEmpty ? '' : ' · ${j.message}'}',
          )
          .join('   |   ');
      final doneText = done
          .map(
            (j) => '${j.label} 완료${j.message.isEmpty ? '' : ' · ${j.message}'}',
          )
          .join('   |   ');
      final partialText = partials.map((j) => j.line).join('   |   ');
      final text = [
        if (errorText.isNotEmpty) errorText,
        if (doneText.isNotEmpty) doneText,
        if (partialText.isNotEmpty) partialText,
      ].join('   |   ');
      final logs = [
        for (final j in [...errors, ...done, ...partials]) ...j.log,
      ];
      final isError = errors.isNotEmpty;
      final isPartial = errors.isEmpty && partials.isNotEmpty;
      // 같은 표시면 다시 그리지 않는다(완료·오류·보류 뒤 따라붙는 로그는 갱신한다).
      if (!hasNewCompletion &&
          !_wasActive &&
          text == _doneText &&
          isError == _doneIsError &&
          isPartial == _doneIsPartial &&
          listEquals(logs, _doneLogs)) {
        return;
      }
      _visibleCompletions.clear();
      for (final job in done) {
        final identity = (job.key, job.finishedAt);
        _seenCompletions.add(identity);
        _visibleCompletions.add(identity);
      }
      setState(() {
        _doneText = text;
        _doneLogs = logs;
        _doneIsError = isError;
        _doneIsPartial = isPartial;
        _jobs = const [];
        _wasActive = false;
      });
      // 로그 갱신·동일 응답은 완료의 6초 수명을 연장하지 않는다.
      // 다른 작업의 오류·보류와 함께 있어도 완료만 숨기고 나머지는 유지한다.
      if (done.isEmpty ||
          (!hasNewCompletion && (_hideTimer?.isActive ?? false))) {
        return;
      }
      _hideTimer?.cancel();
      _hideTimer = Timer(const Duration(seconds: 6), () {
        if (!mounted) return;
        _visibleCompletions.clear();
        setState(() {
          _doneText = null;
          _doneLogs = const [];
          _doneIsError = false;
          _doneIsPartial = false;
        });
        _apply(_latestJobs);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_jobs.isEmpty && _doneText == null) return const SizedBox.shrink();
    final sr = context.sr;
    final paused = _jobs.isNotEmpty && _jobs.every((j) => j.state == 'paused');
    final text = _doneText ?? _jobs.map((j) => j.line).join('   |   ');
    final logLines = _doneText != null
        ? _doneLogs
        : [
            for (final j in _jobs)
              ...j.log,
          ];
    return Semantics(
      liveRegion: true,
      label: text,
      child: GestureDetector(
        onTap: logLines.isEmpty
            ? null
            : () => _showLogSheet(context, text, logLines),
        child: Container(
          key: const Key('maintenance-status-bar'),
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          padding: const EdgeInsets.fromLTRB(10, 7, 14, 7),
          decoration: BoxDecoration(
            color: sr.surface,
            borderRadius: BorderRadius.circular(SrRadius.pill),
            border: Border.all(color: sr.border),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.08),
                blurRadius: 8,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Row(
            children: [
              _doneText != null
                  ? Icon(
                      _doneIsError
                          ? Icons.error
                          : (_doneIsPartial
                                ? Icons.schedule
                                : Icons.check_circle),
                      size: 18,
                      color: _doneIsError
                          ? Theme.of(context).colorScheme.error
                          : Theme.of(context).colorScheme.primary,
                    )
                  : BusyRing(size: 18, color: sr.brand, slow: paused),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: paused ? sr.textSecondary : sr.textPrimary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              if (logLines.isNotEmpty)
                Icon(
                  Icons.expand_less,
                  size: 18,
                  color: sr.textSecondary,
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 단계 로그 시트(명세 3-4). 표시줄을 탭하면 열린다.
  void _showLogSheet(
    BuildContext context,
    String title,
    List<String> logLines,
  ) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Flexible(
                child: ListView.builder(
                  key: const Key('maintenance-log-sheet'),
                  shrinkWrap: true,
                  itemCount: logLines.length,
                  itemBuilder: (_, i) => Text(
                    logLines[i],
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      height: 1.5,
                    ),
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

/// 비스타풍 대기 표시: 옅은 원형 링 위를 밝은 호가 돈다(테마 강조색).
class BusyRing extends StatefulWidget {
  const BusyRing({
    super.key,
    required this.size,
    required this.color,
    this.slow = false,
  });
  final double size;
  final Color color;
  final bool slow;

  @override
  State<BusyRing> createState() => _BusyRingState();
}

class _BusyRingState extends State<BusyRing>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: widget.slow
        ? const Duration(seconds: 3)
        : const Duration(seconds: 1),
  )..repeat();

  @override
  void didUpdateWidget(BusyRing old) {
    super.didUpdateWidget(old);
    if (old.slow != widget.slow) {
      _c.duration = widget.slow
          ? const Duration(seconds: 3)
          : const Duration(seconds: 1);
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotationTransition(
    turns: _c,
    child: CustomPaint(
      size: Size.square(widget.size),
      painter: _RingPainter(widget.color),
    ),
  );
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * 0.2;
    final rect = Offset.zero & size;
    final ring = rect.deflate(stroke / 2);
    canvas.drawArc(
      ring,
      0,
      math.pi * 2,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..color = color.withValues(alpha: 0.18),
    );
    canvas.drawArc(
      ring,
      0,
      math.pi * 2,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..shader = SweepGradient(
          colors: [
            color.withValues(alpha: 0),
            color.withValues(alpha: 0.35),
            color,
            Colors.white,
            color,
            color.withValues(alpha: 0),
          ],
          stops: const [0, 0.4, 0.78, 0.88, 0.94, 1],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.color != color;
}
