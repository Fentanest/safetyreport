import 'dart:io';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import 'file_storage.dart' show DatabaseStorageBusy;

/// 시작 판정·DB 열기 실패의 종류. 사용자 안내와 복구 방법이 다르다(2026-10-17 사용자 제보: 캐시 삭제 뒤 정상).
enum DbFailureKind {
  /// 저장공간 부족(SQLITE_FULL, ENOSPC). 임시 파일을 정리하면 풀릴 수 있다.
  storageFull,

  /// 다른 연결이 쓰기 잠금을 쥐고 있다(SQLITE_BUSY·SQLITE_LOCKED). 같은 프로세스의 멈춘 백그라운드 작업이면
  /// 앱을 완전히 종료해야 풀린다.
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
      DbFailureKind.other => 'DB를 준비하지 못했어요. 앱을 다시 실행한 뒤 시도해 주세요.',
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

enum DbFailureStage { startupOpen, standaloneLogin, relogin }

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

String describeLoginFailure(Object error) => isDbFailure(error)
    ? describeDbFailure(error, includeDetails: false)
    : error.toString().replaceFirst('Exception: ', '');
