part of 'community_store.dart';

/// The gate and auth tickets keep one logical Database for this store. A
/// reconfirmation exchange closes its SQLite handle without invalidating those
/// references. Transactions and connection-local work keep the handle pinned.
final class _CommunityConnection extends _CommunityExecutor<Database>
    implements Database {
  _CommunityConnection(this._handle, this.path, this._reopen);

  Database? _handle;
  Future<Database>? _opening;
  Future<void>? _closing;
  final Future<Database> Function() _reopen;
  int _users = 0;
  Completer<void>? _idle;
  bool _closed = false;

  @override
  final String path;

  @override
  Database get database => this;

  @override
  bool get isOpen => !_closed;

  Future<Database> _connect() async {
    try {
      // The persistent handle belongs to the store, even if the first caller
      // after an exchange is executing in a short-lived control or IO scope.
      final reply = Completer<Database>.sync();
      Zone.root.run(() {
        _reopen().then(reply.complete, onError: reply.completeError);
      });
      return _handle = await reply.future;
    } finally {
      _opening = null;
    }
  }

  void _release() {
    if (--_users == 0) {
      _idle?.complete();
      _idle = null;
    }
  }

  @override
  Future<T> use<T>(Future<T> Function(Database db) body) async {
    while (CommunityStore._exchanges.containsKey(path)) {
      await CommunityStore._exchanges[path]!.future;
    }
    if (_closed) throw SqfliteDatabaseException('database_closed', null);
    _users++;
    try {
      final db = _handle ?? await (_opening ??= _connect());
      return await body(db);
    } finally {
      _release();
    }
  }

  Future<void> suspend() async {
    // An admitted transaction may need another family or the auth latch. The
    // exchange caller can already hold either. Let that transaction finish.
    if (_users != 0) throw const DatabaseStorageBusy();
    await _closeHandle();
  }

  Future<void> _closeHandle() async {
    final handle = _handle;
    if (handle == null) return;
    final closing = _closing ??= handle.close();
    try {
      await closing;
      _handle = null;
    } finally {
      if (identical(_closing, closing)) _closing = null;
    }
  }

  @override
  Future<void> close() async {
    while (CommunityStore._exchanges.containsKey(path)) {
      await CommunityStore._exchanges[path]!.future;
    }
    _closed = true;
    if (_users != 0) await (_idle ??= Completer<void>()).future;
    await _closeHandle();
  }

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction) action, {
    bool? exclusive,
  }) => use(
    (db) => db.transaction(
      (tx) => action(_CommunityTransaction(this, tx)),
      exclusive: exclusive,
    ),
  );

  @override
  Future<T> readTransaction<T>(Future<T> Function(Transaction) action) => use(
    (db) => db.readTransaction((tx) => action(_CommunityTransaction(this, tx))),
  );

  @override
  Batch batch() => _CommunityBatch(this);

  @override
  Future<QueryCursor> useCursor(Future<QueryCursor> Function(Database) open) =>
      use((db) async {
        final cursor = await open(db);
        _users++;
        return _CommunityCursor(cursor, _release);
      });

  @override
  Future<T> devInvokeMethod<T>(String method, [Object? arguments]) =>
      // ignore: deprecated_member_use
      use((db) => db.devInvokeMethod<T>(method, arguments));

  @override
  Future<T> devInvokeSqlMethod<T>(
    String method,
    String sql, [
    List<Object?>? arguments,
  ]) =>
      // ignore: deprecated_member_use
      use((db) => db.devInvokeSqlMethod<T>(method, sql, arguments));
}

final class _CommunityTransaction extends _CommunityExecutor<Transaction>
    implements Transaction {
  _CommunityTransaction(this.database, this._delegate);
  @override
  final Database database;
  final Transaction _delegate;

  @override
  Future<T> use<T>(Future<T> Function(Transaction) body) => body(_delegate);

  @override
  Batch batch() => _delegate.batch();
}

abstract class _CommunityExecutor<E extends DatabaseExecutor>
    implements DatabaseExecutor {
  Future<T> use<T>(Future<T> Function(E) body);

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) =>
      use((db) => db.execute(sql, arguments));

  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) =>
      use((db) => db.rawInsert(sql, arguments));

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) => use(
    (db) => db.insert(
      table,
      values,
      nullColumnHack: nullColumnHack,
      conflictAlgorithm: conflictAlgorithm,
    ),
  );

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) => use((db) => db.rawQuery(sql, arguments));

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
  }) => use(
    (db) => db.query(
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
    ),
  );

  Future<QueryCursor> useCursor(Future<QueryCursor> Function(E) open) =>
      use(open);

  @override
  Future<QueryCursor> rawQueryCursor(
    String sql,
    List<Object?>? arguments, {
    int? bufferSize,
  }) => useCursor(
    (db) => db.rawQueryCursor(sql, arguments, bufferSize: bufferSize),
  );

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
  }) => useCursor(
    (db) => db.queryCursor(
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
    ),
  );

  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) =>
      use((db) => db.rawUpdate(sql, arguments));

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) => use(
    (db) => db.update(
      table,
      values,
      where: where,
      whereArgs: whereArgs,
      conflictAlgorithm: conflictAlgorithm,
    ),
  );

  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) =>
      use((db) => db.rawDelete(sql, arguments));

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      use((db) => db.delete(table, where: where, whereArgs: whereArgs));
}

final class _CommunityCursor implements QueryCursor {
  _CommunityCursor(this._delegate, this._release);
  final QueryCursor _delegate;
  final void Function() _release;
  bool _ended = false;

  @override
  Map<String, Object?> get current => _delegate.current;

  void _finish() {
    if (_ended) return;
    _ended = true;
    _release();
  }

  @override
  Future<bool> moveNext() async {
    final next = await _delegate.moveNext();
    if (!next) _finish();
    return next;
  }

  @override
  Future<void> close() async {
    await _delegate.close();
    _finish();
  }
}

/// A batch may be built before an exchange. Bind it to a physical connection
/// only at commit/apply, with the same sqflite batching and bind arguments.
final class _CommunityBatch with SqfliteBatchMixin {
  _CommunityBatch(this._connection);

  final _CommunityConnection _connection;
  final _operations = <void Function(Batch)>[];

  @override
  int get length => _operations.length;

  @override
  void execute(String sql, [List<Object?>? arguments]) =>
      _operations.add((b) => b.execute(sql, arguments));

  @override
  void rawInsert(String sql, [List<Object?>? arguments]) =>
      _operations.add((b) => b.rawInsert(sql, arguments));

  @override
  void rawUpdate(String sql, [List<Object?>? arguments]) =>
      _operations.add((b) => b.rawUpdate(sql, arguments));

  @override
  void rawDelete(String sql, [List<Object?>? arguments]) =>
      _operations.add((b) => b.rawDelete(sql, arguments));

  @override
  void rawQuery(String sql, [List<Object?>? arguments]) =>
      _operations.add((b) => b.rawQuery(sql, arguments));

  Future<List<Object?>> _run(Future<List<Object?>> Function(Batch) apply) {
    final operations = List.of(_operations);
    return _connection.use((db) {
      final batch = db.batch();
      for (final op in operations) {
        op(batch);
      }
      return apply(batch);
    });
  }

  @override
  Future<List<Object?>> commit({
    bool? exclusive,
    bool? noResult,
    bool? continueOnError,
  }) => _run(
    (b) => b.commit(
      exclusive: exclusive,
      noResult: noResult,
      continueOnError: continueOnError,
    ),
  );

  @override
  Future<List<Object?>> apply({bool? noResult, bool? continueOnError}) => _run(
    (b) => b.apply(noResult: noResult, continueOnError: continueOnError),
  );
}
