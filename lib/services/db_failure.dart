import 'dart:io';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../community/auth/auth_commit_fence.dart' show AuthFenceWait;
import '../community/gate/community_account_client.dart'
    show CommunityAccountError;
import 'file_storage.dart' show DatabaseStorageBusy;

/// 시작 판정·DB 열기 실패의 종류. 사용자 안내와 복구 방법이 다르다(2026-10-17 사용자 제보: 캐시 삭제 뒤 정상).
enum DbFailureKind {
  /// 저장공간 부족(SQLITE_FULL, ENOSPC). 임시 파일을 정리하면 풀릴 수 있다.
  storageFull,

  /// 다른 연결이 쓰기 잠금을 쥐고 있다(SQLITE_BUSY·SQLITE_LOCKED). 없어진 화면·작업이 남긴 미완료 쓰기면
  /// SQL 단계에서 그 작업 공간이 닫게 한 뒤 다시 시도한다(B단계 회수).
  locked,

  /// 다른 화면·작업이 남긴 연결이 DB를 쓰고 있어 파일 단위 작업을 할 수 없다([DatabaseStorageBusy]).
  /// 언제 풀릴지 약속하지 않는다.
  inUse,

  /// 그 밖(원인 미상). 메시지를 보여 제보로 확정한다.
  other,
}

const _sqliteBusy = 5;
const _sqliteLocked = 6;
const _sqliteFull = 13;
const _enospc = 28;

/// [error] 를 [DbFailureKind] 로 나눈다. 결과 코드가 없으면 메시지로 본다(번들 SQLite 의 `SqliteException(13): ...` 등).
DbFailureKind classifyDbFailure(Object? error) {
  if (error is DatabaseStorageBusy) return DbFailureKind.inUse;
  if (error is DatabaseException) {
    final code = error.getResultCode();
    if (code != null) {
      final primary = code & 0xff;
      if (primary == _sqliteFull) return DbFailureKind.storageFull;
      if (primary == _sqliteBusy || primary == _sqliteLocked) {
        return DbFailureKind.locked;
      }
    }
  }
  if (error is FileSystemException && error.osError?.errorCode == _enospc) {
    return DbFailureKind.storageFull;
  }
  final text = '$error'.toLowerCase();
  if (text.contains('disk is full') ||
      text.contains('no space left') ||
      text.contains('sqlite_full') ||
      text.contains('errno = $_enospc')) {
    return DbFailureKind.storageFull;
  }
  if (text.contains('database is locked') ||
      text.contains('database table is locked') ||
      text.contains('sqlite_busy')) {
    return DbFailureKind.locked;
  }
  return DbFailureKind.other;
}

/// 화면·복사용 한 줄 요약(종류 + 메시지, 최대 [maxLength] 자). 개인정보가 섞일 수 있는 경로는 파일 이름까지만 남긴다.
String describeDbFailure(
  Object? error, {
  int maxLength = 400,
  bool includeDetails = true,
}) {
  if (!includeDetails) {
    return switch (classifyDbFailure(error)) {
      DbFailureKind.locked => 'DB가 다른 작업에서 사용 중이에요. 잠시 뒤 다시 시도해 주세요.',
      DbFailureKind.storageFull => '저장공간이 부족해 DB를 준비하지 못했어요. 휴대폰 공간을 비워 주세요.',
      DbFailureKind.inUse => '$error',
      DbFailureKind.other => '${plainDbFailureCause(error)} 다시 시도해 주세요.',
    };
  }
  var text = '${error.runtimeType}: $error';
  text = text.replaceAllMapped(
    RegExp(r'/data/(?:user/\d+|data)/[^\s/]+/'),
    (_) => '<app>/',
  );
  if (text.length > maxLength) text = '${text.substring(0, maxLength)}…';
  return text;
}

enum DbFailureStage { startupOpen, standaloneLogin, relogin, rebuildCheck }

/// 원인을 쉬운 말로(한 문장). 앱을 껐다 켜라는 안내는 하지 않는다 — 회복은 그 자리의 다시 시도·다시 확인이 한다.
/// 경로·SQL·계정 같은 값은 넣지 않는다.
String plainDbFailureCause(Object? error) {
  switch (classifyDbFailure(error)) {
    case DbFailureKind.storageFull:
      return '휴대폰 저장공간이 부족해요.';
    case DbFailureKind.locked:
      return '다른 작업이 신고 내용을 쓰고 있어요.';
    case DbFailureKind.inUse:
      return '지금은 자료를 사용 중이에요.';
    case DbFailureKind.other:
      break;
  }
  if (error is DatabaseException) {
    final code = error.getResultCode();
    switch (code == null ? null : code & 0xff) {
      case 11 || 26:
        return '신고 내용 파일이 손상됐을 수 있어요.';
      case 3 || 8 || 14 || 23:
        return '신고 내용 파일을 열지 못했어요.';
      case 10:
        return '휴대폰 저장소에서 읽거나 쓰는 중 오류가 났어요.';
    }
    return '신고 내용 파일을 다루다 오류가 났어요.';
  }
  if (error is FileSystemException) return '신고 내용 파일을 읽거나 쓰지 못했어요.';
  if (error is FormatException) return '신고 내용 복구 기록을 읽지 못했어요.';
  return '알 수 없는 문제로 확인하지 못했어요.';
}

/// Only fixed labels reach the message. The exception (including SQL parameters)
/// never goes into developer.log's message or error argument.
class DbFailureDiagnostics {
  @visibleForTesting
  static void Function(String message, StackTrace stack)? sinkForTest;

  static Future<void> record(
    Object error,
    StackTrace stack, {
    required DbFailureStage stage,
    required Future<String> Function() dbPath,
  }) async {
    try {
      var database = 'unknown';
      try {
        final name = (await dbPath()).split(RegExp(r'[/\\]')).last;
        if (const {
          'standalone_reports.db',
          'standalone_reports_demo.db',
          'community.db',
        }.contains(name)) {
          database = '<app>/databases/$name';
        }
      } catch (_) {
        // Path resolution must never reopen the failed database.
      }
      final rawCode = error is DatabaseException ? error.getResultCode() : null;
      final primary = rawCode == null ? null : rawCode & 0xff;
      final code = const {5, 6, 13}.contains(primary) ? '$primary' : 'other';
      final text = '$error';
      final statement = const [
        'BEGIN IMMEDIATE',
        'BEGIN EXCLUSIVE',
        'COMMIT',
        'ROLLBACK',
      ].firstWhere((sql) => text.contains(sql), orElse: () => 'other');
      final message =
          'stage=${stage.name} kind=${classifyDbFailure(error).name} '
          'code=$code statement=$statement database=$database';
      final sink = sinkForTest;
      if (sink != null) {
        sink(message, stack);
      } else {
        developer.log(message, name: 'safetyreport.db', stackTrace: stack);
      }
    } catch (_) {
      // Diagnostics must not replace the caller's original failure.
    }
  }
}

bool isDbFailure(Object error) =>
    error is DatabaseException ||
    error is FileSystemException ||
    classifyDbFailure(error) != DbFailureKind.other;

/// 로그인 뒤 계정 변경 단계의 대기·거절([AuthFenceWait] 계열) 안내(D312, 2026-11-17 사용자 결정).
/// 뒤에 ` (오류 코드)`가 붙는다.
const loginAccountSaveWaitMessage =
    "로그인은 됐지만 계정 정보를 저장하지 못했어요. 다시 눌러도 계속되면 설정의 '버그 제보하기'로 알려 주세요.";

/// 로그인·다시 로그인 창의 실패 글. 내부 예외 이름은 화면에 그대로 내지 않는다
/// (공개 이슈 31: 2.7.5 창에 "AuthFenceWait(auth_session_unavailable)"가 그대로 나왔다).
///
/// [AuthFenceWait] 계열에 "로그인은 됐지만"을 쓰는 근거: 이 함수를 쓰는 네 곳
/// (`settings_screen.dart` 재로그인 창, `setup_screen.dart` 첫 화면·설정 화면·주인 확인 다시 시도)은
/// 모두 공식 로그인 뒤 단계에서만 이 계열을 받는다. `StandaloneAuthService.login`은 정해 둔
/// 두 예외 밖의 모든 실패를 `AuthTemporarilyUnavailableException`으로 바꾸므로 로그인 단계에서
/// [AuthFenceWait]가 나오지 않고, 재로그인 창의 데모 분기는 이 계열을 던지는 곳을 거치지 않는다.
/// 새 호출 자리를 더할 때는 이 전제가 맞는지 먼저 확인한다.
String describeLoginFailure(Object error) {
  if (isDbFailure(error)) {
    return describeDbFailure(error, includeDetails: false);
  }
  if (error is AuthFenceWait) {
    return '$loginAccountSaveWaitMessage (${error.code})';
  }
  // 서버 확인 단계의 오류는 이미 쉬운 글(message)을 가진다. 타입 이름은 빼고 코드만 붙인다.
  if (error is CommunityAccountError) return '${error.message} (${error.code})';
  return error.toString().replaceFirst('Exception: ', '');
}
