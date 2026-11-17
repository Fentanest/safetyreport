// D309: 공유한 자료 삭제 요청의 결과를 확인하지 못해 공유가 멈춘 폰에서, 같은 삭제
// 요청을 다시 보낸다. 새 삭제 규칙이 아니다: 처음 요청과 같은
// [CommunityUploadHooks.requestDeletion] 순서(로컬 표시 → 중앙 삭제 → 성공이면 확정·적용)를
// 그대로 쓰고, 성공이면 게이트의 [CommunityGate.handleContributionsDeleted]까지 잇는다
// (2026-09-27 주석 처리된 설정 카드 `_delete`의 순서와 같다).
//
// 화면 조각은 `lib/widgets/deletion_retry_notice.dart`. "공유 새로 시작"(D274)도 삭제 대기
// 상태에서는 같은 함수·조각을 쓸 수 있게 떼어 두었다.
import 'dart:async';

import '../services/server_error_message.dart';
import 'capture/server_completed.dart' show deletionKeyPrefix;
import 'community_store.dart';
import 'diagnostics/runtime_diagnostics.dart';
import 'gate/community_account_client.dart';
import 'upload_hooks.dart';

/// 사용자 승인 문구(D309). 글자·띄어쓰기·문장부호를 바꾸지 않는다.
const deletionRetryNoticeText =
    "공유한 자료 삭제 요청의 결과를 확인하지 못해 공유를 멈췄어요. 아래 '삭제 요청 다시 보내기'를 눌러 주세요.";
const deletionRetryButtonText = '삭제 요청 다시 보내기';

/// 이 폰에 삭제 대기 표시(`deletion_pending:*`)가 있는가.
/// 읽지 못하면 null(모름) — 표시가 있다고 지어내지 않는다. 업로드 쪽은 읽기 실패를
/// 따로 "막음"으로 다룬다([deletionCleanupPending]).
Future<bool?> deletionMarkPresent({CommunityStore? store}) async {
  try {
    final s = store ?? await CommunityStore.open();
    final rows = await s.db.rawQuery(
      'SELECT 1 FROM meta WHERE substr(key,1,?)=? LIMIT 1',
      [deletionKeyPrefix.length, deletionKeyPrefix],
    );
    return rows.isNotEmpty;
  } catch (error) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      code: 'deletion_mark_unreadable',
      error: error,
    );
    return null;
  }
}

/// 삭제 요청 다시 보내기. 결과는 사용자에게 보일 문장(기존 승인 문구만)이다.
abstract final class DeletionRetry {
  static Future<String>? _running;

  /// 진행 중인 요청이 있으면 새로 보내지 않고 그 결과를 함께 기다린다(로컬 표시·적용
  /// 순서가 겹치지 않게).
  static Future<String> resend({
    required Future<String?> Function() accessToken,
    required Future<CommunityDeleteResult> Function(String accessToken)
    deleteContributions,
    required Future<bool> Function() handleContributionsDeleted,
  }) {
    return _running ??= _resend(
      accessToken: accessToken,
      deleteContributions: deleteContributions,
      handleContributionsDeleted: handleContributionsDeleted,
    ).whenComplete(() => _running = null);
  }

  static Future<String> _resend({
    required Future<String?> Function() accessToken,
    required Future<CommunityDeleteResult> Function(String accessToken)
    deleteContributions,
    required Future<bool> Function() handleContributionsDeleted,
  }) async {
    final token = await accessToken();
    if (token == null || token.isEmpty) {
      // 로그인이 없으면 보내지 않는다. 표시는 그대로 남고 업로드도 계속 막힌다.
      return kakaoSignInRequiredMessage;
    }
    try {
      final outcome = await CommunityUploadHooks.requestDeletion(
        () => deleteContributions(token),
      );
      var cleaned = true;
      if (outcome == 'done' || outcome == 'local_pending') {
        cleaned = await handleContributionsDeleted();
      }
      return deletionOutcomeMessage(outcome, cleaned: cleaned);
    } on CommunityAccountError catch (e) {
      // 중앙의 확실한 거절(4xx): 이번 요청이 남긴 표시만 지웠다(기존 규칙). 거절 사유를 보인다.
      return e.message;
    }
  }

  /// 시험 전용: 진행 중 표시를 지운다.
  static void resetForTest() => _running = null;
}
