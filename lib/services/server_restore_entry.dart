import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;

import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/gate/community_gate.dart' show CommunityGate;
import '../providers/report_provider.dart';
import '../services/app_prefs_keys.dart';
import '../services/file_storage.dart' show DatabaseStorageBusy;
import '../services/local_db_service.dart';
import '../services/local_owner/direct_kakao_owner.dart';
import '../services/local_owner/local_owner_identity.dart';
import '../services/local_owner/owner_failure_report.dart';
import '../services/local_owner/restore_token_holder.dart';
import '../services/server_restore_client.dart';
import '../services/server_restore_service.dart';
import '../widgets/local_owner_confirmation.dart';
import '../widgets/sr_snack_bar.dart';
import '../community/gate/gate_state.dart' show datasetKeyForOfficialId;

/// 시험 전용: 지정하면 실제 로그인·복원 본문 대신 이 콜백을 실행한다.
/// 예기치 않은 예외가 스낵바·진단으로 처리되는지 위젯 시험으로 확인한다.
@visibleForTesting
Future<void> Function()? restoreRunOverride;

/// [restoreRunOverride] 가 도는 동안 진단에 남길 복원 단계.
/// 정하지 않으면(설정 경로에서 방식 선택 전) `other` 로 남는다.
@visibleForTesting
ServerRestoreMode? restoreRunOverridePhase;

/// 시험 전용: 설정 경로의 서버 복원 클라이언트를 바꿔 끼운다. 정하지 않으면
/// 빌드 설정으로 만든 실제 클라이언트를 쓴다.
@visibleForTesting
ServerRestoreClient? Function()? restoreClientOverride;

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

/// 「통째로 덮어쓰기」 최종 확인(D550 §5.2·이슈 182).
///
/// 서버에서 복원할 신고 건수(0건 경고·미확인 안내 포함)와 사라질 로컬 5종 건수를
/// 구분해 보여 준다.
Future<bool> showServerRestoreOverwriteConfirm(
  BuildContext context,
  ServerRestorePreview preview,
) async {
  final serverCount = preview.serverReportCount;
  final accepted = await showDialog<bool>(
    context: context,
    builder: (context) {
      final colorScheme = Theme.of(context).colorScheme;
      return AlertDialog(
        title: const Text('통째로 덮어쓰기 전에 확인해 주세요'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (serverCount != null) ...[
                Text(
                  '서버에서 복원할 신고: $serverCount건',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (serverCount == 0) ...[
                  const SizedBox(height: 6),
                  Text(
                    '서버에 백업된 신고가 없어 이 휴대폰의 신고가 모두 비워져요.',
                    style: TextStyle(
                      color: colorScheme.error,
                      fontWeight: FontWeight.w600,
                      height: 1.4,
                    ),
                  ),
                ],
              ] else
                Text(
                  '서버에서 복원할 신고 건수를 확인하지 못했어요.',
                  style: TextStyle(
                    color: colorScheme.error,
                    fontWeight: FontWeight.w600,
                    height: 1.4,
                  ),
                ),
              const Divider(height: 20),
              const Text('아래 항목은 덮어쓰기 뒤 사라져요.'),
              const SizedBox(height: 8),
              Text('• 감시 목록: ${preview.watchlistCount}건'),
              Text('• 직접 고친 값: ${preview.overrideCount}건'),
              Text('• 수동 중복 판정: ${preview.duplicateDecisionCount}건'),
              Text('• 서버에 없는 신고: ${preview.localOnlyReportCount}건'),
              Text('• 아직 서버에 보내지 않은 신고: ${preview.unsentReportCount}건'),
              const SizedBox(height: 12),
              const Text(
                "덮어쓰기 직전 상태는 따로 저장해 두므로, 설정의 '직전 DB 로 되돌리기'로 복구할 수 있어요.",
                style: TextStyle(fontSize: 12, height: 1.5),
              ),
            ],
          ),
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
      );
    },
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
  final override = restoreRunOverride;
  if (override != null) {
    await _runRestoreWithErrorHandling(
      context,
      phase: () => restoreRunOverridePhase?.name ?? 'other',
      body: override,
    );
    return;
  }
  ServerRestoreMode? mode;
  await _runRestoreWithErrorHandling(
    context,
    phase: () => mode?.name ?? 'other',
    body: () => _runExistingPhoneRestoreBody(
      context,
      provider: provider,
      onModeSelected: (selected) => mode = selected,
    ),
  );
}

/// 격리된 예전 자료를 서버 백업으로 통째로 덮어쓰는 복구 진입(이슈 182, D617).
///
/// 일반 설정 경로([runExistingPhoneRestore])와 달리 방식 선택(「없는 신고만
/// 채우기」)을 띄우지 않고 **항상 통째로 덮어쓰기만** 한다. 주인을 확인하지 못한
/// 자료와 서버 자료를 합치지 않기 위해서다. 확인 창에서 취소하거나 화면이 닫히면
/// 받아 둔 스테이징만 버리고 개인 DB·격리 표시는 그대로 둔다. 커밋이 성공한
/// 뒤에만 새 DB 주인 표식과 격리 해제를 방금 확인한 [memberId] 로 맞춘다.
///
/// 반환: 덮어쓰기까지 끝났으면 true. 취소·실패면 false(개인 DB·격리 표시 그대로).
Future<bool> runQuarantinedOverwriteRestore(
  BuildContext context, {
  ReportProvider? provider,
  CommunityGate? gate,
  String? officialUsername,
  DirectKakaoOwner? ownerIdentity,
  ServerRestoreClient? client,
  @visibleForTesting Future<bool> Function(String? kakaoId)? clearQuarantine,
  @visibleForTesting
  Future<bool> Function(LocalOwnerVerified verified)? acceptRestoreOwner,
  @visibleForTesting Future<int> Function()? countLiveReports,
}) async {
  final override = restoreRunOverride;
  if (override != null) {
    // 설정 경로의 시험 대체와 같은 오류 처리를 태운다.
    await _runRestoreWithErrorHandling(
      context,
      phase: () => restoreRunOverridePhase?.name ?? 'quarantine',
      body: override,
    );
    return false;
  }
  final resolved =
      client ?? restoreClientOverride?.call() ?? ServerRestoreClient.configured();
  if (resolved == null) {
    if (context.mounted) {
      showSrSnack(
        context,
        restoreFailureMessage(ServerRestoreErrorKind.notConfigured, isFresh: false),
        kind: SrSnackKind.error,
      );
    }
    return false;
  }
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final official = (prefs.getString(AppPrefsKeys.standaloneUsername) ?? '')
      .trim()
      .isNotEmpty
      ? prefs.getString(AppPrefsKeys.standaloneUsername)!.trim()
      : (officialUsername ?? '').trim();
  if (!context.mounted) return false;
  if (official.isEmpty) {
    showSrSnack(context, '안전신문고 로그인 정보를 찾지 못했어요.', kind: SrSnackKind.error);
    return false;
  }
  final owner = ownerIdentity ?? DirectKakaoOwner.instance;
  final datasetKey = datasetKeyForOfficialId(official);
  final holder = RestoreTokenHolder();
  var restored = false;
  try {
    await _runRestoreWithErrorHandling(
      context,
      phase: () => 'quarantine_overwrite',
      body: () async {
        // 1) `/nonce` → 직접 카카오 로그인 + 계정 확인. 확인 결과는 커밋이 끝난
        //    뒤에만 주인 표식으로 발행한다(취소·실패면 아무것도 바꾸지 않는다).
        final nonce = await resolved.requestNonce();
        if (!context.mounted) return;
        final result = await owner.verify(
          interaction: localOwnerInteraction(context),
          current: () => context.mounted,
          serverNonce: nonce.nonce,
        );
        if (!context.mounted) return;
        final LocalOwnerVerified verified;
        switch (result) {
          case LocalOwnerVerified():
            verified = result;
          case LocalOwnerCancelled():
            return;
          case LocalOwnerFailure(:final kind):
            if (context.mounted) {
              showSrSnack(
                context,
                reportOwnerFailure(kind),
                kind: SrSnackKind.error,
              );
            }
            return;
        }
        final memberId = verified.memberId;
        // 다중 페이지 401 재인증은 새 카카오 확인을 하므로 첫 확인(`verified`)이
        // 무효가 된다. 커밋 뒤 표식은 마지막으로 확인된 결과로 맞춘다(D613).
        var latestVerified = verified;
        // id_token 은 이 함수의 메모리 홀더에만 두고 prepareOverwrite 가 쓰고 지운다.
        final idToken = owner.takeLastLoginIdToken();
        if (idToken == null || idToken.isEmpty) {
          if (context.mounted) {
            showSrSnack(
              context,
              '카카오 계정을 다시 확인해야 서버 백업을 받아올 수 있어요.',
              kind: SrSnackKind.error,
            );
          }
          return;
        }
        holder.put(idToken);
        final service = ServerRestoreService(client: resolved);
        // 401 만료 재인증. 새 nonce 로 카카오 확인을 다시 하고, 같은 번호일 때만
        // 마지막 확인 결과를 갱신한다. 커밋 뒤 표식도 이 최신 결과로 남긴다.
        Future<String?> reauth() async {
          if (!context.mounted) return null;
          try {
            final nextNonce = await resolved.requestNonce();
            if (!context.mounted) return null;
            final next = await owner.verify(
              interaction: localOwnerInteraction(context),
              current: () => context.mounted,
              serverNonce: nextNonce.nonce,
            );
            if (next is LocalOwnerVerified &&
                next.memberId == verified.memberId) {
              latestVerified = next;
              return owner.takeLastLoginIdToken();
            }
            DirectKakaoOwner.clearLastLoginIdToken();
            return null;
          } on ServerRestoreFailure {
            DirectKakaoOwner.clearLastLoginIdToken();
            return null;
          }
        }
        // 2) 항상 overwrite 만 한다. 방식 선택 창은 띄우지 않는다.
        final preview = await runWithRestoreProgress(
          context,
          (onProgress) => service.prepareOverwrite(
            datasetKey: datasetKey,
            idToken: holder,
            memberId: memberId,
            reauth: reauth,
            onProgress: onProgress,
          ),
        );
        if (!context.mounted) {
          await service.discardStaging();
          return;
        }
        final confirmed = await showServerRestoreOverwriteConfirm(
          context,
          preview,
        );
        if (!confirmed || !context.mounted) {
          // 확인을 취소하면 받아 둔 스테이징을 즉시 버린다(개인 DB·격리 표시 그대로).
          await service.discardStaging();
          return;
        }
        // 3) 커밋은 기존 「통째로 덮어쓰기」와 같은 함수를 그대로 탄다
        //    (직전 개인 DB 를 `.before_import.<ms>.bak` 로 남긴다).
        await runWithRestoreProgress(context, (_) => service.commitOverwrite());
        // 4) 커밋 뒤 후처리를 2단계로 나눠 보호한다.
        //    단계 A: 격리 해제·주인 표식 마무리. 실패하면 restored=false 를 유지해
        //    SetupScreen 의 복구·재로그인 경로를 숨기지 않는다.
        final confirmedOwner = latestVerified;
        try {
          await (clearQuarantine ?? LocalDbService.clearQuarantineIfOwnerMatches)(
            confirmedOwner.memberId,
          );
        } catch (error) {
          RuntimeDiagnostics.restoreFailure(
            code: 'restore_post_commit_failed',
            phase: 'post_commit_owner',
            error: error,
          );
          if (context.mounted) {
            showSrSnack(
              context,
              '서버 백업으로 복원했지만 계정 확인 마무리에 실패했어요. 다시 로그인해 주세요.',
              kind: SrSnackKind.error,
            );
          }
          return;
        }
        try {
          if (acceptRestoreOwner != null) {
            await acceptRestoreOwner(confirmedOwner);
          } else {
            await owner.acceptForRestore(
              confirmedOwner,
              current: () async => context.mounted,
            );
          }
        } catch (error) {
          RuntimeDiagnostics.restoreFailure(
            code: 'restore_post_commit_failed',
            phase: 'post_commit_owner',
            error: error,
          );
          if (context.mounted) {
            showSrSnack(
              context,
              '서버 백업으로 복원했지만 계정 확인 마무리에 실패했어요. 다시 로그인해 주세요.',
              kind: SrSnackKind.error,
            );
          }
          return;
        }
        //    단계 B: 단계 A 가 모두 끝나 복원이 확정된 뒤의 비핵심 조회·UI 갱신.
        //    여기서 예외가 나도 복원 성공과 진단 기록을 보존하고 오류 스낵바를 띄우지 않는다.
        restored = true;
        int? total;
        try {
          total = await (countLiveReports ?? service.liveReportCount)();
        } catch (error) {
          RuntimeDiagnostics.restoreFailure(
            code: 'restore_post_commit_failed',
            phase: 'post_commit_count',
            error: error,
          );
        }
        if (context.mounted) {
          showSrSnack(
            context,
            total == 0 ? '서버에 보관된 백업 신고가 없어요.' : '서버 백업으로 복원했어요.',
            kind: SrSnackKind.success,
          );
        }
        try {
          await provider?.refreshAll();
        } catch (error) {
          RuntimeDiagnostics.restoreFailure(
            code: 'restore_post_commit_failed',
            phase: 'post_commit_refresh',
            error: error,
          );
        }
        try {
          await gate?.refreshNow();
        } catch (error) {
          RuntimeDiagnostics.restoreFailure(
            code: 'restore_post_commit_failed',
            phase: 'post_commit_refresh',
            error: error,
          );
        }
      },
    );
  } finally {
    // 취소·실패를 포함해 이 화면을 떠나면 복원 자격을 남기지 않는다.
    holder.clear();
    DirectKakaoOwner.clearLastLoginIdToken();
  }
  return restored;
}

/// 복원 본문과 시험 대체 경로가 **같은** 예외 처리 한 벌을 타게 한다.
/// `ServerRestoreFailure`·`DbBusyException`은 기존 문구를 유지하고,
/// `DatabaseStorageBusy`·그 밖 예외는 닫힌 진단과 오류 스낵바로 표면화한다.
Future<void> _runRestoreWithErrorHandling(
  BuildContext context, {
  required String Function() phase,
  required Future<void> Function() body,
}) async {
  try {
    await body();
  } on ServerRestoreFailure catch (error) {
    if (context.mounted) {
      showSrSnack(
        context,
        restoreFailureMessage(error.kind, isFresh: false),
        kind: SrSnackKind.error,
      );
    }
  } on DbBusyException catch (error) {
    if (context.mounted) {
      showSrSnack(context, error.message, kind: SrSnackKind.error);
    }
  } on DatabaseStorageBusy catch (error) {
    // 조용히 끝내지 않는다. 진단은 화면이 사라졌어도 남긴다.
    RuntimeDiagnostics.restoreFailure(
      code: 'restore_storage_busy',
      phase: phase(),
      error: error,
    );
    if (context.mounted) {
      showSrSnack(
        context,
        '다른 작업이 끝난 뒤 다시 시도해 주세요.',
        kind: SrSnackKind.error,
      );
    }
  } catch (error) {
    // PlatformException·FileSystemException·StateError 등 예기치 않은 예외도
    // 복원 잠금만 풀고 조용히 사라지지 않게 한다.
    RuntimeDiagnostics.restoreFailure(
      code: 'restore_unexpected_error',
      phase: phase(),
      error: error,
    );
    if (context.mounted) {
      showSrSnack(
        context,
        restoreUnexpectedErrorMessage(error, isFresh: false),
        kind: SrSnackKind.error,
      );
    }
  }
}

/// 포괄 `catch` 가 보여 줄 안내 문구. 예외 원문·경로·개인정보는 드러내지 않고
/// 닫힌 분류만 고른다.
///
/// - 서버·네트워크 오류: 첫 실행 제안이면 건너뛰기 안내, 설정 경로면 재시도 안내.
/// - 휴대폰 저장 오류: 휴대폰 저장 실패 안내.
/// - 그 밖의 처리 오류: 복원 자료 처리 실패 안내.
String restoreUnexpectedErrorMessage(Object error, {required bool isFresh}) {
  if (error is SocketException ||
      error is TimeoutException ||
      error is HttpException ||
      error is http.ClientException) {
    return isFresh
        ? restoreFailureMessage(ServerRestoreErrorKind.serviceUnavailable)
        : '지금은 서버와 연결하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
  }
  if (error is FileSystemException ||
      error is DatabaseException ||
      (error is PlatformException && _isStoragePlatformError(error))) {
    return '휴대폰에 자료를 저장하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
  }
  return '복원 자료를 처리하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
}

/// 휴대폰 저장(파일·DB) 실패로 확정되는 플랫폼 오류만 고른다.
bool _isStoragePlatformError(PlatformException error) {
  if (const {
    'FILE_STORAGE',
    'DATABASE_BUSY',
    'DATABASE_ACCESS',
    'STORAGE_ERROR',
  }.contains(error.code)) {
    return true;
  }
  final details = error.details;
  if (details is Map) {
    final method = details['method'];
    if (method is String) {
      return method.startsWith('db') ||
          method == 'removePrivate' ||
          method == 'movePrivate';
    }
  }
  return false;
}

Future<void> _runExistingPhoneRestoreBody(
  BuildContext context, {
  ReportProvider? provider,
  required void Function(ServerRestoreMode) onModeSelected,
}) async {
  final client =
      restoreClientOverride?.call() ?? ServerRestoreClient.configured();
  if (client == null) {
    showSrSnack(
      context,
      restoreFailureMessage(ServerRestoreErrorKind.notConfigured, isFresh: false),
      kind: SrSnackKind.error,
    );
    return;
  }
  final mode = await showServerRestoreModeChoice(context);
  if (mode == null || !context.mounted) return;
  onModeSelected(mode);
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
      showSrSnack(context, restoreFailureMessage(error.kind, isFresh: false), kind: SrSnackKind.error);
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
    Future<String?> reauth() => _reauthForRestore(
      context,
      client: client,
      owner: owner,
      expectedMemberId: memberId,
    );
    if (mode == ServerRestoreMode.overwrite) {
      // 진행 대화상자를 닫은 뒤에 확인 대화상자를 띄운다(겹침 방지).
      final preview = await runWithRestoreProgress(
        context,
        (onProgress) => service.prepareOverwrite(
          datasetKey: datasetKey,
          idToken: holder,
          memberId: memberId,
          reauth: reauth,
          onProgress: onProgress,
        ),
      );
      if (!context.mounted) {
        await service.discardStaging();
        return;
      }
      final confirmed = await showServerRestoreOverwriteConfirm(context, preview);
      if (!confirmed || !context.mounted) {
        // 확인을 취소하면 받아 둔 스테이징을 즉시 버린다(개인 DB 는 그대로).
        await service.discardStaging();
        return;
      }
      await runWithRestoreProgress(context, (_) => service.commitOverwrite());
      final total = await service.liveReportCount();
      if (context.mounted) {
        showSrSnack(
          context,
          total == 0 ? '서버에 보관된 백업 신고가 없어요.' : '서버 백업으로 복원했어요.',
          kind: SrSnackKind.success,
        );
      }
    } else {
      final outcome = await runWithRestoreProgress(
        context,
        (onProgress) => service.restore(
          mode: mode,
          datasetKey: datasetKey,
          idToken: holder,
          memberId: memberId,
          reauth: reauth,
          onProgress: onProgress,
        ),
      );
      if (context.mounted) {
        showSrSnack(
          context,
          outcome.restored == 0
              ? '새로 채울 신고가 없어요.'
              : '서버 백업에서 없는 신고를 채웠어요.',
          kind: SrSnackKind.success,
        );
      }
    }
    await provider?.refreshAll();
  } finally {
    holder.clear();
    DirectKakaoOwner.clearLastLoginIdToken();
  }
}

/// 다중 페이지 401 만료 시 `/nonce` → 카카오 로그인(nonce)로 새 id_token 을 받는다.
/// 취소·실패·다른 계정이면 null(복원 취소).
Future<String?> _reauthForRestore(
  BuildContext context, {
  required ServerRestoreClient client,
  required DirectKakaoOwner owner,
  required String expectedMemberId,
}) async {
  if (!context.mounted) return null;
  try {
    final nonce = await client.requestNonce();
    if (!context.mounted) return null;
    final interaction = localOwnerInteraction(context);
    final candidate = await owner.authenticateCandidate(
      chooseMethod: interaction.chooseMethod,
      current: () => context.mounted,
      serverNonce: nonce.nonce,
    );
    if (candidate == null || !context.mounted) return null;
    final decision = await interaction.confirm(candidate.account);
    if (decision != LocalOwnerConfirmation.accept ||
        candidate.account.memberId != expectedMemberId) {
      DirectKakaoOwner.clearLastLoginIdToken();
      return null;
    }
    return owner.takeLastLoginIdToken() ?? candidate.idToken;
  } on ServerRestoreFailure {
    return null;
  }
}

Future<T> runWithRestoreProgress<T>(
  BuildContext context,
  Future<T> Function(RestoreProgress onProgress) body,
) async {
  final progress = ValueNotifier<(int, int?)>((0, null));
  if (!context.mounted) {
    throw const ServerRestoreFailure(ServerRestoreErrorKind.cancelled);
  }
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
    return await body((received, total) => progress.value = (received, total));
  } finally {
    if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
    progress.dispose();
    await dialog;
  }
}

String restoreProgressText(int received, int? total) => total == null
    ? '서버 백업에서 받아오는 중이에요 ($received건)'
    : '서버 백업에서 받아오는 중이에요 ($received/$total건)';
