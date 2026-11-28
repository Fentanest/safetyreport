import 'package:flutter/material.dart';

import '../services/permission_service.dart';

/// 배터리 최적화 제외 안내 (묶음 2: 업로드 멈춤·재개).
///
/// 삼성 기기의 Freecess 동결로 화면을 끄면 전송이 멈출 수 있어, Android에서
/// 공유가 켜져 있고 보낼 신고가 남아 있는데 배터리 최적화 제외가 꺼져 있을 때
/// 쉬운 말 안내를 보인다. iOS·공유 꺼짐·대기 0에서는 보이지 않는다.
///
/// [나중에]를 누르면 같은 화면에서는 다시 묻지 않고 한 줄만 알린다.
/// 화면을 다시 열면(위젯을 새로 만들면) 다시 확인한다 — 별도 저장 값 없음.
class BatteryOptimizationGuide extends StatefulWidget {
  const BatteryOptimizationGuide({
    super.key,
    required this.sharingEnabled,
    required this.pending,
    this.isIgnored,
    this.requestIgnore,
  });

  /// 공유가 켜져 있는가. 패널 호스트는 판정 서비스 설치 여부로 넘긴다.
  final bool sharingEnabled;

  /// 보낼 신고 수. 0이면 보이지 않는다.
  final int pending;

  /// 시험 주입용. 비우면 [PermissionService]를 쓴다(제품 경로).
  final Future<bool> Function()? isIgnored;
  final Future<void> Function()? requestIgnore;

  @override
  State<BatteryOptimizationGuide> createState() =>
      _BatteryOptimizationGuideState();
}

class _BatteryOptimizationGuideState extends State<BatteryOptimizationGuide> {
  bool? _ignored;
  var _dismissed = false;

  Future<bool> _readIgnored() =>
      (widget.isIgnored ?? PermissionService.isBatteryOptimizationIgnored)();

  Future<void> _refresh() async {
    if (!PermissionService.supportsBatteryOptimization) return;
    if (!widget.sharingEnabled || widget.pending <= 0) return;
    final ignored = await _readIgnored();
    if (mounted) setState(() => _ignored = ignored);
  }

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(covariant BatteryOptimizationGuide oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sharingEnabled != widget.sharingEnabled ||
        oldWidget.pending != widget.pending) {
      _refresh();
    }
  }

  Future<void> _onSetup() async {
    await (widget.requestIgnore ??
        PermissionService.requestIgnoreBatteryOptimizations)();
    final ignored = await _readIgnored();
    if (mounted) setState(() => _ignored = ignored);
  }

  @override
  Widget build(BuildContext context) {
    if (!PermissionService.supportsBatteryOptimization) {
      return const SizedBox.shrink();
    }
    if (!widget.sharingEnabled || widget.pending <= 0) {
      return const SizedBox.shrink();
    }
    final ignored = _ignored;
    if (ignored == null || ignored) return const SizedBox.shrink();
    if (_dismissed) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text(
          '화면을 켜 둔 동안에만 꾸준히 올라가요',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '화면을 꺼도 신고가 계속 올라가려면 이 앱의 배터리 최적화를 꺼 주세요. '
            '끄지 않으면 화면을 꺼 둔 동안 전송이 멈출 수 있어요.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: _onSetup,
                child: const Text('설정하기'),
              ),
              TextButton(
                onPressed: () => setState(() => _dismissed = true),
                child: const Text('나중에'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
