import 'package:flutter/material.dart';

import '../services/community_auth_service.dart';
import 'community_card_parts.dart';

/// 로그인 후보는 화면에서 직접 확인한 뒤에만 저장한다.
/// 설정·온보딩·계정 복구가 같은 확인 동작을 사용한다.
class CommunityCandidateConfirmation extends StatefulWidget {
  const CommunityCandidateConfirmation({
    super.key,
    required this.service,
    this.enabled = true,
    this.run,
  });

  final CommunityAuthService service;
  final bool enabled;

  /// 계정 카드의 다른 작업도 함께 잠그는 실행기.
  final Future<void> Function(Future<void> Function() action)? run;

  @override
  State<CommunityCandidateConfirmation> createState() =>
      _CommunityCandidateConfirmationState();
}

class _CommunityCandidateConfirmationState
    extends State<CommunityCandidateConfirmation> {
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await (widget.run?.call(action) ?? action());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<CommunityAuthState>(
        valueListenable: widget.service.state,
        builder: (context, state, _) {
          final candidate = state.generalCandidate;
          if (candidate == null) {
            return const SizedBox.shrink();
          }
          final enabled = widget.enabled && !_busy;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const CommunityStatusLine(
                label: '계정 확인',
                tone: CommunityTone.attention,
              ),
              const SizedBox(height: 10),
              CommunityInfoRow(label: '로그인한 계정', value: candidate.displayName),
              if (candidate.isDifferentAccount) ...[
                const SizedBox(height: 8),
                CommunityNoticeBox(
                  icon: Icons.warning_amber_rounded,
                  tone: CommunityTone.danger,
                  text:
                      '지금 연결된 ${state.account?.displayName ?? '다른'} 계정이 '
                      '이 계정으로 바뀌어요.',
                ),
              ],
              if (state.notice != null) ...[
                const SizedBox(height: 8),
                Text(state.notice!),
              ],
              const SizedBox(height: 12),
              CommunityButtonBar(
                children: [
                  OutlinedButton(
                    onPressed: enabled
                        ? () => _run(
                            () => widget.service.cancelCandidate(
                              expected: candidate,
                            ),
                          )
                        : null,
                    child: const Text('취소'),
                  ),
                  FilledButton(
                    onPressed: enabled
                        ? () => _run(() async {
                            await widget.service.confirmCandidate(
                              expected: candidate,
                            );
                          })
                        : null,
                    child: const Text('이 계정으로 연결'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
          );
        },
      );
}
