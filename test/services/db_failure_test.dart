// 2026-10-17 제보 대응: 다시 불러오기 판정 실패를 저장공간 부족·DB 잠금·그 밖으로 나눈다. 번들 SQLite(FFI)의 실제 예외로 확인한다.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/screens/rebuild_prepare_failure_screen.dart';
import 'package:safetyreport/services/db_failure.dart';
import 'package:safetyreport/services/file_storage.dart' show DatabaseStorageBusy;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _SyntheticDbFailure extends DatabaseException {
  _SyntheticDbFailure(super.message, this.code);
  final int code;
  @override
  int? getResultCode() => code;
  @override
  Object? get result => null;
}

void main() {
  sqfliteFfiInit();
  final factory = databaseFactoryFfiNoIsolate;
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('db_failure_test_');
  });
  tearDown(() async {
    await dir.delete(recursive: true);
  });

  test('SQLITE_FULL (page limit) is storageFull', () async {
    final db = await factory.openDatabase('${dir.path}/full.db');
    await db.execute('CREATE TABLE t (v BLOB)');
    final pages = (await db.rawQuery('PRAGMA page_count')).first.values.first;
    await db.rawQuery('PRAGMA max_page_count = $pages');
    Object? error;
    try {
      await db.insert('t', {'v': Uint8List(64 * 1024)});
    } catch (e) {
      error = e;
    }
    await db.close();
    expect(error, isNotNull);
    expect(classifyDbFailure(error), DbFailureKind.storageFull);
  });

  test('SQLITE_BUSY from another writer is locked', () async {
    final path = '${dir.path}/busy.db';
    final holder = await factory.openDatabase(path);
    await holder.execute('CREATE TABLE t (v INTEGER)');
    final other = await factory.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await other.rawQuery('PRAGMA busy_timeout = 0');
    await holder.execute('BEGIN EXCLUSIVE');
    Object? error;
    try {
      await other.insert('t', {'v': 1});
    } catch (e) {
      error = e;
    }
    await holder.execute('ROLLBACK');
    await other.close();
    await holder.close();
    expect(error, isNotNull);
    expect(classifyDbFailure(error), DbFailureKind.locked);
  });

  test('ENOSPC file error and message fallbacks', () {
    expect(
      classifyDbFailure(
        const FileSystemException('write', '/x', OSError('No space', 28)),
      ),
      DbFailureKind.storageFull,
    );
    expect(
      classifyDbFailure(Exception('database or disk is full')),
      DbFailureKind.storageFull,
    );
    expect(
      classifyDbFailure(Exception('database is locked')),
      DbFailureKind.locked,
    );
    expect(classifyDbFailure(StateError('scope')), DbFailureKind.other);
    expect(classifyDbFailure(null), DbFailureKind.other);
  });

  test('describe hides the app data path and truncates', () {
    final text = describeDbFailure(
      Exception(
        'open /data/user/0/com.fentanest.mysafetyreport/databases/a.db',
      ),
    );
    expect(text, contains('<app>/databases/a.db'));
    expect(text, isNot(contains('com.fentanest')));
    expect(describeDbFailure(Exception('x' * 1000), maxLength: 50).length, 51);
  });

  test(
    'login diagnostics allowlist labels and keep stack separate from secrets',
    () async {
      final messages = <String>[];
      final stacks = <StackTrace>[];
      final stack = StackTrace.current;
      DbFailureDiagnostics.sinkForTest = (m, st) {
        messages.add(m);
        stacks.add(st);
      };
      addTearDown(() => DbFailureDiagnostics.sinkForTest = null);
      final error = _SyntheticDbFailure(
        'database is locked BEGIN IMMEDIATE parameters: [synthetic-user, '
        'secret-token, report-original] /home/synthetic-user/private.db',
        5,
      );
      await DbFailureDiagnostics.record(
        error,
        stack,
        stage: DbFailureStage.relogin,
        dbPath: () async =>
            '/data/user/0/synthetic-user/databases/standalone_reports.db',
      );
      expect(
        messages.single,
        'stage=relogin kind=locked code=5 statement=BEGIN IMMEDIATE database=<app>/databases/standalone_reports.db',
      );
      expect(stacks.single, same(stack));
      final ui = describeLoginFailure(error);
      for (final secret in [
        'synthetic-user',
        'secret-token',
        'report-original',
        'parameters',
      ]) {
        expect(messages.single, isNot(contains(secret)));
        expect(ui, isNot(contains(secret)));
      }
      expect(ui, contains('DB가 다른 작업'));
      expect(
        describeLoginFailure(Exception('비밀번호를 확인해 주세요.')),
        '비밀번호를 확인해 주세요.',
      );
    },
  );

  test('unknown code/path/statement and logging failures never escape', () async {
    final messages = <String>[];
    DbFailureDiagnostics.sinkForTest = (m, _) => messages.add(m);
    addTearDown(() => DbFailureDiagnostics.sinkForTest = null);
    final error = _SyntheticDbFailure('INSERT secret-user secret-token', 999);
    await DbFailureDiagnostics.record(
      error,
      StackTrace.current,
      stage: DbFailureStage.startupOpen,
      dbPath: () async => '/secret-user/private.db',
    );
    expect(
      messages.single,
      'stage=startupOpen kind=other code=other statement=other database=unknown',
    );
    DbFailureDiagnostics.sinkForTest = (_, _) =>
        throw StateError('logger failed');
    await DbFailureDiagnostics.record(
      error,
      StackTrace.current,
      stage: DbFailureStage.standaloneLogin,
      dbPath: () async => throw StateError('path failed'),
    );
  });

  test('a DB held by another connection is "in use": plain fact, no retry promise or restart advice', () {
    const busy = DatabaseStorageBusy();
    expect(classifyDbFailure(busy), DbFailureKind.inUse);
    expect(
      describeDbFailure(busy, includeDetails: false),
      '지금은 자료를 사용 중이라 이 작업을 할 수 없어요.',
    );
    final screen = RebuildPrepareFailureScreen.messageFor(DbFailureKind.inUse);
    expect(screen, contains('지금은 자료를 사용 중'));
    for (final promise in ['잠시', '종료', '다시 열어', '다시 실행']) {
      expect(screen, isNot(contains(promise)));
    }
  });

  // 공개 이슈 31: 2.7.5 다시 로그인 창에 "AuthFenceWait(auth_session_unavailable)"가
  // 그대로 보였다. 대기 계열은 쉬운 안내 + 괄호 속 오류 코드로만 보인다(실패는 실패로).
  test('auth protection waits show the plain notice with the code, never the type name', () {
    expect(
      loginAccountSaveWaitMessage,
      "로그인은 됐지만 계정 정보를 저장하지 못했어요. 다시 눌러도 계속되면 설정의 '버그 제보하기'로 알려 주세요.",
    );
    for (final (error, code) in [
      (const AuthFenceWait('auth_session_unavailable'), 'auth_session_unavailable'),
      (const AuthFenceWait('local_scope_transition_pending'), 'local_scope_transition_pending'),
      (const AuthStorageWait(), 'StorageWait'),
      (const AuthCapacityWait(), 'CapacityWait'),
    ]) {
      final ui = describeLoginFailure(error);
      expect(ui, isNot(contains('AuthFenceWait')));
      expect(ui, isNot(contains('Auth')));
      // D312(2026-11-17 사용자 결정): 이 문구를 글자 그대로 쓴다.
      expect(
        ui,
        "로그인은 됐지만 계정 정보를 저장하지 못했어요. 다시 눌러도 계속되면 설정의 '버그 제보하기'로 알려 주세요. ($code)",
      );
    }
  });

  test('server-check errors in the login window drop the type name and keep the code', () {
    const error = CommunityAccountError(
      code: 'auth_required',
      message: '카카오 인증을 먼저 마쳐 주세요.',
    );
    expect('$error', contains('CommunityAccountError'));
    expect(describeLoginFailure(error), '카카오 인증을 먼저 마쳐 주세요. (auth_required)');
  });
}
