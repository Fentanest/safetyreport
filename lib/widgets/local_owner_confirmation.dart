import 'package:flutter/material.dart';

import '../services/local_owner/local_owner_identity.dart';

LocalOwnerInteraction localOwnerInteraction(BuildContext context) => (
  chooseMethod: (talkAvailable) async {
    if (!context.mounted) return null;
    return showDialog<KakaoLoginMethod>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('이 휴대폰 자료의 주인을 확인해 주세요.'),
        content: Text(
          talkAvailable
              ? '사용할 카카오 계정으로 로그인해 주세요.'
              : '이 휴대폰에서 카카오톡을 열 수 없어요. 카카오계정을 직접 입력해 주세요.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('취소'),
          ),
          if (talkAvailable)
            TextButton(
              onPressed: () => Navigator.pop(dialog, KakaoLoginMethod.talk),
              child: const Text('카카오톡으로 로그인'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, KakaoLoginMethod.account),
            child: const Text('카카오계정 직접 입력'),
          ),
        ],
      ),
    );
  },
  confirm: (account) async {
    if (!context.mounted) return LocalOwnerConfirmation.cancel;
    final profile = [?account.nickname, ?account.maskedEmail];
    return await showDialog<LocalOwnerConfirmation>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('이 카카오 계정을 자료 주인으로 사용할까요?'),
            content: Text(
              profile.isNotEmpty
                  ? profile.join('\n')
                  : '${account.method == KakaoLoginMethod.talk ? '카카오톡으로 로그인' : '카카오계정 직접 입력'}\n'
                        '앱 회원번호 ${account.memberId}',
            ),
            actions: [
              TextButton(
                onPressed: () =>
                    Navigator.pop(dialog, LocalOwnerConfirmation.cancel),
                child: const Text('취소'),
              ),
              TextButton(
                onPressed: () =>
                    Navigator.pop(dialog, LocalOwnerConfirmation.chooseAgain),
                child: const Text('다시 선택'),
              ),
              FilledButton(
                onPressed: () =>
                    Navigator.pop(dialog, LocalOwnerConfirmation.accept),
                child: const Text('이 계정을 자료 주인으로 사용'),
              ),
            ],
          ),
        ) ??
        LocalOwnerConfirmation.cancel;
  },
);
