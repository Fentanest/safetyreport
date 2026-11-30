import 'package:flutter/material.dart';

import '../community/gate/community_gate.dart';
import '../community/sharing/sharing_status.dart';

const sharingRepairGuidance =
    '이 휴대폰의 예전 공유 기록을 정리해야 공유를 이어 갈 수 있어요.';

bool deviceSharingChecking(GateState verdict) =>
    !verdict.canEnter &&
    verdict.state != 'sharing_unselected' &&
    verdict.state != 'mode_unselected' &&
    verdict.state != 'sharing_startup_unavailable' &&
    verdict.state != sharingRepairRequiredState &&
    sharingDecisionForBlockedGate(verdict.state) ==
        SharingServerDecision.unknown;

class DeviceSharingStatusBuilder extends StatelessWidget {
  const DeviceSharingStatusBuilder({
    super.key,
    required this.gate,
    required this.builder,
  });

  final CommunityGate? gate;
  final Widget Function(BuildContext, GateState) builder;

  @override
  Widget build(BuildContext context) {
    final current = gate;
    if (current == null) {
      return builder(
        context,
        const GateState(state: 'sharing_unselected', canEnter: false),
      );
    }
    return ListenableBuilder(
      listenable: current,
      builder: (context, _) {
        final status = current.deviceSharingVerdict;
        if (status is GateState) return builder(context, status);
        return FutureBuilder<GateState>(
          future: status,
          builder: (context, snapshot) => builder(
            context,
            (snapshot.connectionState == ConnectionState.done ? snapshot.data : null) ??
                const GateState(state: 'verification_required', canEnter: false),
          ),
        );
      },
    );
  }
}
