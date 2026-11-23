// 시험용 임시 CommunityStore 폴더의 정리.
//
// 순서는 "DB를 닫고 캐시에서 뺀다 → 닫혔는지 확인한다 → 폴더를 지운다"이다.
// 닫지 못한 DB가 남으면 폴더를 지우지 않고(열린 파일을 지우지 않는다) 그 사실을
// 오류로 낸다. 정리 중 난 오류는 원래 객체·스택 그대로 모두 시험 결과에 남긴다.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// 정리 중 난 오류 하나. 원래 오류 객체와 스택을 그대로 담는다.
class CleanupFailure {
  const CleanupFailure(this.error, this.stack);
  final Object error;
  final StackTrace stack;

  @override
  String toString() => '${error.runtimeType}: $error\n$stack';
}

/// 정리가 실패했다. 원래 오류들을 바꾸지 않고 모두 담는다.
class TempCleanupError extends Error {
  TempCleanupError(this.target, this.failures, {this.cause, this.kept = false});

  /// 정리하려던 폴더(또는 정리 대상 이름).
  final String target;

  /// 정리 중 난 오류들(난 순서).
  final List<CleanupFailure> failures;

  /// 정리를 부른 초기화 오류. 초기화가 실패해서 바로 정리한 경우에만 있다.
  final CleanupFailure? cause;

  /// 닫지 못한 DB가 있어 폴더를 지우지 않았는지.
  final bool kept;

  @override
  String toString() {
    final b = StringBuffer('임시 폴더 정리 실패: $target');
    if (kept) b.write('\n닫지 못한 DB가 열려 있어 폴더를 지우지 않았다.');
    if (cause != null) b.write('\n[초기화 오류] $cause');
    for (var i = 0; i < failures.length; i++) {
      b.write('\n[정리 오류 ${i + 1}] ${failures[i]}');
    }
    return b.toString();
  }
}

/// 모은 오류를 시험 결과로 낸다. 정리 오류 하나만 났고 따로 알릴 것이 없으면
/// 그 오류를 원래 객체·스택 그대로 다시 던진다. 그 밖에는 [TempCleanupError]에
/// 모두 담아 던진다. 아무 오류도 없으면 돌아온다.
void throwCleanupFailures(
  String target,
  List<CleanupFailure> failures, {
  CleanupFailure? cause,
  bool kept = false,
}) {
  if (failures.isEmpty && !kept) return;
  if (failures.length == 1 && cause == null && !kept) {
    Error.throwWithStackTrace(failures.single.error, failures.single.stack);
  }
  Error.throwWithStackTrace(
    TempCleanupError(
      target,
      List.unmodifiable(failures),
      cause: cause,
      kept: kept,
    ),
    cause?.stack ??
        (failures.isEmpty ? StackTrace.current : failures.first.stack),
  );
}

/// [store]를 닫고 `CommunityStore` 캐시에서 뺀 뒤 [dir]를 지운다.
///
/// 캐시 제거는 닫기보다 먼저 일어나므로 닫기가 실패해도 캐시에 남지 않는다.
/// 닫기가 실패해 DB가 열린 채 남으면 폴더를 지우지 않고 [TempCleanupError]를
/// 던진다. [cause]는 이 정리를 부른 초기화 오류다. 정리가 성공하면 이 함수는
/// 돌아오고, [cause]를 다시 던지는 것은 부른 쪽이 한다.
Future<void> closeAndDeleteTempStore(
  CommunityStore? store,
  Directory dir, {
  CleanupFailure? cause,
}) async {
  final failures = <CleanupFailure>[];
  if (store != null) {
    try {
      // 캐시에서 먼저 빼고 닫는다(closeForTest).
      await CommunityStore.closeForTest(store.path);
    } catch (e, s) {
      failures.add(CleanupFailure(e, s));
    }
    // 시험이 캐시를 먼저 비웠거나 같은 경로를 다시 열었으면 이 store의 핸들은
    // 위에서 닫히지 않았다. 그때만 직접 닫는다(실패한 닫기를 다시 하지 않는다).
    if (failures.isEmpty && store.db.isOpen) {
      try {
        await store.db.close();
      } catch (e, s) {
        failures.add(CleanupFailure(e, s));
      }
    }
  }
  final kept = store != null && store.db.isOpen;
  if (!kept) {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (e, s) {
      failures.add(CleanupFailure(e, s));
    }
  }
  throwCleanupFailures(dir.path, failures, cause: cause, kept: kept);
}

/// [prefix]로 시스템 임시 폴더 아래에 새 폴더를 만들고 그 안에 CommunityStore를
/// 연다. 폴더를 만든 바로 다음에 정리를 등록하고, 열기·맥락 저장이 실패하면 그
/// 자리에서 정리한 뒤 원래 오류를 다시 던진다(정리도 실패하면 둘 다 담은
/// [TempCleanupError]).
Future<CommunityStore> openTempCommunityStore({
  required String prefix,
  DatabaseFactory? factory,
  Map<String, Object?>? context,
}) async {
  sqfliteFfiInit();
  final dir = await Directory.systemTemp.createTemp(prefix);
  CommunityStore? store;
  var done = false;
  Future<void> cleanup({CleanupFailure? cause}) async {
    if (done) return;
    done = true;
    await closeAndDeleteTempStore(store, dir, cause: cause);
  }

  addTearDown(cleanup);
  try {
    final opened = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: factory ?? databaseFactoryFfi,
    );
    store = opened;
    if (context != null) await opened.setContext(context);
    return opened;
  } catch (e, s) {
    await cleanup(cause: CleanupFailure(e, s));
    rethrow;
  }
}

/// 실패를 넣는 시험용 factory. 실제 SQLite(ffi)에 맡기고, 지정한 곳에서만
/// 지정한 오류 객체를 그대로 던진다.
class FaultyFactory implements DatabaseFactory {
  FaultyFactory({
    this.openError,
    this.insertError,
    this.insertTable,
    this.firstCloseError,
  });

  /// 열기 전에 던진다(DB를 열지 않는다).
  final Object? openError;

  /// [insertTable]에 넣을 때 던진다.
  final Object? insertError;
  final String? insertTable;

  /// 첫 `close()`에서 닫지 않고 던진다. 두 번째부터는 실제로 닫는다.
  final Object? firstCloseError;

  /// 이 factory가 연 DB들.
  final List<FaultyDatabase> opened = [];

  DatabaseFactory get _real => databaseFactoryFfi;

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    if (openError != null) throw openError!;
    final db = FaultyDatabase(
      await _real.openDatabase(path, options: options),
      this,
    );
    opened.add(db);
    return db;
  }

  @override
  Future<String> getDatabasesPath() => _real.getDatabasesPath();
  @override
  Future<void> setDatabasesPath(String path) => _real.setDatabasesPath(path);
  @override
  Future<void> deleteDatabase(String path) => _real.deleteDatabase(path);
  @override
  Future<bool> databaseExists(String path) => _real.databaseExists(path);
  @override
  Future<void> writeDatabaseBytes(String path, Uint8List bytes) =>
      _real.writeDatabaseBytes(path, bytes);
  @override
  Future<Uint8List> readDatabaseBytes(String path) =>
      _real.readDatabaseBytes(path);
}

/// [FaultyFactory]가 돌려주는 DB. 실제 DB에 맡긴다.
class FaultyDatabase extends Fake implements Database {
  FaultyDatabase(this.real, this._faults);
  final Database real;
  final FaultyFactory _faults;
  bool _closeFailed = false;

  @override
  String get path => real.path;
  @override
  bool get isOpen => real.isOpen;
  @override
  Database get database => this;

  @override
  Future<void> close() async {
    final error = _faults.firstCloseError;
    if (error != null && !_closeFailed) {
      _closeFailed = true;
      throw error;
    }
    await real.close();
  }

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction txn) action, {
    bool? exclusive,
  }) => real.transaction(action, exclusive: exclusive);
  @override
  Future<T> readTransaction<T>(Future<T> Function(Transaction txn) action) =>
      real.readTransaction(action);
  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) =>
      real.execute(sql, arguments);
  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) =>
      real.rawInsert(sql, arguments);
  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) {
    if (_faults.insertError != null && table == _faults.insertTable) {
      throw _faults.insertError!;
    }
    return real.insert(
      table,
      values,
      nullColumnHack: nullColumnHack,
      conflictAlgorithm: conflictAlgorithm,
    );
  }

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) => real.query(
    table,
    distinct: distinct,
    columns: columns,
    where: where,
    whereArgs: whereArgs,
    groupBy: groupBy,
    having: having,
    orderBy: orderBy,
    limit: limit,
    offset: offset,
  );
  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) => real.rawQuery(sql, arguments);
  @override
  Future<QueryCursor> rawQueryCursor(
    String sql,
    List<Object?>? arguments, {
    int? bufferSize,
  }) => real.rawQueryCursor(sql, arguments, bufferSize: bufferSize);
  @override
  Future<QueryCursor> queryCursor(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
    int? bufferSize,
  }) => real.queryCursor(
    table,
    distinct: distinct,
    columns: columns,
    where: where,
    whereArgs: whereArgs,
    groupBy: groupBy,
    having: having,
    orderBy: orderBy,
    limit: limit,
    offset: offset,
    bufferSize: bufferSize,
  );
  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) =>
      real.rawUpdate(sql, arguments);
  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) => real.update(
    table,
    values,
    where: where,
    whereArgs: whereArgs,
    conflictAlgorithm: conflictAlgorithm,
  );
  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) =>
      real.rawDelete(sql, arguments);
  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      real.delete(table, where: where, whereArgs: whereArgs);
  @override
  Batch batch() => real.batch();
}

/// 임시 폴더 이름이 [prefix]로 시작하는 것들.
Future<Set<String>> tempDirsWithPrefix(String prefix) async => {
  for (final e in await Directory.systemTemp.list().toList())
    if (e.path.split(Platform.pathSeparator).last.startsWith(prefix)) e.path,
};

/// 시험 도우미 [open]의 실패 경로 정리를 값으로 확인하는 시험 묶음.
/// [open]은 주어진 factory로 [prefix] 폴더에 CommunityStore를 열고 맥락을 저장한다.
void cleanupFailureTests({
  required String prefix,
  required Future<CommunityStore> Function(DatabaseFactory factory) open,
}) {
  group('임시 폴더 정리 실패 경로', () {
    test('열기가 실패하면 그 자리에서 폴더를 지우고 열기 오류를 그대로 낸다', () async {
      final before = await tempDirsWithPrefix(prefix);
      final injected = StateError('injected open failure');
      await expectLater(
        open(FaultyFactory(openError: injected)),
        throwsA(same(injected)),
      );
      expect(await tempDirsWithPrefix(prefix), before);
    });

    test('맥락 저장이 실패하면 DB를 닫고 폴더를 지운 뒤 저장 오류를 그대로 낸다', () async {
      final before = await tempDirsWithPrefix(prefix);
      final injected = const FormatException('injected context failure');
      final factory = FaultyFactory(
        insertError: injected,
        insertTable: 'context',
      );
      await expectLater(open(factory), throwsA(same(injected)));
      expect(factory.opened, hasLength(1));
      expect(factory.opened.single.isOpen, isFalse);
      expect(await tempDirsWithPrefix(prefix), before);
    });

    test('닫기가 실패하면 캐시에서 빼고, 열린 DB의 폴더는 지우지 않고, 닫기 오류를 그대로 담아 낸다', () async {
      final injected = StateError('injected close failure');
      final factory = FaultyFactory(firstCloseError: injected);
      final store = await open(factory);
      final dir = Directory(File(store.path).parent.path);
      // 이 시험이 일부러 남기는 열린 DB와 폴더는 단언이 실패해도 치운다.
      addTearDown(() => _closeRealAndDelete(factory.opened.single, dir));

      Object? thrown;
      try {
        await closeAndDeleteTempStore(store, dir);
      } catch (e) {
        thrown = e;
      }
      // 닫지 못한 DB가 있는 폴더는 지우지 않았다.
      expect(store.db.isOpen, isTrue);
      expect(dir.existsSync(), isTrue, reason: '열린 DB의 폴더를 지웠다');
      // 캐시에서는 빠졌다: 캐시에 남아 있었다면 closeForTest가 이 DB를 닫는다.
      await CommunityStore.closeForTest(store.path);
      expect(store.db.isOpen, isTrue, reason: '닫지 못한 store가 캐시에 남았다');
      // 닫기 오류는 원래 객체 그대로, 폴더를 남긴 사실과 함께 나온다.
      expect(thrown, isA<TempCleanupError>());
      final error = thrown! as TempCleanupError;
      expect(error.failures, hasLength(1));
      expect(error.failures.single.error, same(injected));
      expect(error.cause, isNull);
      expect(error.kept, isTrue);
      expect(error.target, dir.path);
    });

    test('맥락 저장과 닫기가 함께 실패하면 두 오류를 원래 객체·스택 그대로 모두 낸다', () async {
      final saveError = const FormatException('injected context failure');
      final closeError = StateError('injected close failure');
      final factory = FaultyFactory(
        insertError: saveError,
        insertTable: 'context',
        firstCloseError: closeError,
      );

      Object? thrown;
      StackTrace? thrownStack;
      try {
        await open(factory);
      } catch (e, s) {
        thrown = e;
        thrownStack = s;
      }
      final db = factory.opened.single;
      addTearDown(
        () => _closeRealAndDelete(db, Directory(File(db.path).parent.path)),
      );
      // 닫지 못한 DB의 폴더는 남았고, 닫지 못한 store는 캐시에서 빠졌다.
      expect(db.isOpen, isTrue);
      expect(File(db.path).existsSync(), isTrue, reason: '열린 DB의 폴더를 지웠다');
      await CommunityStore.closeForTest(db.path);
      expect(db.isOpen, isTrue, reason: '닫지 못한 store가 캐시에 남았다');
      expect(thrown, isA<TempCleanupError>());
      final error = thrown! as TempCleanupError;
      expect(error.target, File(db.path).parent.path);
      expect(error.cause?.error, same(saveError));
      expect(error.failures, hasLength(1));
      expect(error.failures.single.error, same(closeError));
      // 두 스택은 각자 난 자리를 가리킨다. 던진 스택은 초기화 오류의 것이다.
      expect(
        error.cause!.stack.toString(),
        isNot(error.failures.single.stack.toString()),
      );
      expect(thrownStack.toString(), error.cause!.stack.toString());
      expect(error.kept, isTrue);
    });
  });
}

/// 실패를 넣은 시험이 일부러 남긴 열린 DB를 실제로 닫고 폴더를 지운다.
Future<void> _closeRealAndDelete(FaultyDatabase db, Directory dir) async {
  if (db.real.isOpen) await db.real.close();
  if (await dir.exists()) await dir.delete(recursive: true);
}
