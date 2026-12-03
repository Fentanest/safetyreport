import 'package:flutter/material.dart';

import '../community/sharing_recovery_texts.dart';
import '../community/sharing_restart_state.dart';

class SharingSetupRestartNotice extends StatelessWidget {
  const SharingSetupRestartNotice({super.key, required this.onPressed});

  final VoidCallback? onPressed;

  static const proposal =
      '이 휴대폰에 남은 기록으로는 공유를 이어갈 수 없어요. 휴대폰에 저장한 신고는 그대로 두고 공유를 새로 시작할 수 있어요.';
  static const confirmation =
      '공유를 새로 시작할까요? 예전 공유 기록은 따로 보관해요. 휴대폰에 저장한 신고와 사진, 메모는 그대로예요. 다음에 앱을 열면 카카오로 다시 로그인하고 공유할 기기를 확인해 주세요. 다른 휴대폰에서 공유 중이면 이 휴대폰으로 옮길지 다시 물어봐요.';

  static Future<bool?> ask(BuildContext context) => showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      content: const Text(confirmation),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('취소'),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('새로 시작'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text(proposal),
      FilledButton(
        key: const Key('sharingSetupRestart'),
        onPressed: onPressed,
        child: const Text('공유 새로 시작'),
      ),
    ],
  );
}

/// 멈춘 공유 화면의 "공유 새로 시작" 안내 (D274-F2).
///
/// 판정은 하지 않는다. R2가 정한 [state]를 받아 승인된 글과 버튼만 그린다.
/// 파일을 쓰거나 서버를 부르지 않는다. 하는 일은 그리기와 [onConfirmRestart]
/// 부르기뿐이다. 이 위젯을 다른 화면에 끼워 넣는 일은 다른 작업자가 한다.
class SharingRestartNotice extends StatelessWidget {
  const SharingRestartNotice({
    super.key,
    required this.state,
    required this.onConfirmRestart,
  });

  final CommunityRestartState state;
  final Future<void> Function() onConfirmRestart;

  static const _textA =
      "이 휴대폰에서 공유를 이어갈 수 없어요. 저장된 신고는 그대로예요. '공유 새로 시작'을 누르면 공유를 처음부터 다시 준비해요.";
  static const _textB =
      '공유를 새로 시작할까요? 휴대폰에 저장된 신고는 지우지 않아요. 이전 공유 기록은 따로 보관만 하고 다시 쓰지 않아요. 새로 시작하면 카카오로 다시 로그인하고 공유를 다시 시작해야 해요. 같은 카카오 계정으로 연결하면 서버에 이미 올라간 신고는 다시 올라가지 않아요.';
  static const _textC =
      '앱을 완전히 종료한 뒤 다시 열면 새로 시작돼요. 그다음 지도 탭에서 카카오로 로그인하고 공유를 다시 시작해 주세요.';
  static const _textD = controlUnverifiableText;

  Future<void> _askConfirm(BuildContext context) {
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        content: const Text(_textB),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('취소'),
          ),
          TextButton(
            // R2(검수 P3 ①): 확인 기록 쓰기를 기다린다. 쓰기 실패는 [onConfirmRestart] 쪽(SharingRestartService.confirm)이
            // 상태(CommunityRestartConfirmFailed → 승인된 D273 둘째 문구)와 error 진단으로 보이고 던지지 않는다.
            onPressed: () async {
              Navigator.of(dialogContext).pop();
              await onConfirmRestart();
            },
            child: const Text('새로 시작'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    switch (state) {
      case CommunityRestartOffered():
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(_textA),
            FilledButton(
              onPressed: () => _askConfirm(context),
              child: const Text('공유 새로 시작'),
            ),
          ],
        );
      case CommunityRestartPendingRelaunch():
        return const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [Text(_textC)],
        );
      case CommunityRestartNotApplied():
        return const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [Text(_textD)],
        );
      case CommunityRestartRepeatedFailure():
        return const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [Text(_textD)],
        );
      case CommunityRestartConfirmFailed():
        return const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [Text(_textD)],
        );
      case CommunityRestartRequestUnreadable():
        return const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [Text(_textD)],
        );
      case CommunityRestartDeletionFirst():
        return const SizedBox.shrink();
    }
  }
}
