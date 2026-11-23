part of 'database_storage.dart';

final _controlStorageKey = Object(), _controlStorageAdmissionKey = Object();

final class _ControlStorageAdmission {
  _ControlStorageAdmission(this.scope);
  final ControlStorageScope scope;
  bool active = true;
}

final _knownControlDatabases = Expando<bool>();

/// Opaque acknowledgment from the original storage manager. No caller boolean,
/// native root, unrelated connection or completion result grants this receipt.
final class ControlStorageCloseAck {
  ControlStorageCloseAck._(this._scope, this._revision);
  final ControlStorageScope _scope;
  final int _revision;
  bool belongsTo(ControlStorageScope scope) =>
      identical(scope, _scope) &&
      scope._closed &&
      scope._revision == _revision &&
      scope._pending.isEmpty &&
      scope._tokens.isEmpty &&
      scope._databases.isEmpty;
  @override
  String toString() => 'ControlStorageCloseAck';
}

final class _ControlDatabase {
  _ControlDatabase(this.db, this.handle, this.backend, this.id);
  final Database db;
  final _Handle? handle;
  final DatabaseFactory? backend;
  final Object? id;
  bool confirmed = false;
  Future<void> close() async {
    if (confirmed) return;
    final h = handle;
    if (h == null) throw const DatabaseStorageBusy();
    if (h.activeControlCalls.isNotEmpty ||
        (h.transaction?.live == true &&
            !identical(h.transaction!.controlOwner, h.controlOwner)) ||
        h.cursors.values.any(
          (token) =>
              token.live && !identical(token.controlOwner, h.controlOwner),
        )) {
      throw const DatabaseStorageBusy();
    }
    // Same manager admission boundary as every accepted SQL call: no new
    // borrower can start between this final observation and the raw close.
    h.controlClosing = true;
    if (h.rawCloseAcknowledged &&
        !h.connection.live &&
        !(h.transaction?.live ?? false) &&
        !h.cursors.values.any((t) => t.live) &&
        !identical(DatabaseStorage._handles[backend]?[id], h)) {
      confirmed = true;
      return; // An original owner already closed/released this exact handle.
    }
    if (!identical(DatabaseStorage._handles[backend]?[id], h)) {
      throw const DatabaseStorageBusy();
    }
    if (h.rawCloseAcknowledged) {
      // Retry only this manager's remaining release, under its original raw
      // SQLite close ACK. Never close an unrelated/replacement connection.
      await DatabaseStorage._invoke(backend!, 'closeDatabase', {'id': id});
    } else {
      await db.close();
    }
    if (!h.rawCloseAcknowledged ||
        h.connection.live ||
        (h.transaction?.live ?? false) ||
        h.cursors.values.any((t) => t.live) ||
        identical(DatabaseStorage._handles[backend]?[id], h)) {
      throw const DatabaseStorageBusy();
    }
    confirmed = true;
  }
}

/// One explicit control-related scope. It observes only work enrolled through
/// run() and the existing manager calls made in that zone. It is not an app-wide
/// I/O monitor. Tokens stay owned by their original manager; no release semantics
/// or database format is replaced here. Independently opened connections remain
/// borrowed and are never force-closed by this scope.
final class ControlStorageScope {
  ControlStorageScope._(this._onCompletionProgress);
  static ControlStorageScope create({void Function()? onCompletionProgress}) =>
      ControlStorageScope._(onCompletionProgress);
  final void Function()? _onCompletionProgress;
  static ControlStorageScope? get _current =>
      Zone.current[_controlStorageKey] as ControlStorageScope?;
  final Set<Future<void>> _pending = {};
  final Set<_Token> _tokens = {};
  final Map<Database, _ControlDatabase> _databases = {};
  bool _sealed = false, _closed = false;
  int _revision = 0;
  Future<ControlStorageCloseAck>? _closing;
  ControlStorageCloseAck? _ack;

  void _admit({bool continuation = false}) {
    final admitted =
        Zone.current[_controlStorageAdmissionKey] as _ControlStorageAdmission?;
    if (_closed ||
        (_sealed &&
            !(continuation &&
                admitted != null &&
                identical(admitted.scope, this) &&
                admitted.active))) {
      throw const DatabaseStorageBusy();
    }
  }

  /// Registers before invoking the original raw factory, including synchronous
  /// start failure. A timeout wrapper must not replace that raw future.
  Future<T> run<T>(Future<T> Function() rawStart) {
    _admit();
    return _observe(rawStart);
  }

  /// Enroll a completion attempt's compatibility finalizer without treating its
  /// own completion as an external retry trigger. Real token releases still do.
  Future<T> runCompletionFinalizer<T>(Future<T> Function() rawStart) {
    _admit();
    return _observe(rawStart, notifyCompletion: false);
  }

  Future<T> _observe<T>(
    Future<T> Function() rawStart, {
    bool cleanup = false,
    bool notifyCompletion = true,
  }) {
    if (_closed) throw const DatabaseStorageBusy();
    if (!cleanup) _admit(continuation: true);
    final done = Completer<void>();
    _pending.add(done.future);
    _revision++;
    final admission = _ControlStorageAdmission(this);
    final Future<T> actual = runZoned(
      () => Future<T>.sync(rawStart),
      zoneValues: {
        _controlStorageKey: this,
        _controlStorageAdmissionKey: admission,
      },
    );
    return actual.whenComplete(() {
      admission.active = false;
      _pending.remove(done.future);
      _revision++;
      done.complete();
      if (!cleanup && notifyCompletion) _onCompletionProgress?.call();
    });
  }

  void _token(_Token token) {
    _tokens.add(token);
    _revision++;
  }

  void _released(_Token token) {
    if (_tokens.remove(token)) {
      _revision++;
      _onCompletionProgress?.call();
    }
  }

  void _database(Database db, _Handle? handle, DatabaseFactory? backend) {
    final known = _knownControlDatabases[db] == true;
    _knownControlDatabases[db] = true;
    final owned = handle == null
        ? !known
        : identical(handle.controlOwner, this);
    if (owned && !_databases.containsKey(db)) {
      _databases[db] = _ControlDatabase(
        db,
        handle,
        backend,
        db is SqfliteDatabase ? db.id : null,
      );
      _revision++;
    }
  }

  /// Stops new roots/actions while already accepted raw continuations can end.
  /// This only removes authority; it cannot mint a completion acknowledgment.
  void seal() => _sealed = true;

  /// Source sealing closes enrollment before joining every accepted raw call.
  /// Close failure keeps exact manager records and scope; retry neither invents
  /// a receipt nor selects replacement resources. Cache is bounded to this scope.
  Future<ControlStorageCloseAck> closeRelated() {
    final ack = _ack;
    if (ack != null) return Future.value(ack);
    final pending = _closing;
    if (pending != null) return pending;
    _sealed = true;
    final done = Completer<ControlStorageCloseAck>();
    final flight = done.future;
    _closing = flight; // enroll before even a synchronous close callback
    Future<ControlStorageCloseAck>.sync(_closeRelated).then(
      (ack) {
        if (identical(_closing, flight)) _closing = null;
        done.complete(ack);
      },
      onError: (Object error, StackTrace stack) {
        if (identical(_closing, flight)) _closing = null;
        done.completeError(error, stack);
      },
    );
    return flight;
  }

  Future<ControlStorageCloseAck> _closeRelated() async {
    while (_pending.isNotEmpty) {
      await Future.wait(_pending.toList());
    }
    while (_databases.isNotEmpty) {
      for (final database in _databases.values.toList()) {
        await _observe(
          () =>
              runZoned(database.close, zoneValues: {_controlStorageKey: this}),
          cleanup: true,
        );
        _databases.remove(database.db);
        _revision++;
        _onCompletionProgress?.call();
      }
    }
    while (_pending.isNotEmpty) {
      await Future.wait(_pending.toList());
    }
    if (_tokens.isNotEmpty) throw const DatabaseStorageBusy();
    _closed = true;
    return _ack = ControlStorageCloseAck._(this, _revision);
  }
}
