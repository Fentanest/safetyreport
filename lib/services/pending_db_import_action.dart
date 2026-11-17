import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import 'app_prefs_keys.dart';
import 'local_db_service.dart';
import 'local_owner/local_owner_identity.dart';
import 'prepared_db_imports.dart';

/// SettingsScreen 이 모드 전환 시 SetupScreen 에 넘기는 임시 액션.
///
/// 이전에는 `'convert:<path>'` / `'copy:<path>'` 같은
/// 문자열 포맷을 두 화면이 각자 파싱했다. 이 클래스가 단일 source of truth.
///
/// D178: only a single app-format backup can be applied. Legacy convert:
/// stays decodable so users can see the refusal and explicitly discard it.
sealed class PendingDbImportAction {
  const PendingDbImportAction();

  /// 적용 결과 사람용 메시지 (성공 시 SnackBar 본문). null 이면 호출부가 메시지 안 띄움.
  ///
  /// [ticket]은 직전 직접 확인의 일회용 티켓이다. FLOW가 verifyForImport로
  /// 받아서 넘긴다. 없거나 무효하면 진입이 거절된다.
  Future<String?> apply({required ImportOwnerTicket? ticket});

  /// 테스트에서 실제 DB 교체 대신 쓰는 적용 함수. null 이면 [apply].
  @visibleForTesting
  static Future<String?> Function(PendingDbImportAction action)? applyOverride;

  @visibleForTesting
  static Future<void> Function(PendingDbImportAction action)? validateOverride;

  Future<void> validate() => LocalDbService.validateBackupFiles([path]);

  static Future<String?> _runApply(
    PendingDbImportAction action, {
    required ImportOwnerTicket? ticket,
  }) {
    // 티켓 없이는 override든 실제 적용이든 돌지 않는다: 취소·만료·분실이면
    // 진입부터 typed 거절로 onFailure(보류·다시 묻기)로 간다.
    if (ticket == null) {
      throw ForeignDatabaseException(
        '카카오 로그인을 확인하지 못해 DB를 가져올 수 없어요. 다시 로그인한 뒤 시도해 주세요.',
      );
    }
    return PreparedDbImports.applying(
      action.path,
      () => (applyOverride ?? (a) => a.apply(ticket: ticket))(action),
    );
  }

  String encode();

  /// 가져올 파일 경로. 실패 안내와 명시적 폐기를 위해 과거 경로도 보존한다.
  String get path;

  static PendingDbImportAction? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    if (raw.startsWith('convert:')) {
      return ConvertServerDbAction(raw.substring('convert:'.length));
    }
    if (raw.startsWith('copy:')) {
      return CopyMobileBackupAction(raw.substring('copy:'.length));
    }
    if (raw.startsWith('file:')) {
      return DetectAndApplyDbFileAction(raw.substring('file:'.length));
    }
    return null;
  }

  /// 저장된 대기 작업을 읽는다. 지우지 않는다 — 적용에 성공하거나 사용자가 버릴 때만 지운다(SQ-B03).
  static Future<PendingDbImportAction?> read() async {
    final prefs = await SharedPreferences.getInstance();
    final action = decode(prefs.getString(AppPrefsKeys.pendingDbImport));
    if (action != null && PreparedDbImports.isPreparationPath(action.path)) {
      await PreparedDbImports.sweepCompleted();
    }
    return action;
  }

  /// 저장된 값이 [action] 일 때만 지운다(그사이 새 작업이 저장됐으면 그것은 남긴다).
  static Future<void> _clearIfCurrent(PendingDbImportAction action) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(AppPrefsKeys.pendingDbImport) == action.encode()) {
      if (!await prefs.remove(AppPrefsKeys.pendingDbImport)) {
        throw StateError('가져오기 대기 기록을 지우지 못했어요.');
      }
    }
    await PreparedDbImports.release(action.path);
  }

  /// 대기 작업이 있으면 적용한다.
  ///
  /// - 성공하면 그때 지운다.
  /// - 실패하면 남긴 채 [onFailure] 로 묻는다: [PendingDbImportFailureChoice.retry] 면 다시 적용,
  ///   [PendingDbImportFailureChoice.discard] 면 지우고 끝, null(물을 수 없음)이면 남긴 채 끝.
  ///
  /// 호출부는 결과가 [PendingDbImportStatus.kept] 이면 새 모드를 켜지 않는다(다음 로그인에서 다시 시도).
  ///
  /// 과거 convert 저장(D178)은 입력 검사·[beforeApply](계정 준비)·티켓 확인보다
  /// 먼저 거절한다. 그 밖에는 입력 검사 → 계정 준비(한 번) → [ticketFor](직접 확인의
  /// 일회용 티켓) → 적용 순서다. 쓸 수 없는 입력은 카카오 확인을 묻기 전에 거절된다.
  /// [ticketFor]는 적용을 시도할 때마다(다시 시도 포함) 한 번 불린다 — 티켓은 일회용이라
  /// 다시 시도는 새로 확인한다. null 이면 적용은 진입에서 거절된다.
  static Future<PendingDbImportOutcome> applyPending({
    required Future<PendingDbImportFailureChoice?> Function(
      PendingDbImportAction action,
      Object error,
    )
    onFailure,
    required Future<ImportOwnerTicket?> Function(PendingDbImportAction action)
    ticketFor,
    Future<void> Function()? beforeApply,
  }) async {
    final action = await read();
    if (action == null) return const PendingDbImportOutcome._none();
    var accountPrepared = false;
    while (true) {
      try {
        // Legacy conversion is rejected even when a caller injects test apply IO.
        if (action is ConvertServerDbAction) throw const BackupInputException();
        await (validateOverride?.call(action) ?? action.validate());
        if (!accountPrepared) {
          await beforeApply?.call();
          accountPrepared = true;
        }
        final ticket = await ticketFor(action);
        final message = await _runApply(action, ticket: ticket);
        await _clearIfCurrent(action);
        return PendingDbImportOutcome._(
          PendingDbImportStatus.applied,
          action,
          message: message,
        );
      } catch (e) {
        final choice = await onFailure(action, e);
        switch (choice) {
          case PendingDbImportFailureChoice.retry:
            continue;
          case PendingDbImportFailureChoice.discard:
            await _clearIfCurrent(action);
            return PendingDbImportOutcome._(
              PendingDbImportStatus.discarded,
              action,
              error: e,
            );
          case null:
            return PendingDbImportOutcome._(
              PendingDbImportStatus.kept,
              action,
              error: e,
            );
        }
      }
    }
  }

  static Future<void> save(PendingDbImportAction? action) async {
    final prefs = await SharedPreferences.getInstance();
    final previous = decode(prefs.getString(AppPrefsKeys.pendingDbImport));
    try {
      final saved = action == null
          ? await prefs.remove(AppPrefsKeys.pendingDbImport)
          : await prefs.setString(
              AppPrefsKeys.pendingDbImport,
              action.encode(),
            );
      if (!saved) throw StateError('가져오기 대기 기록을 저장하지 못했어요.');
    } catch (_) {
      // SharedPreferences updates its in-memory cache before the platform write.
      // Reload before deciding whether a failed handoff actually persisted.
      await prefs.reload();
      if (action != null) await PreparedDbImports.release(action.path);
      rethrow;
    }
    if (previous != null && previous.path != action?.path) {
      await PreparedDbImports.release(previous.path);
    }
    if ((action != null && PreparedDbImports.isPreparationPath(action.path)) ||
        (previous != null &&
            PreparedDbImports.isPreparationPath(previous.path))) {
      await PreparedDbImports.sweepCompleted();
    }
  }
}

/// 가져오기 실패 시 사용자의 선택.
enum PendingDbImportFailureChoice { retry, discard }

/// [PendingDbImportAction.applyPending] 결과.
enum PendingDbImportStatus {
  /// 대기 작업이 없었다.
  none,

  /// 적용했고 대기 작업을 지웠다.
  applied,

  /// 실패했고 사용자가 버렸다(대기 작업을 지웠다. 앱의 준비 사본은 안전 확인 후 정리한다).
  discarded,

  /// 실패했고 결정을 받지 못했다(대기 작업을 남겼다).
  kept,
}

class PendingDbImportOutcome {
  const PendingDbImportOutcome._(
    this.status,
    this.action, {
    this.message,
    this.error,
  });
  const PendingDbImportOutcome._none()
    : status = PendingDbImportStatus.none,
      action = null,
      message = null,
      error = null;

  final PendingDbImportStatus status;
  final PendingDbImportAction? action;

  /// 성공 메시지([PendingDbImportAction.apply] 반환값).
  final String? message;

  /// 마지막 실패.
  final Object? error;
}

/// Persisted legacy encoding: recognized so refusal/discard is visible, never converted.
class ConvertServerDbAction extends PendingDbImportAction {
  @override
  final String path;
  const ConvertServerDbAction(this.path);

  @override
  String encode() => 'convert:$path';

  @override
  Future<String?> apply({required ImportOwnerTicket? ticket}) =>
      PreparedDbImports.applying(path, () async {
        throw const BackupInputException();
      });
}

/// 모바일 형식 백업 .db 를 그대로 덮어쓰기.
class CopyMobileBackupAction extends PendingDbImportAction {
  @override
  final String path;
  const CopyMobileBackupAction(this.path);

  @override
  String encode() => 'copy:$path';

  @override
  Future<String?> apply({required ImportOwnerTicket? ticket}) =>
      PreparedDbImports.applying(path, () async {
        await LocalDbService.replaceFromBackup(path, ticket: ticket);
        return '백업을 복원했어요.';
      });
}

/// Previously selected file; only the app backup format is supported.
class DetectAndApplyDbFileAction extends PendingDbImportAction {
  @override
  final String path;
  const DetectAndApplyDbFileAction(this.path);

  @override
  String encode() => 'file:$path';

  @override
  Future<String?> apply({required ImportOwnerTicket? ticket}) =>
      PreparedDbImports.applying(path, () async {
        await LocalDbService.replaceFromBackupFiles([path], ticket: ticket);
        return '백업을 복원했어요.';
      });
}
