// Authprod contract §2: SQL-only actions on the original entered unit's writer.
library;

import 'dart:async';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor, Transaction;
import 'auth_commit_fence.dart' as core;
import '../community_store.dart';

typedef AuthSqlAction<T> =
    Future<T> Function(Transaction tx, core.AuthWriteContext writeContext);
typedef UnitSqlRunner = Future<T> Function<T>(AuthSqlAction<T> action);
typedef WriteRunner =
    Future<T> Function<T>(AuthTicket ticket, AuthSqlAction<T> action);
typedef AuthFenceFactory =
    AuthFencePort Function(CommunityStore store, String dbUuid);

class AuthSessionIdentity {
  const AuthSessionIdentity({
    required this.owner,
    required this.loginInstance,
    this.usable = true,
  });
  final String owner, loginInstance;
  final bool usable;
}

abstract interface class AuthSessionReader {
  Future<AuthSessionIdentity?> readIdentity();
}

/// Immutable read surface. Production instances are privately minted wrappers,
/// never reconstructed DTOs. Expired views remain data for read-only due only.
abstract interface class AuthTicket {
  String get dbUuid;
  int get authGeneration;
  String get ownerId;
  String get loginInstance;
  Map<String, Object?> get scope;
}

class AuthUnavailable implements Exception {
  const AuthUnavailable(this.reason);
  final String reason;
  @override
  String toString() => 'AuthUnavailable($reason)';
}

class AuthStale implements Exception {
  const AuthStale(this.reason);
  final String reason;
  @override
  String toString() => 'AuthStale($reason)';
}

/// Only the exact common false-action rollback maps to this business outcome.
class AuthBusinessWriteDeclined implements Exception {
  const AuthBusinessWriteDeclined();
}

abstract interface class AuthFencePort {
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required core.AuthExecutionContext execution,
    required Map<String, Object?> scope,
  });
  Future<T> withAuthWrite<T>({
    required AuthTicket ticket,
    required core.AuthExecutionContext execution,
    required AuthSqlAction<T> action,
  });
  Future<void> checkInTx(
    DatabaseExecutor tx,
    AuthTicket ticket,
    core.AuthWriteContext writeContext,
  );
}

class UnavailableAuthFence implements AuthFencePort {
  const UnavailableAuthFence();
  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required core.AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async => throw const AuthUnavailable('auth_fence_unavailable');
  @override
  Future<T> withAuthWrite<T>({
    required AuthTicket ticket,
    required core.AuthExecutionContext execution,
    required AuthSqlAction<T> action,
  }) async => throw const AuthUnavailable('auth_fence_unavailable');
  @override
  Future<void> checkInTx(
    DatabaseExecutor tx,
    AuthTicket ticket,
    core.AuthWriteContext writeContext,
  ) async => throw const AuthUnavailable('auth_fence_unavailable');
}

class UnavailableAuthSessionReader implements AuthSessionReader {
  const UnavailableAuthSessionReader();
  @override
  Future<AuthSessionIdentity?> readIdentity() async => null;
}

/// Volatile failure latch of ONE writer invocation, not authority or a counter.
/// A caught explicit check/domain denial cannot silently commit later SQL.
class AuthSqlInvocation {
  static final Object _zone = Object();
  static AuthSqlInvocation? get current =>
      Zone.current[_zone] as AuthSqlInvocation?;
  Object? _failure;
  StackTrace? _stack;
  static Never deny(Object error, [StackTrace? stack]) {
    final current = AuthSqlInvocation.current;
    if (current != null && current._failure == null) {
      current._failure = error;
      current._stack = stack ?? StackTrace.current;
    }
    Error.throwWithStackTrace(error, stack ?? StackTrace.current);
  }

  void requireHealthy() {
    if (_failure != null) Error.throwWithStackTrace(_failure!, _stack!);
  }

  static Future<T> run<T>(Future<T> Function(AuthSqlInvocation) action) {
    if (current != null || core.AuthWriteContext.current != null) {
      deny(const AuthStale('nested_auth_write'));
    }
    final invocation = AuthSqlInvocation();
    return runZoned(() => action(invocation), zoneValues: {_zone: invocation});
  }
}

/// One original unit's body phase. Original writer futures are enrolled before
/// any action begins; timeout wrappers cannot replace their actual lifetime.
class UnitAuthSession {
  UnitAuthSession._(this.authority, this.ticket, this.execution, this.children);
  final AuthFencePort authority;
  final AuthTicket ticket;
  final core.AuthExecutionContext execution;
  final List<Future<Object?>> children;
  final List<Future<void>> _writes = [];
  bool _open = true;
  static final Object _zone = Object();
  static UnitAuthSession? get current =>
      Zone.current[_zone] as UnitAuthSession?;

  /// Revoke new invocations only; never cancels an actual SQL/Close Future.
  void seal() => _open = false;

  /// SQL helper validation for a runner-owned tx. This remains usable by an
  /// already InUse original SQL Future after seal(), but never after WC close.
  Future<void> requireInTx(
    DatabaseExecutor tx,
    core.AuthWriteContext context,
  ) async {
    if (!identical(current, this) ||
        !identical(core.AuthExecutionContext.current, execution)) {
      AuthSqlInvocation.deny(const AuthStale('unit_execution_required'));
    }
    await authority.checkInTx(tx, ticket, context);
  }

  Future<T> write<T>(AuthSqlAction<T> action) {
    if (!_open ||
        !identical(current, this) ||
        !identical(core.AuthExecutionContext.current, execution)) {
      AuthSqlInvocation.deny(const AuthStale('unit_execution_closed'));
    }
    if (core.AuthWriteContext.current != null) {
      AuthSqlInvocation.deny(const AuthStale('nested_auth_write'));
    }
    final settled = Completer<T>();
    // Observe errors for joining; the returned original Future still propagates
    // them to the SQL caller. Domain code owns its business result mapping.
    _writes.add(
      settled.future.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    Future<T>.sync(
      () => authority.withAuthWrite<T>(
        ticket: ticket,
        execution: execution,
        action: action,
      ),
    ).then(settled.complete, onError: settled.completeError);
    return settled.future;
  }

  static Future<T> run<T>({
    required AuthFencePort authority,
    required AuthTicket ticket,
    required core.AuthExecutionContext execution,
    required List<Future<Object?>> children,
    required Future<T> Function(UnitAuthSession) body,
  }) async {
    if (current != null ||
        !identical(core.AuthExecutionContext.current, execution)) {
      AuthSqlInvocation.deny(const AuthStale('unit_execution_required'));
    }
    final session = UnitAuthSession._(authority, ticket, execution, children);
    try {
      return await runZoned(() => body(session), zoneValues: {_zone: session});
    } finally {
      session.seal();
      // The context remains active until original SQL/Close and registered HTTP
      // children settle. Child errors are observed by their original owners.
      for (var i = 0; i < session._writes.length; i++) {
        await session._writes[i];
      }
      for (var i = 0; i < children.length; i++) {
        await children[i].then<void>(
          (_) {},
          onError: (Object _, StackTrace _) {},
        );
      }
    }
  }
}
