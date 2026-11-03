// Bounded per-unit continuation, not a worker/permission transfer. The caller
// supplies the actual native entered-unit owner and registers the actual Future.
library;

import 'dart:async';
import 'auth_commit_fence.dart' as core;
import 'authorized_sql.dart';

enum PreparedUnitCommand { start, skip }

typedef EnterAuthUnit<T> =
    Future<T?> Function(
      Future<T?> Function(
        core.AuthExecutionContext execution,
        List<Future<Object?>> children,
      )
      body,
    );

class PreparedAuthUnit<T> {
  PreparedAuthUnit._();
  final _ready = Completer<AuthTicket>();
  final _command = Completer<PreparedUnitCommand>();
  final _actual = Completer<T?>();
  bool _prepared = false, _cancelled = false;
  UnitAuthSession? _session;
  Future<AuthTicket> get prepared => _ready.future;
  Future<T?> get actual => _actual.future;
  bool get decided => _command.isCompleted;
  bool start() {
    if (!_prepared) throw StateError('unit_not_prepared');
    return _decide(PreparedUnitCommand.start);
  }

  bool skip() {
    _cancelled = true;
    _session?.seal();
    return _decide(PreparedUnitCommand.skip);
  }

  bool _decide(PreparedUnitCommand command) {
    if (_command.isCompleted) return false;
    _command.complete(command);
    return true;
  }

  static PreparedAuthUnit<T> launch<T>({
    required EnterAuthUnit<T> enter,
    required AuthFencePort authority,
    required AuthSessionReader reader,
    required Future<Map<String, Object?>> Function() scope,
    required Future<T> Function(UnitAuthSession) body,
    required void Function(Future<Object?> actual) track,
  }) {
    final task = PreparedAuthUnit<T>._();
    // Enroll before native/SQL/external read first await. Both public Futures
    // remain error-bearing; these observers only prevent an abandoned command
    // path from generating an unhandled error while its controller joins it.
    task.prepared.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    task.actual.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    try {
      track(task.actual);
    } catch (error, stack) {
      task.skip();
      task._ready.completeError(error, stack);
      task._actual.completeError(error, stack);
      return task;
    }
    Future<T?>.sync(
      () => enter((execution, children) async {
        try {
          final requested = await scope();
          final ticket = await authority.captureTicket(
            reader,
            execution: execution,
            scope: requested,
          );
          task._prepared = true;
          task._ready.complete(ticket);
          final command = await task._command.future;
          if (command == PreparedUnitCommand.skip || task._cancelled) {
            return null;
          }
          return await UnitAuthSession.run<T?>(
            authority: authority,
            ticket: ticket,
            execution: execution,
            children: children,
            body: (session) async {
              task._session = session;
              if (task._cancelled) return null;
              return body(session);
            },
          );
        } finally {
          for (var i = 0; i < children.length; i++) {
            await children[i].then<void>(
              (_) {},
              onError: (Object _, StackTrace _) {},
            );
          }
        }
      }),
    ).then(
      (value) {
        if (!task._ready.isCompleted) {
          task._ready.completeError(const AuthUnavailable('unit_not_entered'));
        }
        task._actual.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        task.skip(); // settle a controller decision even if entry/capture failed
        if (!task._ready.isCompleted) task._ready.completeError(error, stack);
        task._actual.completeError(error, stack);
      },
    );
    return task;
  }
}

/// Controller-side commands/observations only. All gate/body creation remains
/// in each task's original execution zone, and every exit can finally close().
class PreparedAuthGroup<T> {
  final List<PreparedAuthUnit<T>> _tasks = [];
  final List<AuthTicket> _tickets = [];
  bool _sealed = false, _failed = false;
  int _next = 0;
  List<AuthTicket> get tickets => List.unmodifiable(_tickets);
  Future<AuthTicket> prepare(PreparedAuthUnit<T> Function() launch) async {
    if (_sealed || _failed) throw StateError('preparation_closed');
    final task = launch();
    _tasks.add(task);
    try {
      final ticket = await task.prepared;
      if (_tickets.isNotEmpty) {
        final anchor = _tickets.first;
        if (ticket.dbUuid != anchor.dbUuid ||
            ticket.authGeneration != anchor.authGeneration ||
            ticket.ownerId != anchor.ownerId ||
            ticket.loginInstance != anchor.loginInstance) {
          throw const AuthUnavailable('stale_auth');
        }
      }
      _tickets.add(ticket);
      return ticket;
    } catch (_) {
      _failed = true;
      rethrow;
    }
  }

  void seal() {
    if (_failed || _tickets.length != _tasks.length) {
      throw StateError('preparation_failed');
    }
    _sealed = true;
  }

  Future<T?> runNext() async {
    if (!_sealed || _failed || _next >= _tasks.length) {
      throw StateError('unit_not_ready');
    }
    final task = _tasks[_next++];
    task.start();
    try {
      return await task.actual;
    } catch (_) {
      _failed = true;
      rethrow;
    }
  }

  /// Join all tasks even when one fails. Cleanup errors remain errors, never a
  /// declaration that a native owner/permit has ended successfully.
  Future<void> close() async {
    _sealed = true;
    for (final task in _tasks) {
      task.skip();
    }
    Object? failure;
    StackTrace? stack;
    for (final task in _tasks) {
      try {
        await task.actual;
      } catch (e, st) {
        failure ??= e;
        stack ??= st;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, stack!);
  }
}
