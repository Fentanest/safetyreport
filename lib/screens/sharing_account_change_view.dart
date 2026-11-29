import 'package:flutter/material.dart';

import '../community/campaign/control/legacy_adoption_intake.dart'
    show PendingAccountChangeFailure;
import '../community/gate/account_change_contract.dart';

const _unknownPrevious = '이전 아이디는 이 휴대폰에 남아 있지 않아요.';

String _masked(String username) {
  final letters = username.characters;
  return letters.length <= 2 ? '***' : '${letters.take(2).join()}***';
}

class PendingOfficialChangeView extends StatelessWidget {
  const PendingOfficialChangeView({
    super.key,
    this.result,
    this.previousUsername,
    this.currentUsername = '',
    this.localConnectionId,
    this.failure,
    this.checking = false,
    this.inquiryFailed = false,
    required this.check,
    required this.keep,
    required this.finish,
    required this.inquire,
  });

  final AccountChangeCheck? result;
  final String currentUsername;
  final String? previousUsername, localConnectionId;
  final PendingAccountChangeFailure? failure;
  final bool checking, inquiryFailed;
  final VoidCallback check, keep, finish, inquire;

  @override
  Widget build(BuildContext context) {
    final verdict = result;
    final message = switch ((failure, verdict)) {
      (PendingAccountChangeFailure.unavailable, _) =>
        '지금은 확인할 수 없어요. 잠시 뒤 다시 시도해 주세요.',
      (PendingAccountChangeFailure.invalid, _) ||
      (
        _,
        AccountChangeUnidentified(),
      ) => '이 휴대폰에서는 계정 변경을 마무리할 수 없어요. 문의해 주시면 확인해 드릴게요.',
      (_, SameAccountReady()) =>
        '기록을 확인해 보니 지금 로그인한 계정과 같아요. 공유한 신고를 그대로 두고 이 계정으로 계속할까요?',
      (_, AccountChangeAlreadyCompleted()) => '이전 계정으로 공유한 신고는 이미 정리됐어요.',
      (_, AccountChangeReady()) =>
        '이전 계정으로 지도에 공유한 신고를 지우고 그 계정의 공유 연결을 해제해요. 휴대폰에 저장된 신고와 지금 계정의 자료는 그대로 남아요.',
      _ => '이전에 사용한 지도 공유 기록을 확인해 주세요.',
    };
    final retry = failure == PendingAccountChangeFailure.unavailable;
    final canCheck = (verdict == null && failure == null) || retry;
    final sameAccount = verdict is SameAccountReady && failure == null;
    final canFinish = verdict is AccountChangeReady && failure == null;
    final canInquire =
        failure == PendingAccountChangeFailure.invalid ||
        (failure == null && verdict is AccountChangeUnidentified);

    return Scaffold(
      appBar: AppBar(
        title: Text(sameAccount ? '지도 공유 계속하기' : '안전신문고 계정 변경 마무리'),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Text(message),
            if (canFinish) ...[
              const SizedBox(height: 12),
              Text(
                previousUsername == null
                    ? _unknownPrevious
                    : '이전 아이디 ${_masked(previousUsername!)}',
              ),
              Text('지금 아이디 ${_masked(currentUsername)}'),
              for (final writer in verdict.activeWriters)
                if (writer.connectionId != localConnectionId)
                  Text(
                    '다른 휴대폰(${writer.deviceLabel})에서 이전 계정 공유가 켜져 있어요. 마무리하면 그 공유도 멈춰요.',
                  ),
            ],
            const SizedBox(height: 16),
            if (inquiryFailed) const Text('문의 코드를 받지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
            if (checking)
              const LinearProgressIndicator()
            else if (canCheck)
              FilledButton(
                onPressed: check,
                child: Text(retry ? '다시 시도' : '기록 확인하기'),
              )
            else if (sameAccount)
              FilledButton(onPressed: keep, child: const Text('이 계정으로 계속하기'))
            else if (canFinish)
              FilledButton(
                onPressed: finish,
                child: const Text('마무리하고 공유 계속하기'),
              )
            else if (canInquire)
              FilledButton(
                onPressed: inquire,
                child: Text(inquiryFailed ? '다시 시도' : '문의하기'),
              ),
            TextButton(
              onPressed: () => Navigator.maybePop(context),
              child: Text(canCheck || sameAccount || canFinish ? '나중에' : '닫기'),
            ),
          ],
        ),
      ),
    );
  }
}

class OfficialAccountChangeInquiryView extends StatelessWidget {
  const OfficialAccountChangeInquiryView({
    super.key,
    required this.code,
    required this.currentUsername,
    this.previousUsername,
    required this.copy,
    required this.openForm,
  });

  final String code, currentUsername;
  final String? previousUsername;
  final VoidCallback copy, openForm;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('계정 변경 문의')),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text(
            previousUsername == null
                ? _unknownPrevious
                : '이전 아이디 $previousUsername',
          ),
          Text('지금 아이디 $currentUsername'),
          const SizedBox(height: 16),
          const Text('공개 문의 양식에는 문의 코드, 기종, 앱 버전만 넣어요.'),
          SelectableText(code),
          OutlinedButton(onPressed: copy, child: const Text('복사')),
          FilledButton(onPressed: openForm, child: const Text('문의 양식 열기')),
          TextButton(
            onPressed: () => Navigator.maybePop(context),
            child: const Text('닫기'),
          ),
        ],
      ),
    ),
  );
}
