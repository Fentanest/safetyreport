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

import '../support/fixture_teardown.dart';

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
    if (kept) b.write('\nDB 닫힘을 확인할 수 없어 폴더를 보존했다.');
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

/// Owns the directory from creation until a single cleanup attempt completes.
/// A factory can return a handle before CommunityStore.open finishes migrating.
class TempStoreDirectory {
  TempStoreDirectory(this.dir) {
    _owners[path] = this;
  }
  final Directory dir;
  String get path => '${dir.path}/community.db';
  // False until migration returns the handle. Product rollback owns close
  // during migration. Retain every acquisition across same-path reopens.
  final _handles = Map<Database, bool>.identity();
  bool _finished = false;
  static final _owners = <String, TempStoreDirectory>{};

  Future<CommunityStore> open(DatabaseFactory backend) async {
    final store = await CommunityStore.open(
      path: path,
      scopeRoot: '$path.scope',
      factory: _TempDatabaseFactory(backend, (db) {
        _handles[db] = false;
      }),
    );
    _handles[store.db] = true;
    return store;
  }

  static Future<CommunityStore> reopen(
    CommunityStore previous,
    DatabaseFactory factory,
  ) => _owners[previous.path]!.open(factory);

  static Future<void> closeStore(CommunityStore store) async {
    final owner = _owners[store.path];
    if (owner != null) {
      await owner.close();
    } else if (store.db.isOpen) {
      throw StateError(
        'No temporary directory owns the open DB at ${store.path}',
      );
    }
  }

  Future<void>? _closing;
  Future<void> close({CleanupFailure? cause}) async {
    if (_finished) return;
    try {
      await (_closing ??= _release(cause));
    } finally {
      _finished = true;
      unregisterFixtureClose(close);
      _owners.remove(path);
    }
  }

  Future<void> _release(CleanupFailure? cause) async {
    final failures = <CleanupFailure>[];
    try {
      // Removes the current cache entry, including a replacement at this path.
      await CommunityStore.closeForTest(path);
    } catch (e, s) {
      failures.add(CleanupFailure(e, s));
    }
    // If cache close threw, its handle is unknown. Do not retry that close
    // or infer that its directory is safe from the state of an older handle.
    final cacheCloseFailed = failures.isNotEmpty;
    if (!cacheCloseFailed) {
      for (final handle in _handles.entries) {
        if (!handle.value || !handle.key.isOpen) continue;
        try {
          await handle.key.close();
        } catch (e, s) {
          failures.add(CleanupFailure(e, s));
        }
      }
    }
    final kept = cacheCloseFailed || _handles.keys.any((db) => db.isOpen);
    if (!kept) {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (e, s) {
        failures.add(CleanupFailure(e, s));
      }
    }
    throwCleanupFailures(dir.path, failures, cause: cause, kept: kept);
  }
}

Future<CommunityStore> openTempCommunityStore({
  required String prefix,
  DatabaseFactory? factory,
  Map<String, Object?>? context,
}) async {
  sqfliteFfiInit();
  final owner = TempStoreDirectory(
    await Directory.systemTemp.createTemp(prefix),
  );
  registerFixtureClose(owner.close);
  try {
    final store = await owner.open(factory ?? databaseFactoryFfi);
    if (context != null) await store.setContext(context);
    return store;
  } catch (e, s) {
    await owner.close(cause: CleanupFailure(e, s));
    rethrow;
  }
}

abstract class _DelegatingFactory implements DatabaseFactory {
  _DelegatingFactory(this._real);
  final DatabaseFactory _real;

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

/// Observe acquisition without replacing the Database or its transaction hooks.
class _TempDatabaseFactory extends _DelegatingFactory {
  _TempDatabaseFactory(super._real, this.acquired);
  final void Function(Database) acquired;

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    final db = await _real.openDatabase(path, options: options);
    acquired(db);
    return db;
  }
}

/// 실패를 넣는 시험용 factory. 실제 SQLite(ffi)에 맡기고, 지정한 곳에서만
/// 지정한 오류 객체를 그대로 던진다.
class FaultyFactory extends _DelegatingFactory {
  FaultyFactory({
    this.openError,
    this.migrationError,
    this.insertError,
    this.insertTable,
    this.firstCloseError,
  }) : super(databaseFactoryFfi);

  /// 열기 전에 던진다(DB를 열지 않는다).
  final Object? openError;
  final Object? migrationError;

  /// [insertTable]에 넣을 때 던진다.
  final Object? insertError;
  final String? insertTable;

  /// 첫 `close()`에서 닫지 않고 던진다. 두 번째부터는 실제로 닫는다.
  final Object? firstCloseError;

  /// 실제 DB가 열리기 전에 실패한 경우에도 해당 시험의 경로를 확인한다.
  final attemptedPaths = <String>[];

  /// 이 factory가 연 DB들.
  final List<FaultyDatabase> opened = [];

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    attemptedPaths.add(path);
    if (openError != null) throw openError!;
    final db = FaultyDatabase(
      await _real.openDatabase(path, options: options),
      this,
    );
    opened.add(db);
    return db;
  }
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
      _faults.migrationError != null
      ? throw _faults.migrationError!
      : real.execute(sql, arguments);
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

/// 시험 도우미 [open]의 실패 경로 정리를 값으로 확인하는 시험 묶음.
/// [open]은 주어진 factory로 임시 폴더에 CommunityStore를 열고 맥락을 저장한다.
void cleanupFailureTests({
  required Future<CommunityStore> Function(DatabaseFactory factory) open,
}) {
  group('임시 폴더 정리 실패 경로', () {
    test(
      'migration failure with a successful rollback removes its directory',
      () async {
        final migrationError = const FormatException(
          'injected migration failure',
        );
        final factory = FaultyFactory(migrationError: migrationError);
        await expectLater(open(factory), throwsA(same(migrationError)));
        final db = factory.opened.single;
        final dir = File(db.path).parent;
        addTearDown(() => _closeRealAndDelete(db, dir));
        expect(db.isOpen, isFalse);
        expect(dir.existsSync(), isFalse);
      },
    );

    test('migration rollback close failure keeps the live database', () async {
      final migrationError = const FormatException('injected migration failure');
      final closeError = StateError('injected rollback close failure');
      final factory = FaultyFactory(
        migrationError: migrationError,
        firstCloseError: closeError,
      );
      Object? caught;
      try {
        await open(factory);
      } catch (error) {
        caught = error;
      }
      final db = factory.opened.single;
      final dir = File(db.path).parent;
      addTearDown(() => _closeRealAndDelete(db, dir));
      expect(db.isOpen, isTrue);
      expect(dir.existsSync(), isTrue, reason: 'rollback removed live DB');
      final diagnostic = caught as TempCleanupError;
      expect(diagnostic.kept, isTrue);
      final failure = diagnostic.cause?.error;
      expect(failure, isA<CommunityStoreOpenFailure>());
      final openFailure = failure as CommunityStoreOpenFailure;
      // The migration failure stays first; the rollback close failure follows.
      expect(openFailure.error, same(migrationError));
      expect(openFailure.closeError, same(closeError));
      expect(openFailure.errors, [same(migrationError), same(closeError)]);
      expect(
        openFailure.stackTrace.toString(),
        isNot(openFailure.closeStackTrace.toString()),
      );
      expect(openFailure.dbStillOpen, isTrue);
      expect(db.isOpen, isTrue);
      expect(diagnostic.target, dir.path);
      expect(dir.existsSync(), isTrue);
    });

    test('replacement close failure keeps the live database', () async {
      final old = await open(FaultyFactory());
      await CommunityStore.closeForTest(old.path);
      final closeError = StateError('injected replacement close failure');
      final factory = FaultyFactory(firstCloseError: closeError);
      final replacement = await CommunityStore.open(
        path: old.path,
        scopeRoot: '${old.path}.scope',
        factory: factory,
      );
      final dir = File(old.path).parent;
      addTearDown(() => _closeRealAndDelete(factory.opened.single, dir));
      Object? caught;
      try {
        await TempStoreDirectory.closeStore(old);
      } catch (error) {
        caught = error;
      }
      expect(old.db.isOpen, isFalse);
      expect(replacement.db.isOpen, isTrue);
      expect(
        dir.existsSync(),
        isTrue,
        reason: 'cleanup removed replacement DB',
      );
      final diagnostic = caught as TempCleanupError;
      expect(diagnostic.kept, isTrue);
      expect(diagnostic.failures.single.error, same(closeError));
    });

    test('열기가 실패하면 그 자리에서 폴더를 지우고 열기 오류를 그대로 낸다', () async {
      final injected = StateError('injected open failure');
      final factory = FaultyFactory(openError: injected);
      await expectLater(open(factory), throwsA(same(injected)));
      expect(factory.opened, isEmpty);
      final dir = File(factory.attemptedPaths.single).parent;
      expect(dir.existsSync(), isFalse);
    });

    test('맥락 저장이 실패하면 DB를 닫고 폴더를 지운 뒤 저장 오류를 그대로 낸다', () async {
      final injected = const FormatException('injected context failure');
      final factory = FaultyFactory(
        insertError: injected,
        insertTable: 'context',
      );
      await expectLater(open(factory), throwsA(same(injected)));
      final db = factory.opened.single;
      expect(db.isOpen, isFalse);
      expect(File(db.path).parent.existsSync(), isFalse);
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
        await TempStoreDirectory.closeStore(store);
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
