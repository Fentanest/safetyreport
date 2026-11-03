// Product-only bridge: core owns the actual permit, writer tx and auth checks.
library;

import 'package:sqflite/sqflite.dart'
    show Database, DatabaseExecutor, Transaction;
import '../../services/community_auth_service.dart';
import '../community_store.dart';
import '../v3/persistence.dart';
import 'auth_commit_fence.dart' as core;
import 'authorized_sql.dart';

class ProductAuthSessionReader implements AuthSessionReader {
  ProductAuthSessionReader([CommunityAuthService? service])
    : _service = service;
  final CommunityAuthService? _service;
  @override
  Future<AuthSessionIdentity?> readIdentity() async {
    try {
      core.AuthCommitFence.requireOutsideSql();
    } on core.AuthFenceWait catch (e, st) {
      AuthSqlInvocation.deny(AuthStale(e.code), st);
    }
    final session = await (_service ?? CommunityAuthService.instance)
        .externalAuthSession();
    if (session == null ||
        session.ownerId == null ||
        session.loginInstance == null) {
      return null;
    }
    return AuthSessionIdentity(
      owner: session.ownerId!,
      loginInstance: session.loginInstance!,
      usable: session.usable,
    );
  }
}

final class _ProductTicket implements AuthTicket {
  _ProductTicket(this.issuer, this.original, Map<String, Object?> view)
    : scope = Map.unmodifiable(view);
  final ProductAuthFence issuer;
  final core.AuthTicket original;
  @override
  final Map<String, Object?> scope;
  @override
  String get dbUuid => original.dbUuid;
  @override
  int get authGeneration => original.authGeneration;
  @override
  String get ownerId => original.ownerId;
  @override
  String get loginInstance => original.loginInstance;
}

class ProductAuthFence implements AuthFencePort {
  ProductAuthFence(CommunityStore store, String dbUuid)
    : fence = core.AuthCommitFence(store: store, dbUuid: dbUuid);
  final core.AuthCommitFence fence;
  static const scopeKeys = {
    'fingerprint',
    'dataset',
    'local',
    'connection',
    'epoch',
    'grant',
  };
  _ProductTicket _own(AuthTicket ticket) {
    if (ticket is! _ProductTicket ||
        !identical(ticket.issuer, this) ||
        !identical(
          ticket.original.execution,
          core.AuthExecutionContext.current,
        )) {
      AuthSqlInvocation.deny(const AuthStale('foreign_auth_ticket'));
    }
    return ticket;
  }

  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required core.AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async {
    if (core.AuthWriteContext.current != null ||
        UnitAuthSession.current != null) {
      AuthSqlInvocation.deny(const AuthStale('capture_after_prepare'));
    }
    AuthSessionIdentity? external;
    try {
      final original = await fence.captureTicket(
        execution: execution,
        readSession: () async {
          final s = await reader.readIdentity();
          external = s;
          return s == null
              ? null
              : core.ExternalAuthSession(
                  ownerId: s.owner,
                  loginInstance: s.loginInstance,
                  usable: s.usable,
                );
        },
      );
      if (scope.isEmpty) return _ProductTicket(this, original, const {});
      final c = original.scope.context;
      final projected = <String, Object?>{
        'fingerprint': c?['contributor_fingerprint'],
        'dataset': c?['dataset_key'],
        'local': original.scope.localDataset,
        'connection': c?['connection_id'],
        'epoch': c?['writer_epoch'],
        'grant': c?['consent_grant_id'],
      };
      if (c?['state'] != 'active' ||
          scope.length != scopeKeys.length ||
          !scopeKeys.every(scope.containsKey)) {
        throw const AuthUnavailable('stale_auth');
      }
      for (final key in scopeKeys) {
        final actual = projected[key], requested = scope[key];
        final valid = key == 'epoch'
            ? actual is int && actual > 0 && requested is int
            : actual is String && actual.isNotEmpty && requested is String;
        if (!valid || actual != requested) {
          throw const AuthUnavailable('stale_auth');
        }
      }
      return _ProductTicket(this, original, projected);
    } on core.AuthStorageWait {
      rethrow;
    } on core.AuthFenceWait catch (e) {
      if (e.code == 'auth_session_unavailable') {
        final s = external;
        throw AuthUnavailable(
          s == null || s.owner.isEmpty || s.loginInstance.isEmpty
              ? 'owner_unknown'
              : 'auth_session_unusable',
        );
      }
      if (e.code == 'db_incarnation_unavailable') {
        throw const AuthUnavailable('db_replaced');
      }
      if (const {'auth_unavailable', 'auth_row_invalid'}.contains(e.code)) {
        throw const AuthUnavailable('auth_fence_unavailable');
      }
      throw AuthUnavailable(e.code);
    }
  }

  @override
  Future<void> checkInTx(
    DatabaseExecutor tx,
    AuthTicket ticket,
    core.AuthWriteContext writeContext,
  ) async {
    try {
      final own = _own(ticket);
      writeContext.requireBoundExecutor(tx, own.original);
      await fence.requireAuthInTx(tx, own.original, writeContext);
    } on core.AuthStorageWait catch (e, st) {
      AuthSqlInvocation.deny(e, st);
    } on core.AuthFenceWait catch (e, st) {
      AuthSqlInvocation.deny(AuthStale(e.code), st);
    }
  }

  @override
  Future<T> withAuthWrite<T>({
    required AuthTicket ticket,
    required core.AuthExecutionContext execution,
    required AuthSqlAction<T> action,
  }) async {
    final own = _own(ticket);
    if (!identical(own.original.execution, execution) ||
        !identical(core.AuthExecutionContext.current, execution)) {
      AuthSqlInvocation.deny(const AuthStale('stale_execution'));
    }
    var returnedFalse = false;
    try {
      return await AuthSqlInvocation.run(
        (invocation) => fence.withAuthWrite<T>(
          ticket: own.original,
          action: (tx, wc) async {
            final result = await action(tx, wc);
            invocation.requireHealthy();
            returnedFalse = result == false;
            return result;
          },
        ),
      );
    } on core.AuthFenceWait catch (e) {
      if (e.code == 'db_incarnation_unavailable') {
        throw const AuthStale('db_replaced');
      }
      if (e.code == 'write_declined' && returnedFalse) {
        throw const AuthBusinessWriteDeclined();
      }
      if (const {
        'stale_auth',
        'scope_changed',
        'db_replaced',
        'stale_execution',
        'write_context_required',
        'auth_ticket_required',
      }.contains(e.code)) {
        throw AuthStale(e.code);
      }
      rethrow; // Storage/Capacity/native cleanup and other typed failures retain identity.
    }
  }
}

Future<bool> Function(DatabaseExecutor)? _domainGuard(
  Future<bool> Function(DatabaseExecutor)? guard,
) => guard == null
    ? null
    : (tx) async {
        try {
          if (!await guard(tx)) {
            AuthSqlInvocation.deny(const AuthStale('domain_guard'));
          }
          return true;
        } catch (e, st) {
          AuthSqlInvocation.deny(e, st);
        }
      };

/// SQL helper view: only the issuing bridge unwraps the original core ticket.
Future<SqlV3State> authorizedV3State({
  required Transaction tx,
  required core.AuthWriteContext writeContext,
  required AuthTicket ticket,
  required String scope,
  Future<bool> Function(DatabaseExecutor)? transactionCurrent,
}) async {
  if (ticket is! _ProductTicket) {
    AuthSqlInvocation.deny(const AuthStale('foreign_auth_ticket'));
  }
  await ticket.issuer.checkInTx(tx, ticket, writeContext);
  return SqlV3State(
    tx,
    scope,
    authTicket: ticket.original,
    authContext: writeContext,
    transactionCurrent: _domainGuard(transactionCurrent),
  );
}

/// Root view creates no SQL. Every atomic/init call delegates to the supplied
/// original unit runner. Raw root mutations remain the store owner's boundary.
SqlV3State authorizedV3StateRoot({
  required Database database,
  required AuthTicket ticket,
  required UnitSqlRunner write,
  required String scope,
  Future<bool> Function(DatabaseExecutor)? transactionCurrent,
}) {
  if (core.AuthWriteContext.current != null) {
    AuthSqlInvocation.deny(const AuthStale('root_state_inside_write'));
  }
  if (ticket is! _ProductTicket ||
      !identical(database, ticket.issuer.fence.store.db)) {
    AuthSqlInvocation.deny(const AuthStale('foreign_auth_ticket'));
  }
  ticket.issuer._own(ticket);
  return SqlV3State(
    database,
    scope,
    authTicket: ticket.original,
    transactionCurrent: _domainGuard(transactionCurrent),
    writeExecutor: <T>(action) => write<T>((tx, wc) async {
      await ticket.issuer.checkInTx(tx, ticket, wc);
      return action(tx);
    }),
  );
}

/// Per-engine bound-store lazy resolver. Registration opens nothing, and a
/// captured ticket always delegates to the SAME issuer rather than a new factory.
class LazyProductAuthFence implements AuthFencePort {
  LazyProductAuthFence(this.store, this.factory);
  final CommunityStore store;
  final AuthFenceFactory? Function() factory;
  String? _dbUuid;
  final _issued = Expando<AuthFencePort>('auth issuer');
  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required core.AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async {
    final uuid = execution.identity.dbUuid;
    if (_dbUuid != null && _dbUuid != uuid) {
      throw const AuthUnavailable('db_replaced');
    }
    final make = factory();
    if (make == null) throw const AuthUnavailable('auth_fence_unavailable');
    final issuer = make(store, uuid);
    final ticket = await issuer.captureTicket(
      reader,
      execution: execution,
      scope: scope,
    );
    _dbUuid = uuid;
    _issued[ticket] = issuer;
    return ticket;
  }

  AuthFencePort _issuer(AuthTicket ticket) {
    final issuer = _issued[ticket];
    if (issuer == null) {
      AuthSqlInvocation.deny(const AuthStale('foreign_auth_ticket'));
    }
    return issuer;
  }

  @override
  Future<T> withAuthWrite<T>({
    required AuthTicket ticket,
    required core.AuthExecutionContext execution,
    required AuthSqlAction<T> action,
  }) => _issuer(
    ticket,
  ).withAuthWrite(ticket: ticket, execution: execution, action: action);
  @override
  Future<void> checkInTx(
    DatabaseExecutor tx,
    AuthTicket ticket,
    core.AuthWriteContext wc,
  ) => _issuer(ticket).checkInTx(tx, ticket, wc);
}
