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
  @override
  void initState() {
    super.initState();
    widget.gate.addListener(_changed);
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
      if (++_ticks % 5 == 0) _changed();
    });
    _changed();
  }

  void _changed() {
    widget.gate
        .pendingUploads()
        .then((n) {
          if (mounted) setState(() => _pending = n);
        })
        .catchError((Object _) {});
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
      return SafeArea(
        bottom: false,
        child: Material(
          color: Theme.of(context).colorScheme.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    gate.rateLimited
                        ? '잠시 뒤 공유 상태를 다시 확인해요.'
                        : waiting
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
    return SafeArea(
      bottom: false,
      child: Material(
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
      return SafeArea(
        bottom: false,
        child: Material(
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
        ),
      );
    },
  );
}
