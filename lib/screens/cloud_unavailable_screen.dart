import '../widgets/cloud_delay_banner.dart';
import 'package:flutter/material.dart';
import '../community/gate/community_gate.dart';

/// 클라우드 대조 실패는 기존 성공 캐시로 우회하지 않는다.
class CloudUnavailableScreen extends StatelessWidget {
  const CloudUnavailableScreen({super.key, required this.gate});
  final CommunityGate gate;

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ListenableBuilder(
              listenable: gate,
              builder: (context, _) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.cloud_off, size: 48),
                  const SizedBox(height: 20),
                  Text(
                    gate.notice ?? CommunityGate.cloudUnavailableMessage,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    '인터넷 연결을 확인한 뒤 다시 확인을 눌러 주세요. 자동으로도 다시 시도해요.',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 20),
                  CloudDelayBanner(gate: gate),
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: gate.isChecking || gate.serverWaitActive
                        ? null
                        : () => gate.retryCloud(),
                    child: const Text('다시 확인'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
