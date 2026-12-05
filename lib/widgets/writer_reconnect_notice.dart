import 'package:flutter/material.dart';

import '../community/community_wiring.dart';
import '../community/gate/community_gate.dart';

/// The onboarding and rebuild actions share the same explicit confirmation.
Future<bool?> confirmWriterTakeover(
  BuildContext context,
  CommunityGate gate, {
  void Function(TakeoverOutcome outcome)? onOutcome,
}) async {
  final generation = gate.generation;
  final expected = await gate.prepareTakeoverTarget();
  if (!context.mounted || generation != gate.generation) return null;
  if (expected == null) return false;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('이 휴대폰으로 공유를 옮길까요?'),
      content: const Text('옮기면 다른 휴대폰의 신고 공유가 멈추고 이 휴대폰에서 이어서 보내요.'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog, false),
          child: const Text('취소'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialog, true),
          child: const Text('옮기기'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted || gate.generation != generation) {
    return null;
  }
  final outcome = await gate.requestTakeoverOutcome(
    expected: expected,
    confirmationCurrent: () async => context.mounted,
  );
  onOutcome?.call(outcome);
  return outcome == TakeoverOutcome.succeeded;
}

/// 옮기기 실패 안내. 서버가 요청을 받은 뒤라 결과를 모를 때(ambiguousAfterSend)는
/// notice가 비어 있어도 「못했어요」가 아니라 확인 중으로 말한다.
String takeoverFailureText(
  TakeoverOutcome? outcome,
  CommunityGate gate,
  String fallback,
) => outcome == TakeoverOutcome.ambiguousAfterSend
    ? takeoverCheckingMessage
    : gate.notice ?? fallback;

/// Shared by settings, the upload panel and dashboard. No action is performed
/// until the user accepts the device-switch explanation.
class WriterReconnectNotice extends StatefulWidget {
  const WriterReconnectNotice({super.key, this.gate});
  final CommunityGate? gate;
  static const message = '다른 휴대폰에서 공유를 시작했어요. 이 휴대폰에서 올리려면 다시 연결해 주세요.';
  static const button = '이 휴대폰에서 다시 연결';
  static const conflictMessage =
      '다른 휴대폰에서 공유하고 있어요. 이 휴대폰으로 보내려면 공유할 기기를 바꿔 주세요.';
  static const switchButton = '이 기기로 전환';

  @override
  State<WriterReconnectNotice> createState() => _WriterReconnectNoticeState();
}

class _WriterReconnectNoticeState extends State<WriterReconnectNotice> {
  bool _busy = false;
  String? _error;

  bool _needsWriter(CommunityGate gate) =>
      gate.writerConflict != null ||
      gate.writerSuperseded ||
      gate.reconnectPreparationFailed;

  Future<void> _retryRegistration(CommunityGate gate) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await gate.retryWriterRegistration();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reconnect(CommunityGate gate) async {
    if (_busy || gate.takingOver) return;
    final generation = gate.generation;
    final conflict = !gate.writerSuperseded && gate.writerConflict != null;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final expected = await gate.prepareTakeoverTarget();
      if (!mounted || gate.generation != generation) return;
      if (expected == null) {
        setState(() => _error = gate.notice ?? '공유 상태를 다시 확인해 주세요.');
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(conflict ? '공유할 휴대폰 바꾸기' : WriterReconnectNotice.button),
          content: Text(
            conflict
                ? '기기를 바꾸면 다른 휴대폰의 신고 공유가 멈춰요. 이 휴대폰에서 공유를 이어 가요.'
                : '다시 연결하면 다른 휴대폰의 업로드가 멈춰요. 이 휴대폰에 저장된 신고는 지우지 않고 공유를 이어 가요.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('취소'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(
                conflict ? WriterReconnectNotice.switchButton : '다시 연결',
              ),
            ),
          ],
        ),
      );
      if (confirmed != true ||
          !mounted ||
          !_needsWriter(gate) ||
          gate.generation != generation) {
        return;
      }
      final outcome = await gate.requestTakeoverOutcome(
        expected: expected,
        confirmationCurrent: () async => mounted && _needsWriter(gate),
      );
      if (outcome != TakeoverOutcome.succeeded && mounted) {
        setState(
          () => _error = gate.reconnectPreparationFailed
              ? null
              : takeoverFailureText(
                  outcome,
                  gate,
                  '다시 연결하지 못했어요. 잠시 뒤 다시 눌러 주세요.',
                ),
        );
      }
    } catch (_) {
      if (mounted) setState(() => _error = '다시 연결하지 못했어요. 잠시 뒤 다시 눌러 주세요.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final injected = widget.gate;
    if (injected != null) return _buildFor(injected);
    // 시작 때 홈이 게이트 연결보다 먼저 그려져도, 게이트가 붙는 순간 다시 그린다.
    return ValueListenableBuilder<CommunityGate?>(
      valueListenable: CommunityWiring.installedGate,
      builder: (context, gate, _) =>
          gate == null ? const SizedBox.shrink() : _buildFor(gate),
    );
  }

  Widget _buildFor(CommunityGate gate) {
    return ListenableBuilder(
      listenable: gate,
      builder: (context, _) {
        if (!_needsWriter(gate) || !gate.isStandalone) {
          return const SizedBox.shrink();
        }
        final conflict = !gate.writerSuperseded && gate.writerConflict != null;
        return Semantics(
          liveRegion: true,
          child: Card(
            color: Theme.of(context).colorScheme.secondaryContainer,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    gate.reconnectPreparationFailed
                        ? CommunityGate.reconnectPreparationMessage
                        : conflict
                        ? WriterReconnectNotice.conflictMessage
                        : WriterReconnectNotice.message,
                  ),
                  if (_error != null) Text(_error!),
                  TextButton(
                    onPressed: _busy || gate.takingOver
                        ? null
                        : () => _reconnect(gate),
                    child: Text(
                      conflict
                          ? WriterReconnectNotice.switchButton
                          : WriterReconnectNotice.button,
                    ),
                  ),
                  if (gate.writerConflict != null)
                    TextButton(
                      onPressed: _busy || gate.takingOver
                          ? null
                          : () => _retryRegistration(gate),
                      child: const Text('공유 상태 다시 확인'),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
