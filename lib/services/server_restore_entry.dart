import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/report_provider.dart';
import '../services/app_prefs_keys.dart';
import '../services/local_db_service.dart';
import '../services/local_owner/direct_kakao_owner.dart';
import '../services/local_owner/local_owner_identity.dart' show LocalOwnerConfirmation;
import '../services/local_owner/restore_token_holder.dart';
import '../services/server_restore_client.dart';
import '../services/server_restore_service.dart';
import '../widgets/local_owner_confirmation.dart';
import '../widgets/sr_snack_bar.dart';
import '../community/gate/gate_state.dart' show datasetKeyForOfficialId;

/// 첫 실행 빈 DB 복원 제안(D550 §5.2 문구 그대로).
Future<bool> showServerRestoreOffer(BuildContext context) async {
  final accepted = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('서버에 백업된 신고를 받아올까요?'),
      content: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '이 계정의 서버 백업에서 신고 내역을 바로 가져올 수 있어요. '
            '처리 중·취하 신고와 별점, 사진 촬영 시각도 함께 복원돼요.',
          ),
          SizedBox(height: 12),
          Text(
            '첨부 사진 원본, 감시 목록, 직접 고친 값, 수동 중복 판정은 복원되지 않아요.',
            style: TextStyle(fontSize: 12, height: 1.5),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('건너뛰기'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('서버에서 받아오기'),
        ),
      ],
    ),
  );
  return accepted == true;
}

/// 기존 폰 복원 방식 선택(D547). 기본은 「없는 신고만 채우기」.
Future<ServerRestoreMode?> showServerRestoreModeChoice(BuildContext context) {
  return showDialog<ServerRestoreMode>(
    context: context,
    builder: (context) => SimpleDialog(
      title: const Text('서버 백업에서 복원'),
      children: [
        SimpleDialogOption(
          onPressed: () =>
              Navigator.of(context).pop(ServerRestoreMode.fillMissing),
          child: const Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('없는 신고만 채우기 (추천)'),
              SizedBox(height: 4),
              Text(
                '이 휴대폰에 없는 신고만 추가해요. 감시 목록, 직접 고친 값, '
                '수동 중복 판정, 아직 보내지 않은 신고는 그대로 지켜요.',
                style: TextStyle(fontSize: 12, height: 1.5),
              ),
            ],
          ),
        ),
        SimpleDialogOption(
          onPressed: () =>
              Navigator.of(context).pop(ServerRestoreMode.overwrite),
          child: const Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('통째로 덮어쓰기'),
              SizedBox(height: 4),
              Text(
                '이 휴대폰의 신고를 서버 백업으로 통째로 바꿔요.',
                style: TextStyle(fontSize: 12, height: 1.5),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

/// 「통째로 덮어쓰기」 최종 확인(D550 §5.2). 5종 건수를 그대로 보여 준다.
Future<bool> showServerRestoreOverwriteConfirm(
  BuildContext context,
  ServerRestorePreview preview,
) async {
  final accepted = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('통째로 덮어쓰기 전에 확인해 주세요'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('아래 항목은 덮어쓰기 뒤 사라져요.'),
          const SizedBox(height: 8),
          Text('• 감시 목록: ${preview.watchlistCount}건'),
          Text('• 직접 고친 값: ${preview.overrideCount}건'),
          Text('• 수동 중복 판정: ${preview.duplicateDecisionCount}건'),
          Text('• 서버에 없는 신고: ${preview.localOnlyReportCount}건'),
          Text('• 아직 서버에 보내지 않은 신고: ${preview.unsentReportCount}건'),
          const SizedBox(height: 12),
          const Text(
            "덮어쓰기 직전 상태는 따로 저장해 두므로, 설정의 '직전 상태로 되돌리기'로 복구할 수 있어요.",
            style: TextStyle(fontSize: 12, height: 1.5),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('취소'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('덮어쓰기'),
        ),
      ],
    ),
  );
  return accepted == true;
}

/// 기존 폰 `설정 > 데이터 관리`의 서버 복원 진입.
///
/// `/nonce` → 카카오 로그인(nonce 전달) → 선택한 방식으로 복원. id_token 은
/// 이 함수 안의 메모리 홀더에만 있고 끝나면 지운다.
Future<void> runExistingPhoneRestore(
  BuildContext context, {
  ReportProvider? provider,
}) async {
  final client = ServerRestoreClient.configured();
  if (client == null) {
    showSrSnack(
      context,
      restoreFailureMessage(ServerRestoreErrorKind.notConfigured),
      kind: SrSnackKind.error,
    );
    return;
  }
  final mode = await showServerRestoreModeChoice(context);
  if (mode == null || !context.mounted) return;
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final official = (prefs.getString(AppPrefsKeys.standaloneUsername) ?? '')
      .trim();
  if (!context.mounted) return;
  if (official.isEmpty) {
    showSrSnack(context, '안전신문고 로그인 정보를 찾지 못했어요.', kind: SrSnackKind.error);
    return;
  }
  final datasetKey = datasetKeyForOfficialId(official);
  final owner = DirectKakaoOwner.instance;
  final holder = RestoreTokenHolder();
  ServerRestoreNonce nonce;
  try {
    nonce = await client.requestNonce();
  } on ServerRestoreFailure catch (error) {
    if (context.mounted) {
      showSrSnack(context, restoreFailureMessage(error.kind), kind: SrSnackKind.error);
    }
    return;
  }
  if (!context.mounted) return;
  try {
    if (!context.mounted) return;
    final interaction = localOwnerInteraction(context);
    final candidate = await owner.authenticateCandidate(
      chooseMethod: interaction.chooseMethod,
      current: () => context.mounted,
      serverNonce: nonce.nonce,
    );
    if (candidate == null || !context.mounted) return;
    final decision = await interaction.confirm(candidate.account);
    if (decision != LocalOwnerConfirmation.accept || !context.mounted) return;
    final memberId = candidate.account.memberId;
    var verdict = await LocalDbService.checkOwner(memberId);
    if (verdict == 'empty') {
      verdict = await LocalDbService.adoptOwnerIfEmpty(memberId);
    }
    if (verdict != 'ok') {
      if (context.mounted) {
        showSrSnack(
          context,
          '지금 로그인한 카카오 계정은 이 휴대폰에 연결된 계정과 달라요. 연결된 카카오 계정으로 다시 로그인해 주세요.',
          kind: SrSnackKind.error,
        );
      }
      return;
    }
    holder.put(owner.takeLastLoginIdToken() ?? candidate.idToken);
    if (!context.mounted) return;
    final service = ServerRestoreService(client: client);
    await _runWithProgress(context, (onProgress) async {
      if (mode == ServerRestoreMode.overwrite) {
        final preview = await service.prepareOverwrite(
          datasetKey: datasetKey,
          idToken: holder,
          memberId: memberId,
          onProgress: onProgress,
        );
        if (!context.mounted) return;
        final confirmed = await showServerRestoreOverwriteConfirm(
          context,
          preview,
        );
        if (!confirmed) return;
        await service.commitOverwrite();
      } else {
        await service.restore(
          mode: mode,
          datasetKey: datasetKey,
          idToken: holder,
          memberId: memberId,
          onProgress: onProgress,
        );
      }
      await provider?.refreshAll();
      if (context.mounted) {
        showSrSnack(
          context,
          mode == ServerRestoreMode.fillMissing
              ? '서버 백업에서 없는 신고를 채웠어요.'
              : '서버 백업으로 복원했어요.',
          kind: SrSnackKind.success,
        );
      }
    });
  } on ServerRestoreFailure catch (error) {
    if (context.mounted) {
      showSrSnack(context, restoreFailureMessage(error.kind), kind: SrSnackKind.error);
    }
  } on DbBusyException catch (error) {
    if (context.mounted) {
      showSrSnack(context, error.message, kind: SrSnackKind.error);
    }
  } finally {
    holder.clear();
  }
}

Future<void> _runWithProgress(
  BuildContext context,
  Future<void> Function(RestoreProgress onProgress) body,
) async {
  final progress = ValueNotifier<(int, int?)>((0, null));
  if (!context.mounted) return;
  final dialog = showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => AlertDialog(
      content: ValueListenableBuilder<(int, int?)>(
        valueListenable: progress,
        builder: (context, value, _) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(restoreProgressText(value.$1, value.$2)),
          ],
        ),
      ),
    ),
  );
  try {
    await body((received, total) => progress.value = (received, total));
  } finally {
    if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
    progress.dispose();
    await dialog;
  }
}

String restoreProgressText(int received, int? total) => total == null
    ? '서버 백업에서 받아오는 중이에요 ($received건)'
    : '서버 백업에서 받아오는 중이에요 ($received/$total건)';
