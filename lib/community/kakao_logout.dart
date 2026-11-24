import 'package:flutter/material.dart';

import '../services/community_auth_service.dart';
import '../services/file_storage.dart' show DatabaseStorageBusy;
import '../services/local_db_service.dart';
import '../services/local_owner/local_owner_identity.dart' show sameLocalOwner;
import 'gate/community_gate.dart';
import '../widgets/sr_snack_bar.dart';

/// 카카오 로그아웃 = 이 기기의 신고 자료 삭제 (2026-09-27 사용자 결정, PC `POST /settings/community/logout` 과 같은 규칙).
///
/// - 카카오 로그인은 필수다. 로그인만 푸는 "연결 해제"는 쓰지 않는다(주석 처리).
/// - Standalone(데모 제외)만 자료를 지운다. 남기는 것은 감시목록·지오코딩 캐시([LocalDbService.wipeReportData]).
/// - 다른 계정 자료와 주인을 읽지 못한 자료는 보호한다. 후자는 영속 보호 표시를 먼저 남기고 세션만 닫는다.
/// - 동기화·지도 변환 중이면 아무것도 지우지 않고 로그인도 그대로 둔다.
class KakaoLogout {
  KakaoLogout._();

  /// 주인 표시를 읽지 못하면 예외. 확인 창은 자료를 보호하고 세션만 닫는 복구 경로를 제공한다.
  ///
  /// 로컬 주인(직접 확인 번호)으로 판정한다. 206 세션은 쓰지 않는다(D210).
  /// - 주인을 알 수 없으면 throw한다 → 호출자는 지우지 않고 세션만 닫는다.
  /// - 주인은 아는데 로그인을 확인하지 못하면 throw한다 → 같은 보호 경로.
  ///   (예전에는 이 경우 지우는 쪽으로 기울었다. 고침.)
  /// - 주인이 없으면 true를 돌려준다(기존 동작 유지).
  static Future<bool> wipesData({
    required CommunityGate? gate,
    required CommunityAuthService auth,
    Future<String?> Function()? dbOwner,
    Future<String?> Function()? localKakao,
  }) async {
    if (gate != null && !gate.isWriter) return false;
    final owner = await (dbOwner ?? LocalDbService.dbOwner)();
    final kakao = await (localKakao ?? LocalDbService.currentKakaoId)();
    if (owner != null && kakao == null) {
      throw StateError('local owner unverified');
    }
    return !(owner != null && kakao != null && owner != kakao);
  }

  /// 확인 창 → (자료 삭제) → 카카오 로그아웃. 로그아웃했으면 true.
  /// [wipe] 는 시험용 주입(기본 [LocalDbService.wipeReportData]).
  static Future<bool> confirmAndRun(
    BuildContext context, {
    required CommunityGate? gate,
    required CommunityAuthService auth,
    Future<String?> Function()? dbOwner,
    Future<void> Function(String reason)? wipe,
    Future<void> Function()? afterWipe,
  }) async {
    bool wipes;
    var preserveUnverified = false;
    try {
      wipes = await wipesData(gate: gate, auth: auth, dbOwner: dbOwner);
    } catch (_) {
      wipes = false;
      preserveUnverified = true;
    }
    if (!context.mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('카카오 로그아웃'),
        content: Text(
          preserveUnverified
              ? '이 휴대폰의 신고가 누구 것인지 확인하지 못했어요. 신고는 그대로 두고 카카오 계정에서만 로그아웃해요. '
                    '다시 로그인해도 누구 것인지 확인되기 전에는 신고를 열거나 공유하지 않아요.'
              : wipes
              ? '로그아웃하면 이 휴대폰에 저장된 신고가 모두 지워져요. '
                    '다시 로그인하면 안전신문고에서 신고를 처음부터 다시 불러와야 해요(감시 목록은 남아요).'
              : '카카오 계정에서 로그아웃해요. 다시 로그인하기 전까지 앱을 쓸 수 없어요.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          FilledButton(
            style: wipes
                ? FilledButton.styleFrom(
                    backgroundColor: Theme.of(ctx).colorScheme.error,
                    foregroundColor: Theme.of(ctx).colorScheme.onError,
                  )
                : null,
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(wipes ? '지우고 로그아웃' : '로그아웃'),
          ),
        ],
      ),
    );
    if (ok != true) return false;
    final error = await run(
      gate: gate,
      auth: auth,
      wipes: wipes,
      preserveUnverified: preserveUnverified,
      wipe: wipe,
      afterWipe: afterWipe,
    );
    if (error != null && context.mounted) {
      showSrSnack(context, error, kind: SrSnackKind.error);
    }
    return error == null;
  }

  /// 로그아웃 실행. 실패(지우지 못함)면 사용자에게 보일 문장, 성공이면 null.
  static Future<String?> run({
    required CommunityGate? gate,
    required CommunityAuthService auth,
    required bool wipes,
    bool preserveUnverified = false,
    Future<void> Function(String reason)? wipe,
    Future<void> Function()? afterWipe,
  }) async {
    if (preserveUnverified) {
      try {
        await LocalDbService.quarantineUnverifiedOwner();
      } catch (_) {
        return '신고를 보관 상태로 바꾸지 못했어요. 저장 공간을 확인한 뒤 다시 시도하세요.';
      }
    }
    if (wipes) {
      try {
        await (wipe ?? (r) => LocalDbService.wipeReportData(r))('kakao_logout');
      } on DbBusyException catch (e) {
        return e.message;
      } on DatabaseStorageBusy catch (e) {
        // 언제 풀릴지 약속하지 않는다(남은 연결은 실제로 닫힐 때까지 남는다).
        return '신고를 지우지 못해 로그아웃하지 않았어요. $e';
      } catch (_) {
        return '신고를 지우지 못해 로그아웃하지 않았어요. 잠시 뒤 다시 시도하세요.';
      }
      try {
        await afterWipe?.call();
      } catch (_) {}
    }
    gate?.invalidate('logout');
    try {
      await auth.disconnect();
    } catch (_) {
      return '카카오 로그인 정보를 지우지 못했어요. 다시 시도해 주세요. 신고는 그대로 남아 있어요.';
    }
    gate?.invalidate('logout');
    return null;
  }

  /// 이 기기의 신고 자료가 다른 카카오 계정 것일 때(게이트 `db_owner_mismatch`): 그 자료를 지우고 지금 계정으로 시작한다.
  static Future<String?> adopt({
    required CommunityGate gate,
    required CommunityAuthService auth,
    Future<String?> Function()? localKakao,
    Future<void> Function(String reason, String owner)? wipe,
    Future<void> Function()? afterWipe,
  }) async {
    if (gate.state.state != 'db_owner_mismatch') return '지금은 이 작업을 할 수 없어요.';
    final String? kakao, confirmed;
    try {
      kakao = await auth.currentKakaoId();
      confirmed = await (localKakao ?? LocalDbService.currentKakaoId)();
    } catch (_) {
      return '카카오 계정을 확인하지 못했어요. 잠시 뒤 다시 시도하세요.';
    }
    if (kakao == null) return '카카오 로그인이 필요해요.';
    if (!sameLocalOwner(kakao, confirmed)) {
      return '자료 주인으로 확인한 카카오 계정으로 로그인해 주세요.';
    }
    try {
      await (wipe ?? (r, o) => LocalDbService.wipeReportData(r, thenOwner: o))(
        'db_owner_adopt',
        confirmed!,
      );
    } on DbBusyException catch (e) {
      return e.message;
    } on ForeignDatabaseException catch (e) {
      return e.message;
    } on DatabaseStorageBusy catch (e) {
      return '신고를 지우지 못했어요. $e';
    } catch (_) {
      return '신고를 지우지 못했어요. 잠시 뒤 다시 시도하세요.';
    }
    try {
      await afterWipe?.call();
    } catch (_) {}
    gate.invalidate('db_owner_adopt');
    await gate.refreshNow();
    return null;
  }
}
