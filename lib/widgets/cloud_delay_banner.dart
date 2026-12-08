import 'dart:async';

import 'package:flutter/material.dart';

import '../community/gate/community_gate.dart';

/// The one-second tick only renders local time. It never triggers HTTP.
class CloudDelayBanner extends StatefulWidget {
  const CloudDelayBanner({super.key, required this.gate});
  final CommunityGate gate;
  @override
  State<CloudDelayBanner> createState() => _CloudDelayBannerState();
}

class _CloudDelayBannerState extends State<CloudDelayBanner> {
  Timer? _tick;
  int _pending = 0;
  int _ticks = 0;

  /// 이전 [CommunityGate.pendingUploads] 가 끝나기 전에 겹쳐 부르지 않는다.
  /// `community.db` 잠금 대기를 쌓던 원인이라 주기 틱은 실행 중이면 건너뛴다.
  bool _loadingPending = false;

  /// 조회 중에 게이트 알림이 왔으면, 끝난 뒤 한 번만 이어서 읽는다(coalesce).
  bool _pendingAgain = false;

  /// 1초마다 다시 그려야 하는가(남은 시간 표시).
  bool get _needsTicker =>
      (widget.gate.writerConnectionDelayed && widget.gate.serverWaitActive) ||
      (widget.gate.state.state == 'cloud_unavailable' &&
          !widget.gate.rateLimited &&
          !widget.gate.localCheckPending);

  /// 미전송 건수를 읽어야 하는가.
  bool get _needsPending =>
      widget.gate.state.state == 'cloud_unavailable' &&
      !widget.gate.writerConnectionDelayed &&
      !widget.gate.rateLimited;

  @override
  void initState() {
    super.initState();
    widget.gate.addListener(_changed);
    _syncTicker();
    if (_needsPending) unawaited(_refreshPending());
  }

  void _changed() {
    if (!mounted) return;
    _syncTicker();
    if (_needsPending) unawaited(_refreshPending());
    setState(() {});
  }

  void _syncTicker() {
    if (_needsTicker || _needsPending) {
      _tick ??= Timer.periodic(const Duration(seconds: 1), _onTick);
    } else {
      _tick?.cancel();
      _tick = null;
      _ticks = 0;
    }
  }

  void _onTick(Timer timer) {
    if (!mounted) return;
    if (!_needsTicker && !_needsPending) {
      // 배너가 숨겨졌으면 즉시 멈추고 미전송 건수도 더 묻지 않는다.
      _syncTicker();
      return;
    }
    if (_needsTicker) setState(() {});
    if (++_ticks % 5 == 0 && _needsPending) {
      // 주기 틱은 이전 조회가 실행 중이면 건너뛴다.
      unawaited(_refreshPending(periodic: true));
    }
  }

  Future<void> _refreshPending({bool periodic = false}) async {
    if (_loadingPending) {
      if (!periodic) _pendingAgain = true;
      return;
    }
    _loadingPending = true;
    final gate = widget.gate;
    try {
      final n = await gate.pendingUploads();
      if (mounted && identical(gate, widget.gate)) {
        setState(() => _pending = n);
      }
    } catch (_) {
      // 오류가 나도 finally 가 풀어 다음 기회에 다시 읽는다.
    } finally {
      _loadingPending = false;
      if (_pendingAgain) {
        _pendingAgain = false;
        if (mounted && _needsPending) unawaited(_refreshPending());
      }
    }
  }

  @override
  void didUpdateWidget(covariant CloudDelayBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.gate, widget.gate)) {
      oldWidget.gate.removeListener(_changed);
      widget.gate.addListener(_changed);
      _tick?.cancel();
      _tick = null;
      _ticks = 0;
      _syncTicker();
      if (_needsPending) unawaited(_refreshPending());
    }
  }

  @override
  void dispose() {
    widget.gate.removeListener(_changed);
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final gate = widget.gate;
    if (gate.writerConnectionDelayed) {
      final waiting = gate.serverWaitActive;
      // 위 여백은 메인 화면의 띠 묶음이 한 번만 둔다(B3). 여기서 두면 띠마다 쌓인다.
      return Material(
        color: Theme.of(context).colorScheme.secondaryContainer,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  waiting
                      ? '${gate.notice ?? '서버에 연결하지 못했어요.'} 잠시 후 다시 시도할 수 있어요.'
                      : gate.notice ?? '서버에 연결하지 못했어요. 잠시 뒤 다시 시도해 주세요.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              TextButton(
                onPressed: gate.isChecking || waiting
                    ? null
                    : () => unawaited(gate.retryCloud()),
                child: const Text('재시도'),
              ),
            ],
          ),
        ),
      );
    }
    if (gate.state.state != 'cloud_unavailable') return const SizedBox.shrink();
    final seconds =
        (gate.nextCloudAttempt?.difference(DateTime.now()).inSeconds ?? 0)
            .clamp(0, 8640000);
    final clock =
        '${(seconds ~/ 60).toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}';
    final checking = seconds == 0 ? '잠시 뒤 다시 확인해요.' : '$clock 뒤 다시 확인해요.';
    // 위 여백은 메인 화면의 띠 묶음이 한 번만 둔다(B3). 여기서 두면 띠마다 쌓인다.
    return Material(
      color: Theme.of(context).colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: SizedBox(
          width: double.infinity,
          child: Text(
            // The app's own wait for another check is not a server failure (review notifbackoff P2).
            gate.rateLimited
                ? '잠시 뒤 공유 상태를 다시 확인해요.'
                : gate.localCheckPending
                ? '${CommunityGate.localCheckNotice}${_pending > 0 ? ' 아직 못 보낸 신고 $_pending건' : ''}'
                : '서버에 연결하지 못했어요. $checking ${_pending > 0 ? '아직 못 보낸 신고 $_pending건' : '연결되면 공유 상태를 다시 확인해요.'}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      ),
    );
  }
}

/// Client mode only: a small, non-blocking note while the connected PC could not be asked about
/// its consent state (or its version). It never locks anything; the gate re-asks by itself.
class ClientServerWaitingBanner extends StatelessWidget {
  const ClientServerWaitingBanner({super.key, required this.gate});
  final CommunityGate gate;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: gate,
    builder: (context, _) {
      final unconfigured = gate.clientServerUnconfigured;
      if (!gate.clientServerCheckPending && !unconfigured) {
        return const SizedBox.shrink();
      }
      // 위 여백은 메인 화면의 띠 묶음이 한 번만 둔다(B3). 여기서 두면 띠마다 쌓인다.
      return Material(
        color: Theme.of(context).colorScheme.secondaryContainer,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              Icon(
                unconfigured ? Icons.info_outline : Icons.sync_problem,
                size: 16,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  unconfigured
                      // 서버가 커뮤니티 설정을 마치지 않았다(503) — 잠그지 않고 안내만(CLIENT-RULES 7절).
                      ? '서버의 커뮤니티 설정이 끝나야 공유할 수 있어요.'
                      : '서버 연결을 기다리는 중 · 연결되면 자동으로 다시 확인해요',
                  key: const Key('clientServerNote'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
