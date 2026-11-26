import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart';
import 'package:sqflite_common/src/mixin/constant.dart'; // ignore: implementation_imports
import 'package:sqflite_common/utils/utils.dart';
import 'package:sqflite_common_ffi/src/constant.dart';
import 'package:sqflite_common_ffi/src/sqflite_ffi_exception.dart';
import 'package:sqflite_common_ffi/src/sqflite_ffi_handler.dart';
import 'package:sqlite3/common.dart' as common;
import 'package:synchronized/synchronized.dart';

import 'database_tracker.dart'
    if (dart.library.js_interop) 'database_tracker_web.dart';
import 'import.dart';
import 'sr_canonical_io.dart'
    if (dart.library.js_interop) 'sr_canonical_web.dart';
import 'sqflite_ffi_impl_io.dart'
    if (dart.library.js_interop) 'sqflite_ffi_impl_web.dart';
import 'sr_raw_workers_io.dart'
    if (dart.library.js_interop) 'sr_raw_workers_web.dart';

export 'sqflite_ffi_handler.dart'
    show SqfliteFfiHandler; // compatibility, was defined here before

const _debug = false; // devWarning(true); // false

// ignore: avoid_print
void _log(Object? object) => print(object);

// Platform adapter hook. Unset for Android/Linux; iOS verifies VFS close
// evidence before any helper marks the SQLite handle closed.
void Function(common.CommonDatabase)? srAfterDatabaseClose;

final _globalHandlerLock = Lock();

/// By id
var ffiDbs = <int, SqfliteFfiDatabase>{};

/// By path
var ffiSingleInstanceDbs = <String?, SqfliteFfiDatabase>{};

var _lastFfiId = 0;

// --- SR patch (safetyreport orphan DB reclaim, see SR_PATCHES.md) -----------------------------
/// This helper's identity (random, one per helper isolate). Returned with every open so the
/// app can tie a native lease to (host, id); a receipt from another helper never matches.
final String srHostId = () {
  final r = math.Random.secure();
  return List<String>.generate(
    16,
    (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}();

/// Close receipts by operation id: a repeated quiesce/close returns the same result.
final _srReceipts = <String, Map<String, Object?>>{};

/// Families (main DB file path) whose new opens this helper refuses after a reclaim close.
final _srQuiescedFamilies = <String>{};

/// Opens in flight inside this helper (reply not sent yet).
var _srPendingOpens = 0;

/// SR patch P8: open reservations. The app reserves before it takes its native lease and before it sends
/// the open, so every open is known here from the start; the handle an open creates is recorded at the
/// creation point, whether or not its reply ever reaches the app.
class _SrReservation {
  _SrReservation(this.path);
  final String? path;

  /// reserved | opened | reused | failed | cancelled
  String state = 'reserved';
  int? dbId;
}

final _srReservations = <int, _SrReservation>{};
var _srLastReservation = 0;

/// SR patch P11 (ENGINE-ORPHAN 3.4): a control body activity scope, keyed by the scope reservation id the
/// native record names. It binds the transactions and cursors begun under it (not the DB handles: a cached
/// connection opened inside stays borrowed). Once sealed it never admits another request again.
class _SrScope {
  _SrScope(this.rid);
  final int rid;
  bool sealed = false;
  bool used = false;
  int inFlight = 0;

  /// (db id, helper transaction id) begun by this scope and not yet ended.
  final transactions = <(int, int)>{};

  /// (db id, cursor id) opened by this scope and not yet closed.
  final cursors = <(int, int)>{};
  final _idle = <Completer<void>>[];
  void release() {
    inFlight--;
    if (inFlight == 0) {
      for (final c in _idle) {
        c.complete();
      }
      _idle.clear();
    }
  }

  Future<void> whenIdle() {
    if (inFlight == 0) return Future.value();
    final c = Completer<void>();
    _idle.add(c);
    return c.future;
  }
}

final _srScopes = <int, _SrScope>{};

/// Owner scope of a live transaction/cursor: continuing it needs the same scope.
final _srTxnOwner = <(int, int), int>{};
final _srCursorOwner = <(int, int), int>{};

/// Isolate control (port + terminate capability) registered by the spawner before the
/// first open request, for an observed-onExit termination path.
List<Object?>? srControl;

/// Compared on the real files (P2b): a symlinked directory or file is the same family.
bool _srInFamily(String? path, String family) {
  if (path == null) return false;
  if (path == family) return true;
  final real = srCanonicalPath(path), base = srCanonicalPath(family);
  if (real == base) return true;
  return dirname(real) == dirname(base) &&
      basename(real).startsWith('${basename(base)}.');
}

/// SR patch P10: the whole helper is closing (its creator exited): no new open, reservation, SQL, cursor
/// step or raw worker from now on. Checked at every entrance and again right before queued work runs.
var _srHostQuiesced = false;

/// SR patch P10.
bool get srHostQuiesced => _srHostQuiesced;

/// SR patch P10: close every entrance (synchronous, first step after the creator's exit).
void srQuiesceHost() {
  _srHostQuiesced = true;
  for (final r in _srReservations.values) {
    if (r.state == 'reserved') r.state = 'cancelled';
  }
}

/// SR patch P10: close everything this helper holds — every family, community and temporary DBs too —
/// with the same per-handle close as srQuiesceClose (serialized with it by the global handler lock; a
/// handle an external reclaim already closed is reported as closed before). Returns the evidence for the
/// app's exit observer: every handle id this helper ever had and the state of each reservation.
Future<Map<String, Object?>>
srSelfClose() => _globalHandlerLock.synchronized(() async {
    srQuiesceHost();
    final targets = [
      for (final db in ffiDbs.values)
        if (!db._srClosed) db,
    ];
    final failed = <int>[];
    final closedNow = await _srCloseTargets(targets, failed);
    return <String, Object?>{
      'hostId': srHostId,
      // P10d: only what is closed; a handle whose close failed is listed apart.
      'closedIds': [
        for (final e in ffiDbs.entries)
          if (e.value._srClosed) e.key,
      ],
      'closeFailed': failed,
      'closedNow': closedNow,
      'reservations': {
        for (final e in _srReservations.entries) '${e.key}': e.value.state,
      },
    // P11: a scope is terminated only when nothing it owns is still open and nothing runs.
    'scopes': _srScopeEvidence(),
    };
});

Map<String, String> _srScopeEvidence() => {
  for (final e in _srScopes.entries)
    '${e.key}': _srScopeOpenWork(e.value) ? 'busy' : 'terminated',
};

/// SR patch P11 (review P3-3): one-shot waiters for "this family is idle now". A settle that answered `busy`
/// only because of other work on the family is re-run when that work ends (event-driven, no polling and no
/// time limit): every request completion re-checks the waiters.
final List<(String, Completer<void>)> _srIdleWaiters = [];

void _srNotifyIdleWaiters() {
  if (_srIdleWaiters.isEmpty) return;
  _srIdleWaiters.removeWhere((w) {
    if (!_srFamilyIdle(w.$1)) return false;
    if (!w.$2.isCompleted) w.$2.complete();
    return true;
  });
}

bool _srFamilyIdle(String family) {
  for (final db in ffiDbs.values) {
    if (db._srClosed || !_srInFamily(db.path, family)) continue;
    if (db._handlerLock.locked ||
        db._currentTransactionId != null ||
        !db._ffiDb.autocommit ||
        db._cursors.isNotEmpty ||
        db._noTransactionHandlerQueue.isNotEmpty) {
      return false;
    }
  }
  return true;
}

bool _srScopeOpenWork(_SrScope scope) {
  scope.transactions.removeWhere((t) {
    final db = ffiDbs[t.$1];
    return db == null || db._srClosed || db._currentTransactionId != t.$2;
  });
  scope.cursors.removeWhere((c) {
    final db = ffiDbs[c.$1];
    return db == null || db._srClosed || !db._cursors.containsKey(c.$2);
  });
  return scope.inFlight != 0 ||
      scope.transactions.isNotEmpty ||
      scope.cursors.isNotEmpty;
}

/// SR patch P10d test seam: handle id → how many more closes fail (debug builds only).
final _srDebugCloseFailures = <int, int>{};

/// SR patch P9/P10: the evidence a helper hands to the app's exit observer before it ends: every handle id
/// it ever had (all closed by then), each reservation's state and each raw worker's final state.
Map<String, Object?> srEvidenceSnapshot() => <String, Object?>{
  'scopes': _srScopeEvidence(),
  'hostId': srHostId,
  'closedIds': [
    for (final e in ffiDbs.entries)
      if (e.value._srClosed) e.key,
  ],
  'reservations': {
    for (final e in _srReservations.entries) '${e.key}': e.value.state,
  },
  'workers': srRawStates(),
};

/// Waits for a statement already running on each target, then closes it (cursors finalized, queued SQL
/// cancelled, an open transaction rolled back by the close). Shared by srQuiesceClose and srSelfClose.
/// SR patch P10d: a close that fails does not stop the others; that handle stays open (never reported as
/// closed) and its id is added to [failed].
Future<List<int>> _srCloseTargets(
  List<SqfliteFfiDatabase> targets, [
  List<int>? failed,
]) async {
  for (final db in targets) {
    db._srQuiesced = true;
  }
  final closedNow = <int>[];
  for (final db in targets) {
    await db._handlerLock.synchronized(() {
      if (db._srClosed) return;
      try {
        db.close();
      } catch (_) {
        failed?.add(db.id);
        return;
      }
      if (db.singleInstance && ffiSingleInstanceDbs[db.path] == db) {
        ffiSingleInstanceDbs.remove(db.path);
        tracker.markClosed(db._ffiDb);
      }
      closedNow.add(db.id);
    });
  }
  return closedNow;
}

/// SR patch P9: what this helper still holds. 2 = something live (an open handle, an open in flight, a
/// reserved open, an active raw worker): it must stay. 1 = only finished records (close receipts, settled
/// reservations, finished workers). 0 = nothing at all.
int srHelperLoad() {
  if (_srPendingOpens > 0 || ffiDbs.values.any((db) => !db._srClosed)) return 2;
  if (_srReservations.values.any((r) => r.state == 'reserved')) return 2;
  final raw = srRawLoad();
  if (raw == 2) return 2;
  return _srReservations.isEmpty && _srReceipts.isEmpty && raw == 0 ? 0 : 1;
}

SqfliteFfiException _srQuiesced() => SqfliteFfiException(
  code: 'sr_quiesced',
  message: 'database is being closed for reclaim',
);
// ------------------------------------------------------------------------------------------------

/// Ffi log level.
int logLevel = sqfliteLogLevelNone;

/// Temp until exported from sqflite_common.
String _sqlArgumentsToString(String? sql, List<Object?>? arguments) {
  return '$sql${(arguments?.isNotEmpty ?? false) ? ' ${argumentsToString(arguments!)}' : ''}';
}

/// Ffi operation.
class SqfliteFfiOperation {
  /// Method.
  String? method;

  /// SQL command.
  String? sql;

  /// SQL arguments.
  List<Object?>? sqlArguments;

  @override
  String toString() => '$method ${_sqlArgumentsToString(sql, sqlArguments)}';
}

class _SqfliteFfiCursorInfo {
  _SqfliteFfiCursorInfo(this.id, this.statement, this.pageSize, this.cursor);
  final int id;
  final common.CommonPreparedStatement statement;
  final int pageSize;
  final common.IteratingCursor cursor;

  /// mutable
  var atEnd = false;
}

/// Queued handler when a transaction is in progress
class _QueuedHandler {
  _QueuedHandler(this.handler);
  final Future Function() handler;
  final _completer = Completer<void>();

  Future get future => _completer.future;

  Future<void> run() async {
    try {
      var result = await handler();
      _completer.complete(result);
    } catch (e) {
      _completer.completeError(e);
    }
  }

  void cancel() {
    _completer.completeError(StateError('Database has been closed'));
  }
}

/// Ffi database
class SqfliteFfiDatabase {
  /// ffi database.
  SqfliteFfiDatabase(
    this.id,
    this._ffiDb, {
    required this.singleInstance,
    required this.path,
    required this.readOnly,
    required this.logLevel,
  }) {
    ffiDbs[id] = this;
  }

  var _lastTransactionId = 0;
  int? _currentTransactionId;

  /// Delayed operations not in the current transaction.
  final _noTransactionHandlerQueue = <_QueuedHandler>[];

  final _handlerLock = Lock();

  /// id.
  final int id;

  /// Whether it is single instance.
  final bool singleInstance;

  /// Path.
  final String? path;

  /// If read-only
  final bool readOnly;
  final common.CommonDatabase _ffiDb;

  /// Log level.
  final int logLevel;

  String get _prefix => '[sqflite-$id]';

  // Saved cursors
  final _cursors = <int, _SqfliteFfiCursorInfo>{};
  var _lastCursorId = 0;

  /// SR patch: no new SQL once a reclaim targets this database.
  bool _srQuiesced = false;

  /// SR patch: closed through [close] (every cursor statement finalized first).
  bool _srClosed = false;

  /// Debug map.
  Map<String, Object?> toDebugMap() {
    var map = <String, Object?>{
      'path': path,
      'id': id,
      'readOnly': readOnly,
      'singleInstance': singleInstance,
    };
    return map;
  }

  /// Last insert id.
  int? _getLastInsertId() {
    // Check the row count first, if 0 it means no insert
    // Fix issue #402
    if (_getUpdatedRows() == 0) {
      return null;
    }
    var id = _ffiDb.lastInsertRowId;
    if (logLevel >= sqfliteLogLevelSql) {
      _log('$_prefix Inserted $id');
    }
    return id;
  }

  @override
  String toString() => toDebugMap().toString();

  /// Close the database.
  ///
  /// SR patch: every open cursor statement is closed first (otherwise sqlite3_close_v2 defers the
  /// physical close and the file stays open). Normal close and reclaim close share this path.
  void close() {
    if (_srClosed) return;
    // SR patch P10d test seam (debug builds only, asserts on): a close that fails.
    assert(() {
      final n = _srDebugCloseFailures[id];
      if (n != null && n > 0) {
        _srDebugCloseFailures[id] = n - 1;
        throw StateError('sr_debug_close_failed');
      }
      return true;
    }());
    _cancelQueuedHandlers();
    for (final cursorId in _cursors.keys.toList()) {
      _closeCursor(cursorId);
    }
    logResult(result: 'Closing database $this');
    _ffiDb.close();
    srAfterDatabaseClose?.call(_ffiDb);
    _srClosed = true;
  }

  List<Object?> _ffiArguments(List? sqlArguments) {
    return sqlArguments?.cast<Object?>() ?? const <Object?>[];
  }

  /// Handle execute.
  ///
  /// For transaction, return the created
  Future<void> handleExecute({required String sql, List? sqlArguments}) {
    return _handlerLock.synchronized(
      () => _handleExecute(sql: sql, sqlArguments: sqlArguments),
    );
  }

  Future<void> _handleExecute({required String sql, List? sqlArguments}) async {
    logSql(sql: sql, sqlArguments: sqlArguments);

    /// Handle custom pragma.
    if (sql.startsWith(sqflitePragmaPrefix)) {
      if (sql == sqflitePragmaDbDefensiveOff) {
        /// There is no good way to debug that but to use a print statements sometimes...
        if (_debug) {
          _log('Turning off defensive mode');
        }

        /// final int SQLITE_DBCONFIG_DEFENSIVE = 1010;
        const sqliteDbConfigDefensive = 1010;
        _ffiDb.config.setIntConfig(sqliteDbConfigDefensive, 0);
      }
    } else {
      if (sqlArguments?.isNotEmpty ?? false) {
        // devPrint('execute $sql $sqlArguments');
        var preparedStatement = _ffiDb.prepare(sql);
        try {
          preparedStatement.execute(_ffiArguments(sqlArguments));
          return;
        } finally {
          preparedStatement.close();
        }
      } else {
        // devPrint('execute no args $sql');
        _ffiDb.execute(sql);
      }
    }
  }

  /// Log the result if needed.
  void logResult({String? result}) {
    if (result != null && (logLevel >= sqfliteLogLevelSql)) {
      _log('$_prefix $result');
    }
  }

  /// Log the sql statement if needed.
  void logSql({required String sql, List? sqlArguments, String? result}) {
    if (logLevel >= sqfliteLogLevelSql) {
      _log(
        '$_prefix $sql${(sqlArguments?.isNotEmpty ?? false) ? ' $sqlArguments' : ''}',
      );
      logResult(result: result);
    }
  }

  final _queuedHandlerLock = Lock();

  /// Run queued handlers
  Future<void> _runQueuedHandlers() async {
    if (_noTransactionHandlerQueue.isNotEmpty) {
      await _queuedHandlerLock.synchronized(() async {
        while (true) {
          if (_noTransactionHandlerQueue.isNotEmpty) {
            var queuedHandler = _noTransactionHandlerQueue.first;
            if (_currentTransactionId != null) {
              break;
            }
            await queuedHandler.run();
            _noTransactionHandlerQueue.removeAt(0);
          } else {
            break;
          }
        }
      });
    }
  }

  /// Run queued handlers
  Future<void> _cancelQueuedHandlers() async {
    if (_noTransactionHandlerQueue.isNotEmpty) {
      await _queuedHandlerLock.synchronized(() async {
        for (var queuedHandler in _noTransactionHandlerQueue) {
          queuedHandler.cancel();
        }
      });
    }
  }

  /// If a transaction is in progress and we are not in it, queue for later
  Future handleTransactionId(
    int? transactionId,
    Future Function() handler,
  ) async {
    if (_currentTransactionId == null) {
      // ignore transactionId, could be null or -1 or something else if closed...
      return await handler();
    } else if (transactionId == _currentTransactionId ||
        transactionId == paramTransactionIdValueForce) {
      try {
        return await handler();
      } on common.SqliteException catch (e) {
        // Check if the transaction has been rolledback already
        var transactionClosed = false;
        try {
          transactionClosed =
              (_currentTransactionId != null && _ffiDb.autocommit);
        } catch (_) {
          // Ignore errors to keep existing behavior if somehow autocommit is not yet available
        }
        if (transactionClosed) {
          /// Leaving the transaction.
          _currentTransactionId = null;
          throw _ffiWrapSqliteException(e)..transactionClosed = true;
        } else {
          rethrow;
        }
      } finally {
        // If we are no longer in a transaction, run queued action asynchronously
        if (_currentTransactionId == null) {
          unawaited(_runQueuedHandlers());
        }
      }
    } else {
      // Queue for later
      var queuedHandler = _QueuedHandler(handler);
      _noTransactionHandlerQueue.add(queuedHandler);
      return queuedHandler.future;
    }
  }

  void _handleReadOnly() {
    if (readOnly) {
      throw SqfliteFfiException(
        code: sqliteErrorCode,
        message: 'Database readonly',
      );
    }
  }

  /// Handle insert.
  Future<int?> handleInsert({required String sql, List? sqlArguments}) {
    return _handlerLock.synchronized(
      () => _handleInsert(sql: sql, sqlArguments: sqlArguments),
    );
  }

  Future<int?> _handleInsert({required String sql, List? sqlArguments}) async {
    _handleReadOnly();

    await _handleExecute(sql: sql, sqlArguments: sqlArguments);

    // null means no insert
    var id = _getLastInsertId();
    if (logLevel >= sqfliteLogLevelSql) {
      _log('$_prefix Inserted id $id');
    }
    return id;
  }

  /// Handle update or delete
  Future<int> handleUpdate({required String sql, List? sqlArguments}) {
    return _handlerLock.synchronized(
      () => _handleUpdate(sql: sql, sqlArguments: sqlArguments),
    );
  }

  Future<int> _handleUpdate({required String sql, List? sqlArguments}) async {
    _handleReadOnly();
    await _handleExecute(sql: sql, sqlArguments: sqlArguments);

    var rowCount = _getUpdatedRows();

    return rowCount;
  }

  /// Query handling.
  Future handleQuery({required String sql, List? sqlArguments, int? pageSize}) {
    return _handlerLock.synchronized(() {
      if (pageSize == null) {
        return _handleQuery(sqlArguments: sqlArguments, sql: sql);
      } else {
        return _handleQueryByPage(
          sqlArguments: sqlArguments,
          sql: sql,
          pageSize: pageSize,
        );
      }
    });
  }

  /// Query handling.
  Future _handleQuery({required String sql, List? sqlArguments}) async {
    var preparedStatement = _ffiDb.prepare(sql);

    try {
      logSql(sql: sql, sqlArguments: sqlArguments);

      var result = preparedStatement.select(_ffiArguments(sqlArguments));
      logResult(result: 'Found ${result.length} rows');
      return packResult(result);
    } finally {
      preparedStatement.close();
    }
  }

  Map _resultFromCursor(_SqfliteFfiCursorInfo cursorInfo) {
    var cursorId = cursorInfo.id;
    try {
      var cursor = cursorInfo.cursor;
      var columns = cursor.columnNames;
      var rows = <List<Object?>>[];

      while (true) {
        if (cursor.moveNext()) {
          var row = cursor.current;
          rows.add(row.values);
        } else {
          cursorInfo.atEnd = true;
          break;
        }
        if (rows.length >= cursorInfo.pageSize) {
          break;
        }
      }
      var pack = packColumnsRowsResult(columns, rows);
      if (!cursorInfo.atEnd) {
        pack[paramCursorId] = cursorInfo.id;
      }
      return pack;
    } catch (_) {
      _closeCursor(cursorId);
      rethrow;
    } finally {
      if (cursorInfo.atEnd) {
        _closeCursor(cursorId);
      }
    }
  }

  /// Query handling.
  Future<Object?> _handleQueryByPage({
    required String sql,
    List? sqlArguments,
    required int pageSize,
  }) async {
    var preparedStatement = _ffiDb.prepare(sql);

    logSql(sql: sql, sqlArguments: sqlArguments);

    var cursor = preparedStatement.selectCursor(_ffiArguments(sqlArguments));

    var cursorId = ++_lastCursorId;
    var cursorInfo = _SqfliteFfiCursorInfo(
      cursorId,
      preparedStatement,
      pageSize,
      cursor,
    );

    _cursors[cursorId] = cursorInfo;
    return _resultFromCursor(cursorInfo);
  }

  /// Query handling.
  Future handleQueryCursorNext({required int cursorId, bool? cancel}) {
    return _handlerLock.synchronized(() {
      return _handleQueryCursorNext(cursorId: cursorId, cancel: cancel);
    });
  }

  Future<Object?> _handleQueryCursorNext({
    required int cursorId,
    bool? cancel,
  }) async {
    if (logLevel >= sqfliteLogLevelVerbose) {
      logResult(
        result: 'queryCursorNext $cursorId${cancel == true ? ' (cancel)' : ''}',
      );
    }
    var cursorInfo = _cursors[cursorId];

    // Cancel?
    if (cancel == true) {
      _closeCursor(cursorId);
      return null;
    }

    if (cursorInfo == null) {
      throw StateError('Cursor $cursorId not found');
    }
    return _resultFromCursor(cursorInfo);
  }

  void _closeCursor(int cursorId) {
    // devPrint('Closing cursor $cursorId in ${_cursors.keys}');
    var info = _cursors.remove(cursorId);
    if (info != null) {
      if (logLevel >= sqfliteLogLevelVerbose) {
        logResult(result: 'Closing cursor $cursorId');
      }
      info.statement.close();
    }
  }

  /// Return the count of updated row.
  int _getUpdatedRows() {
    var rowCount = _ffiDb.updatedRows;
    if (logLevel >= sqfliteLogLevelSql) {
      _log('$_prefix Modified $rowCount rows');
    }
    return rowCount;
  }

  /// Handle batch.
  Future handleBatch({
    required List<SqfliteFfiOperation> operations,
    required bool noResult,
    required bool continueOnError,
  }) {
    return _handlerLock.synchronized(
      () => _handleBatch(
        operations: operations,
        noResult: noResult,
        continueOnError: continueOnError,
      ),
    );
  }

  Future _handleBatch({
    required List<SqfliteFfiOperation> operations,
    required bool noResult,
    required bool continueOnError,
  }) async {
    List<Map<String, Object?>>? results;
    if (!noResult) {
      results = <Map<String, Object?>>[];
    }

    for (var operation in operations) {
      // devPrint('operation $operation');
      Map<String, Object?> getErrorMap(SqfliteFfiException e) {
        return <String, Object?>{
          'error': <String, Object?>{
            'message': '$e',
            if (e.sql != null || e.sqlArguments != null)
              'data': {
                'sql': e.sql,
                if (e.sqlArguments != null) 'arguments': e.sqlArguments,
              },
          },
        };
      }

      void addResult(dynamic result) {
        if (!noResult) {
          results!.add(<String, Object?>{'result': result});
        }
      }

      void addError(dynamic e, [dynamic st]) {
        if (_debug && st != null) {
          _log('stack: $st');
        }
        SqfliteFfiException wrap(dynamic e) {
          return _ffiWrapAnyException(
            e,
            database: this,
            sql: operation.sql,
            sqlArguments: operation.sqlArguments,
          );
        }

        if (continueOnError) {
          if (!noResult) {
            results!.add(getErrorMap(wrap(e)));
          }
          // Check if the transaction has been rolledback already
          var transactionClosed = false;
          try {
            transactionClosed =
                (_currentTransactionId != null && _ffiDb.autocommit);
          } catch (_) {
            // Ignore errors to keep existing behavior if somehow autocommit is not yet available
          }
          if (transactionClosed) {
            /// Leaving the transaction.
            _currentTransactionId = null;
            throw wrap(e)..transactionClosed = true;
          }
        } else {
          throw wrap(e);
        }
      }

      switch (operation.method) {
        case methodInsert:
          {
            try {
              await _handleExecute(
                sql: operation.sql!,
                sqlArguments: operation.sqlArguments,
              );
              if (!noResult) {
                addResult(_getLastInsertId());
              }
            } catch (e, st) {
              addError(e, st);
            }

            break;
          }
        case methodExecute:
          {
            try {
              await _handleExecute(
                sql: operation.sql!,
                sqlArguments: operation.sqlArguments,
              );
              addResult(null);
            } catch (e) {
              addError(e);
            }

            break;
          }
        case methodQuery:
          {
            try {
              var result = await _handleQuery(
                sql: operation.sql!,
                sqlArguments: operation.sqlArguments,
              );
              addResult(result);
            } catch (e) {
              addError(e);
            }

            break;
          }
        case methodUpdate:
          {
            try {
              await _handleExecute(
                sql: operation.sql!,
                sqlArguments: operation.sqlArguments,
              );
              if (!noResult) {
                addResult(_getUpdatedRows());
              }
            } catch (e) {
              addError(e);
            }
            break;
          }
        default:
          throw UnsupportedError(
            'batch operation ${operation.method} not supported',
          );
      }
    }
    return results;
  }
}

SqfliteFfiHandler? _sqfliteFfiHandler;

/// Base handler, might be overriden by web implementation
SqfliteFfiHandler get sqfliteFfiHandler =>
    _sqfliteFfiHandler ??= sqfliteFfiHandlerIo;

set sqfliteFfiHandler(SqfliteFfiHandler handler) =>
    _sqfliteFfiHandler = handler;

/// Wrap SQL exception.
SqfliteFfiException ffiWrapSqliteException(
  common.SqliteException e, {
  String? code,
  Map<String, Object?>? details,
}) {
  return _ffiWrapSqliteException(e, code: code, details: details);
}

/// Wrap any exception.
SqfliteFfiException ffiWrapAnyException(Object e) {
  if (e is SqfliteFfiException) {
    return e;
  } else if (e is common.SqliteException) {
    return _ffiWrapSqliteException(e);
  }
  return SqfliteFfiException(code: sqliteErrorCode, message: e.toString());
}

/// Wrap SQL exception.
SqfliteFfiException _ffiWrapSqliteException(
  common.SqliteException e, {
  String? code,
  Map<String, Object?>? details,
}) {
  return SqfliteFfiException(
    // Hardcoded
    code: sqliteErrorCode,
    message: code == null ? '$e' : '$code: $e',
    details: details,
    resultCode: e.extendedResultCode,
  );
}

SqfliteFfiException _ffiWrapAnyException(
  dynamic e, {
  required SqfliteFfiDatabase? database,
  required String? sql,
  required List<Object?>? sqlArguments,
}) {
  if (e is SqfliteFfiException) {
    e.database ??= database;
    e.sql ??= sql;
    e.sqlArguments ??= sqlArguments;
    if (e.database != null || e.sql != null || e.sqlArguments != null) {
      e.details ??= <String, Object?>{
        if (e.database != null) 'database': e.database!.toDebugMap(),
        if (e.sql != null) 'sql': e.sql,
        if (e.sqlArguments != null) 'arguments': e.sqlArguments,
      };
    }
    return e;
  } else if (e is common.SqliteException) {
    return _ffiWrapAnyException(
      _ffiWrapSqliteException(e),
      database: database,
      sql: sql,
      sqlArguments: sqlArguments,
    );
  } else {
    return _ffiWrapAnyException(
      SqfliteFfiException(code: anyErrorCode, message: e.toString()),
      database: database,
      sql: sql,
      sqlArguments: sqlArguments,
    );
  }
}

/// Extension on MethodCall
extension SqfliteFfiMethodCallHandler on FfiMethodCall {
  /// Wrap the exception, keeping sql/sqlArguments in error
  SqfliteFfiException wrapAnyException(dynamic e) => _ffiWrapAnyException(
    e,
    database: getDatabase(),
    sql: getSql(),
    sqlArguments: getSqlArguments(),
  );

  /// Wrap the exception, keeping sql/sqlArguments in error
  SqfliteFfiException wrapAnyExceptionNoIsolate(dynamic e) =>
      wrapAnyException(e);

  /// Main handling.
  Future<dynamic> handleImpl() async {
    // devPrint('$this');
    try {
      if (_debug) {
        _log('handle $this');
      }
      dynamic result = await rawHandle();

      if (_debug) {
        _log('result: $result');
      }

      // devPrint('result: $result');
      return result;
    } catch (e, st) {
      // devPrint('st $st');
      if (_debug) {
        _log('error: $e');
        _log('st $st');
      }

      var ffiException = wrapAnyException(e);
      throw ffiException;
    } finally {
      // SR patch P11 (review P3-3): after this request released its handler lock, re-check idle waiters.
      if (_srIdleWaiters.isNotEmpty) scheduleMicrotask(_srNotifyIdleWaiters);
    }
  }

  Future _wrapSqlHandler(Future Function(SqfliteFfiDatabase database) handler) {
    var database = getDatabaseOrThrow();
    if (_srHostQuiesced || database._srQuiesced || database._srClosed) {
      throw _srQuiesced();
    }

    var transactionId = argumentsMap[paramTransactionId] as int?;
    final scopeRid = argumentsMap['srScope'] as int?;
    final cursorId = argumentsMap[paramCursorId] as int?;
    _srCheckContinuation(database, scopeRid, transactionId, cursorId);
    // SR patch P10: queued work (behind a transaction) is checked again right before it runs.
    return database.handleTransactionId(transactionId, () async {
      if (_srHostQuiesced || database._srQuiesced || database._srClosed) {
        throw _srQuiesced();
      }
      // P11: execution-time admission; a sealed scope never runs another request.
      _srCheckContinuation(database, scopeRid, transactionId, cursorId);
      final scope = _srAdmitScope(scopeRid);
      final before = database._currentTransactionId;
      Object? result;
      try {
        result = await handler(database);
        return result;
      } finally {
        _srAfterScoped(scope, database, before, result);
        scope?.release();
      }
    });
  }

  /// P11: a transaction/cursor begun under a scope is continued only by that same scope (an omitted or new
  /// rid cannot continue it). Untagged requests outside any scope-owned resource are unaffected.
  void _srCheckContinuation(
    SqfliteFfiDatabase database,
    int? scopeRid,
    int? transactionId,
    int? cursorId,
  ) {
    final tx = database._currentTransactionId;
    if (tx != null &&
        (transactionId == tx ||
            transactionId == paramTransactionIdValueForce)) {
      final owner = _srTxnOwner[(database.id, tx)];
      if (owner != null && owner != scopeRid) throw _srQuiesced();
    }
    if (cursorId != null) {
      final owner = _srCursorOwner[(database.id, cursorId)];
      if (owner != null && owner != scopeRid) throw _srQuiesced();
    }
  }

  _SrScope? _srAdmitScope(int? rid) {
    if (rid == null) return null;
    final scope = _srScopes.putIfAbsent(rid, () => _SrScope(rid));
    if (scope.sealed) throw _srQuiesced();
    scope.used = true;
    scope.inFlight++;
    return scope;
  }

  void _srAfterScoped(
    _SrScope? scope,
    SqfliteFfiDatabase database,
    int? before,
    Object? result,
  ) {
    final now = database._currentTransactionId;
    // A transaction that ended (commit, rollback or SQLite's automatic rollback) has no owner any more.
    if (before != null && now != before) {
      final owner = _srTxnOwner.remove((database.id, before));
      if (owner != null) {
        _srScopes[owner]?.transactions.remove((database.id, before));
      }
    }
    if (scope == null) return;
    if (before == null && now != null) {
      _srTxnOwner[(database.id, now)] = scope.rid;
      scope.transactions.add((database.id, now));
    }
    if (result is Map && result[paramCursorId] is int) {
      final c = result[paramCursorId] as int;
      _srCursorOwner[(database.id, c)] = scope.rid;
      scope.cursors.add((database.id, c));
    }
  }

  Future _wrapGlobalHandler(Future Function() handler) {
    return _globalHandlerLock.synchronized(() => handler());
  }

  /// Handle a method call.
  /// Transaction id should only be handle when running in an isolate
  /// or web worker
  Future<dynamic> rawHandle() async {
    // devPrint('Handle method $method options $arguments');
    switch (method) {
      case methodOpenDatabase:
        return await _wrapGlobalHandler(handleOpenDatabase);
      case methodCloseDatabase:
        return await _wrapGlobalHandler(handleCloseDatabase);
      case 'srHost':
        return <String, Object?>{'hostId': srHostId};
      case 'srControl':
        return srControl;
      case 'srQuiesceClose':
        return await _wrapGlobalHandler(srHandleQuiesceClose);
      case 'srOpenReserve':
        if (_srHostQuiesced) throw _srQuiesced();
        return srHandleOpenReserve();
      case 'srSettleOpens':
        return await _wrapGlobalHandler(() async => srHandleSettleOpens());
      case 'srSettleScope':
        return await srHandleSettleScope();
      case 'srWhenScopeFamilyIdle':
        return await srHandleWhenScopeFamilyIdle();
      case 'srDebugFailClose':
        // SR patch P10d test seam (debug builds only, asserts on): the next [times] closes of these handles fail.
        assert(() {
          for (final id in (argumentsMap['ids'] as List).cast<int>()) {
            _srDebugCloseFailures[id] = argumentsMap['times'] as int? ?? 1;
          }
          return true;
        }());
        return null;
      case 'srOpenStats':
        return <String, Object?>{'reservations': _srReservations.length};
      case 'srForgetReservation':
        srHandleForgetReservation();
        return null;
      case 'srRawRegister':
        if (_srHostQuiesced) throw _srQuiesced();
        return srRawRegister(srHostId);
      case 'srRawStart':
        return await srRawStart(
          argumentsMap,
          refused: (path) =>
              _srHostQuiesced ||
              _srQuiescedFamilies.any((f) => _srInFamily(path, f)),
          quiescedError: _srQuiesced,
        );
      case 'srRawSettle':
        return srRawSettle(argumentsMap, srHostId);
      case 'srRawStop':
        return await srRawStop(argumentsMap);
      case 'srRawForget':
        srRawForget(argumentsMap);
        return null;
      case 'srRawStats':
        return srRawStats();

      case methodQuery:
        return await _wrapSqlHandler(handleQuery);
      case methodQueryCursorNext:
        return await _wrapSqlHandler(handleQueryCursorNext);
      case methodExecute:
        return await _wrapSqlHandler(handleExecute);
      case methodInsert:
        return await _wrapSqlHandler(handleInsert);
      case methodUpdate:
        return await _wrapSqlHandler(handleUpdate);
      case methodBatch:
        return await _wrapSqlHandler(handleBatch);

      case methodGetDatabasesPath:
        return await _wrapGlobalHandler(handleGetDatabasesPath);
      case methodDeleteDatabase:
        return await _wrapGlobalHandler(handleDeleteDatabase);
      case methodDatabaseExists:
        return await _wrapGlobalHandler(handleDatabaseExists);
      case methodOptions:
        return await _wrapGlobalHandler(handleOptions);
      case methodWriteDatabaseBytes:
        return await _wrapGlobalHandler(handleWriteDatabaseBytes);
      case methodReadDatabaseBytes:
        return await _wrapGlobalHandler(handleReadDatabaseBytes);
      // compat
      case 'debugMode':
        return await handleDebugMode();
      default:
        throw ArgumentError('Invalid method $method $this');
    }
  }

  /// Default database path.
  String getDatabasesPath() {
    return sqfliteFfiHandler.getDatabasesPathPlatform();
  }

  /// Read arguments as a map;
  Map get argumentsMap => arguments as Map;

  /// Handle open database.
  Future<Map> handleOpenDatabase() async {
    // devPrint('handleOpenDatabase $argumentsMap');
    var path = argumentsMap['path'] as String;

    Map wrapDbId(int id) {
      return <String, Object?>{'id': id, 'srHost': srHostId};
    }

    var singleInstance = (argumentsMap['singleInstance'] as bool?) ?? false;
    var readOnly = (argumentsMap['readOnly'] as bool?) ?? false;
    final reservationId = argumentsMap['srReservation'] as int?;
    final reservation = reservationId == null
        ? null
        : _srReservations[reservationId];
    if (reservationId != null &&
        (reservation == null || reservation.state != 'reserved')) {
      throw _srQuiesced(); // cancelled by a reclaim (or never reserved here): never open late
    }
    final scopeRid = argumentsMap['srScope'] as int?;
    if (_srHostQuiesced ||
        _srScopes[scopeRid]?.sealed == true ||
        _srQuiescedFamilies.any((f) => _srInFamily(path, f))) {
      reservation?.state = 'cancelled';
      throw _srQuiesced();
    }
    if (singleInstance) {
      var database = ffiSingleInstanceDbs[path];
      if (database != null && !database._srClosed) {
        if (logLevel >= sqfliteLogLevelVerbose) {
          database.logResult(
            result: 'Reopening existing single database $database',
          );
        }
        reservation
          ?..state = 'reused'
          ..dbId = database.id;
        return wrapDbId(database.id);
      }
    }

    common.CommonDatabase ffiDb;
    _srPendingOpens++;
    try {
      ffiDb = await sqfliteFfiHandler.openPlatform(argumentsMap);
    } on common.SqliteException catch (e) {
      reservation?.state = 'failed';
      throw wrapSqlException(e, code: 'open_failed');
    } catch (_) {
      reservation?.state = 'failed';
      rethrow;
    } finally {
      _srPendingOpens--;
    }

    var id = ++_lastFfiId;
    var database = SqfliteFfiDatabase(
      id,
      ffiDb,
      singleInstance: singleInstance,
      path: path,
      readOnly: readOnly,
      logLevel: logLevel,
    );
    database.logResult(result: 'Opening database $database');
    if (singleInstance) {
      ffiSingleInstanceDbs[path] = database;
    }
    reservation
      ?..state = 'opened'
      ..dbId = id;
    return wrapDbId(id);
  }

  /// SR patch P8: reserve an open (nothing is opened yet).
  Map<String, Object?> srHandleOpenReserve() {
    final scopeRid = argumentsMap['srScope'] as int?;
    if (_srScopes[scopeRid]?.sealed == true) throw _srQuiesced();
    final r = _SrReservation(argumentsMap['path'] as String?);
    _srReservations[++_srLastReservation] = r;
    return {'hostId': srHostId, 'reservation': _srLastReservation};
  }

  /// SR patch P8: for a reclaim (global handler, so an open in flight finishes first). A reservation not
  /// yet used is cancelled (its open is refused if it still arrives). Per id: state and the db id it
  /// created; 'unknown' = never reserved here.
  Map<String, Object?> srHandleSettleOpens() {
    final ids = (argumentsMap['reservations'] as List).cast<int>();
    final status = <String, Object?>{};
    for (final id in ids) {
      final r = _srReservations[id];
      if (r == null) {
        status['$id'] = {'state': 'unknown'};
        continue;
      }
      if (r.state == 'reserved') r.state = 'cancelled';
      status['$id'] = {'state': r.state, 'dbId': r.dbId};
    }
    return {'hostId': srHostId, 'status': status};
  }

  /// SR patch P11 (ENGINE-ORPHAN 3.4): permanently seal control body scopes and report whether ALL their
  /// work ended. The reclaimer passes only rids native listed for a detached owner under its claim.
  /// Order: seal under the global lock only; wait for running requests outside it; then, per owned
  /// transaction under that DB's handler lock, roll back only if it is STILL that transaction and confirm
  /// autocommit. `quiescent` = nothing runs and nothing it owns is open; `busy` = something remains (or a
  /// rollback/close failed); `unknown` = this helper never issued that reservation.
  Future<Map<String, Object?>> srHandleSettleScope() async {
    final rids = (argumentsMap['scopes'] as List).cast<int>();
    final scopes = await _globalHandlerLock.synchronized(() {
      return [
        for (final rid in rids)
          _srScopes.putIfAbsent(rid, () => _SrScope(rid))..sealed = true,
      ];
    });
    final status = <String, Object?>{};
    for (final scope in scopes) {
      await scope.whenIdle();
      var failed = false;
      for (final t in scope.transactions.toList()) {
        final db = ffiDbs[t.$1];
        if (db == null || db._srClosed) {
          scope.transactions.remove(t);
          _srTxnOwner.remove(t);
          continue;
        }
        await db._handlerLock.synchronized(() {
          if (db._currentTransactionId == t.$2 && !db._ffiDb.autocommit) {
            try {
              db._ffiDb.execute('ROLLBACK');
            } catch (_) {
              failed = true;
            }
          }
          if (db._currentTransactionId == t.$2) {
            if (db._ffiDb.autocommit) {
              db._currentTransactionId = null;
            } else {
              failed = true;
              return;
            }
          }
          scope.transactions.remove(t);
          _srTxnOwner.remove(t);
        });
        if (db._currentTransactionId == null) {
          unawaited(db._runQueuedHandlers());
        }
      }
      for (final c in scope.cursors.toList()) {
        final db = ffiDbs[c.$1];
        if (db != null && !db._srClosed) {
          await db._handlerLock.synchronized(() {
            if (db._cursors.containsKey(c.$2)) db._closeCursor(c.$2);
          });
        }
        scope.cursors.remove(c);
        _srCursorOwner.remove(c);
      }
      final reservation = _srReservations[scope.rid];
      final known = scope.used || reservation != null;
      // Conservative family check: a request of this body that lost its tag (another zone's Future) cannot
      // be attributed, so ANY running request, open transaction, cursor or queued work on a handle of the
      // reserved family keeps the scope busy. Unrelated work only delays the evidence; it is never closed.
      final familyIdle =
          reservation?.path != null && _srFamilyIdle(reservation!.path!);
      status['${scope.rid}'] = !known
          ? 'unknown'
          : (failed || _srScopeOpenWork(scope) || !familyIdle
                ? 'busy'
                : 'quiescent');
    }
    return {'hostId': srHostId, 'status': status};
  }

  /// SR patch P11 (review P3-3): completes when the family reserved by `scope` has no running request, open
  /// transaction, cursor or queued work in this helper. Wake only — the caller settles again; nothing is
  /// closed or rolled back here. An unknown scope/reservation answers `unknown` at once.
  Future<Map<String, Object?>> srHandleWhenScopeFamilyIdle() async {
    final path = _srReservations[argumentsMap['scope'] as int]?.path;
    if (path == null) return {'hostId': srHostId, 'idle': 'unknown'};
    if (!_srFamilyIdle(path)) {
      final waiter = Completer<void>();
      _srIdleWaiters.add((path, waiter));
      await waiter.future;
    }
    return {'hostId': srHostId, 'idle': 'idle'};
  }

  /// SR patch P8: the live app no longer needs the record (its lease was retagged or released). An unused
  /// reservation is dropped too: a later open with it is refused (never reserved here any more).
  void srHandleForgetReservation() {
    _srReservations.remove(argumentsMap['reservation'] as int);
  }

  /// SR patch: quiesce a family and close the listed handles (plus every other handle of that family
  /// this helper still has), each after its running statement and with its cursors finalized. Late
  /// opens of the family and SQL on these handles are refused from now on. Queued SQL waiting behind
  /// an abandoned transaction is cancelled, not run. The receipt is kept per operation id; a repeat
  /// returns it unchanged. Per id: 'closed' (now), 'closed_before' (closed earlier through the
  /// patched close), 'unknown' (never seen here — not evidence of anything).
  Future<Map<String, Object?>> srHandleQuiesceClose() async {
    final operationId = argumentsMap['operationId'] as String;
    final family = argumentsMap['family'] as String;
    final ids = (argumentsMap['ids'] as List).cast<int>();
    final previous = _srReceipts[operationId];
    if (previous != null) return previous;
    _srQuiescedFamilies.add(family);
    for (final r in _srReservations.values) {
      if (r.state == 'reserved' && _srInFamily(r.path, family)) {
        r.state = 'cancelled';
      }
    }
    final targets = <SqfliteFfiDatabase>[
      for (final db in ffiDbs.values)
        if (!db._srClosed &&
            (ids.contains(db.id) || _srInFamily(db.path, family)))
          db,
    ];
    // Wait for a statement already running on each handle; queued SQL is cancelled by close().
    final failed = <int>[];
    final closedNow = await _srCloseTargets(targets, failed);
    final status = <String, String>{
      for (final id in ids)
        '$id': closedNow.contains(id)
            ? 'closed'
            : failed.contains(id)
            ? 'close_failed'
            : (ffiDbs[id]?._srClosed ?? false)
            ? 'closed_before'
            : 'unknown',
    };
    final receipt = <String, Object?>{
      'operationId': operationId,
      'hostId': srHostId,
      'family': family,
      'status': status,
      'closedIds': closedNow,
      'closeFailed': failed,
      'pendingOpens': _srPendingOpens,
    };
    // P10d: a receipt with a failed close is not stored — a repeat of this operation tries the close again.
    if (failed.isEmpty) _srReceipts[operationId] = receipt;
    return receipt;
  }

  /// Handle close database.
  Future handleCloseDatabase() async {
    var database = getDatabaseOrThrow();
    if (database.singleInstance) {
      ffiSingleInstanceDbs.remove(database.path);

      // Handle hot-restart for single instance
      // The dart code is killed but the native code remains
      // Remove the database from our cache
      tracker.markClosed(database._ffiDb);
    }
    database.close();
  }

  /// Find the database or throw.arguments
  ///
  /// Never null.
  SqfliteFfiDatabase getDatabaseOrThrow() {
    var database = getDatabase();
    if (database == null) {
      throw StateError('Database ${getDatabaseId()} not found');
    }
    return database;
  }

  /// Find the database.
  SqfliteFfiDatabase? getDatabase() {
    var id = getDatabaseId();
    if (id != null) {
      var database = ffiDbs[id];
      return database;
    }
    return null;
  }

  /// Get the id from the arguments.
  int? getDatabaseId() {
    if (arguments is Map) {
      return argumentsMap[paramId] as int?;
    }
    return null;
  }

  T? _getParam<T>(String key) {
    if (arguments is Map) {
      return argumentsMap[key] as T?;
    }
    return null;
  }

  /// Get the optional transaction id
  int? getTransactionId() => _getParam<int>(paramTransactionId);

  /// true if the map contains it but its value is null
  bool hasNullTransactionId() {
    if (arguments is Map) {
      return argumentsMap.containsKey(paramTransactionId) &&
          argumentsMap[paramTransactionId] == null;
    }
    return false;
  }

  /// null if no transaction change, true if begin, false if commit
  bool? getInTransactionChange() => _getParam<bool>(paramInTransaction);

  /// Get the sql command.
  String? getSql() => _getParam<String>(paramSql);

  /// Check if path in memory.
  bool isInMemory(String path) {
    return path == inMemoryDatabasePath;
  }

  /// Return the path argument if any
  String? getPath() {
    var path = _getParam<String>(paramPath);
    if ((path != null) && !isInMemory(path) && isRelative(path)) {
      path = join(getDatabasesPath(), path);
    }
    return path;
  }

  /// Get the `bytes` argument as Uint8List.
  Uint8List? getBytes() {
    var bytes = _getParam<Uint8List>(paramBytes);
    return bytes;
  }

  /// Check the arguments
  List<Object?>? getSqlArguments() {
    var sqlArguments = _getParam<List>(paramSqlArguments);
    if (sqlArguments != null) {
      // Check the argument, make it stricter
      for (var argument in sqlArguments) {
        if (argument == null) {
        } else if (argument is num) {
        } else if (argument is String) {
        } else if (argument is Uint8List) {
          // Support needed for the web and web only
        } else if (argument is BigInt) {
        } else {
          throw ArgumentError(
            'Invalid sql argument type \'${argument.runtimeType}\': $argument',
          );
        }
      }
    }
    return sqlArguments?.cast<Object?>();
  }

  /// Get the no result argument.
  bool getNoResult() {
    var noResult = argumentsMap['noResult'] as bool?;
    return noResult ?? false;
  }

  /// To ignore errors for batch.
  ///
  // 'continueOnError': true
  bool getContinueOnError() {
    var continueOnError = argumentsMap['continueOnError'] as bool?;
    return continueOnError ?? false;
  }

  /// Get the list of operations.
  List<SqfliteFfiOperation> getOperations() {
    var operations = <SqfliteFfiOperation>[];
    (argumentsMap['operations'] as List).cast<Map>().forEach((
      operationArgument,
    ) {
      operations.add(
        SqfliteFfiOperation()
          ..sql = operationArgument[paramSql] as String?
          ..sqlArguments = (operationArgument[paramSqlArguments] as List?)
              ?.cast<Object?>()
          ..method = operationArgument[paramMethod] as String,
      );
    });
    return operations;
  }

  /// Handle query.
  Future handleQuery(SqfliteFfiDatabase database) async {
    var sql = getSql()!;
    var sqlArguments = getSqlArguments();
    var pageSize = argumentsMap[paramCursorPageSize] as int?;

    return database.handleQuery(
      sqlArguments: sqlArguments,
      sql: sql,
      pageSize: pageSize,
    );
  }

  /// Handle query.
  Future handleQueryCursorNext(SqfliteFfiDatabase database) async {
    var database = getDatabaseOrThrow();
    var cursorId = argumentsMap[paramCursorId] as int;
    var cancel = argumentsMap[paramCursorCancel] as bool?;
    return database.handleQueryCursorNext(cursorId: cursorId, cancel: cancel);
  }

  /// Wrap SQL exception.
  SqfliteFfiException wrapSqlException(
    common.SqliteException e, {
    String? code,
    Map<String, Object?>? details,
  }) {
    return SqfliteFfiException(
      // Hardcoded
      code: sqliteErrorCode,
      message: code == null ? '$e' : '$code: $e',
      details: details,
      resultCode: e.extendedResultCode,
    );
  }

  /// Handle execute.
  Future<Object?> _handleExecute(SqfliteFfiDatabase database) async {
    var database = getDatabaseOrThrow();
    var sql = getSql()!;
    var sqlArguments = getSqlArguments();

    await database.handleExecute(sql: sql, sqlArguments: sqlArguments);

    return null;
  }

  /// Handle execute.
  Future<Object?> handleExecute(SqfliteFfiDatabase database) async {
    var inTransactionChange = getInTransactionChange();
    // Transaction v2
    var enteringTransaction =
        inTransactionChange == true && hasNullTransactionId();
    if (enteringTransaction) {
      database._currentTransactionId = ++database._lastTransactionId;
    }
    try {
      await _handleExecute(database);
    } catch (e) {
      // Revert if needed
      if (enteringTransaction) {
        database._currentTransactionId = null;
      }
      rethrow;
    }

    if (enteringTransaction) {
      return <String, Object?>{
        paramTransactionId: database._currentTransactionId,
      };
    } else if (inTransactionChange == false) {
      // We are leaving our current transaction
      database._currentTransactionId = null;
    }
    return null;
  }

  /// Handle options.
  Future handleOptions() async {
    if (arguments is Map) {
      if (argumentsMap.containsKey('logLevel')) {
        logLevel = (argumentsMap['logLevel'] as int?) ?? sqfliteLogLevelNone;
      }
      await sqfliteFfiHandler.handleOptionsPlatform(argumentsMap);
    }
    return null;
  }

  /// Handle debug mode. compat.
  Future handleDebugMode() async {
    if (arguments == true) {
      logLevel = sqfliteLogLevelVerbose;
    }
    return null;
  }

  /// Handle insert.
  Future<int?> handleInsert(SqfliteFfiDatabase database) async {
    var sql = getSql()!;
    var sqlArguments = getSqlArguments();
    return database.handleInsert(sql: sql, sqlArguments: sqlArguments);
  }

  /// Handle update or delete
  Future<int> handleUpdate(SqfliteFfiDatabase database) async {
    var sql = getSql()!;
    var sqlArguments = getSqlArguments();
    return database.handleUpdate(sql: sql, sqlArguments: sqlArguments);
  }

  /// Handle batch.
  Future handleBatch(SqfliteFfiDatabase database) {
    var operations = getOperations();
    var noResult = getNoResult();
    var continueOnError = getContinueOnError();
    return database.handleBatch(
      operations: operations,
      noResult: noResult,
      continueOnError: continueOnError,
    );
  }

  /// Get the databases path.
  Future handleGetDatabasesPath() async {
    return getDatabasesPath();
  }

  /// Handle delete database.
  Future<void> handleDeleteDatabase() async {
    var path = getPath();

    var singleInstanceDatabase = ffiSingleInstanceDbs[path];
    if (singleInstanceDatabase != null) {
      singleInstanceDatabase.close();
      ffiSingleInstanceDbs.remove(path);
    }

    // Ignore failure
    try {
      await sqfliteFfiHandler.deleteDatabasePlatform(path!);
    } catch (_) {}
  }

  /// Handle `databaseExists`.
  Future<bool> handleDatabaseExists() async {
    var path = getPath();
    return sqfliteFfiHandler.handleDatabaseExistsPlatform(path!);
  }

  /// Handle `readDatabaseBytes`.
  Future<Map> handleReadDatabaseBytes() async {
    var path = getPath();
    var bytes = await sqfliteFfiHandler.readDatabaseBytesPlatform(path!);
    return <String, Object?>{paramBytes: bytes};
  }

  /// Handle `writeDatabaseBytes`.
  Future<void> handleWriteDatabaseBytes() async {
    var path = getPath();
    var bytes = getBytes();
    return sqfliteFfiHandler.writeDatabaseBytesPlatform(path!, bytes!);
  }
}

/// Pack the result in the expected sqflite format.
Map<String, Object?> packResult(common.ResultSet result) {
  var columns = result.columnNames;
  var rows = result.rows;

  /// This is what sqflite expects as query response
  return packColumnsRowsResult(columns, rows);
}

/// Pack the result in the expected sqflite format.
Map<String, Object?> packColumnsRowsResult(
  List<String?> columns,
  List<List<Object?>> rows,
) {
  /// This is what sqflite expects as query response
  return <String, Object?>{'columns': columns, 'rows': rows};
}
