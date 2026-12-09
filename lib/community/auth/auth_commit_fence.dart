import 'fence_facts.dart';
import '../diagnostics/runtime_diagnostics.dart';
import 'dart:async';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../community_store.dart';
import '../../services/sync_operation_admission.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart'
    show kIsWeb, defaultTargetPlatform, TargetPlatform, visibleForTesting;

import '../reconfirmation/reconfirmation_execution.dart';

part 'auth_transition.dart';
part 'auth_session_latch.dart';
part 'auth_session_transitions.dart';
part 'auth_product_lifecycle.dart';

const authGenerationMax = 0x7fffffffffffffff;

class AuthFenceWait implements Exception {
  const AuthFenceWait(this.code);
  final String code;
  @override
  String toString() => 'AuthFenceWait($code)';
}

/// Retire the current upload unit before the next fresh sharing check.
final class AuthFreshSharingRequired extends AuthFenceWait {
  const AuthFreshSharingRequired() : super('fresh_status_required');
}

/// Actual canonical UUID observation issued only by this SQL/storage reader.
/// Caller DTOs/booleans cannot manufacture a mismatch notification authority.
final class AuthDbObservation {
  AuthDbObservation._(this.execution, this.expectedDbUuid, this.observedDbUuid);
  final AuthExecutionContext execution;
  final String expectedDbUuid;
  final String? observedDbUuid;
  bool belongsTo(AuthNativeWritePort port) =>
      identical(execution.port, port) &&
      execution.identity.same(port.identity) &&
      expectedDbUuid == port.identity.dbUuid;
  @override
  String toString() => 'AuthDbObservation';
}

final class AuthDbObservedMismatch extends AuthFenceWait {
  AuthDbObservedMismatch._(this.observation, {this.notificationFailure})
    : super('db_replaced');
  final AuthDbObservation observation;

  /// A failed native notification is still pending in the original source.
  /// Preserve the SQL mismatch as the primary failure instead of replacing it.
  final Object? notificationFailure;
}

class AuthCapacityWait extends AuthFenceWait {
  const AuthCapacityWait() : super('CapacityWait');
}

class AuthStorageWait extends AuthFenceWait {
  const AuthStorageWait() : super('StorageWait');
}

class AuthTransitionRequired extends AuthFenceWait {
  const AuthTransitionRequired(
    this.session, {
    this.blockedByLocalAdmission = false,
  }) : super('AuthTransitionRequired');

  final ExternalAuthSession session;

  /// An admission owner in this isolate refused a new transition.
  final bool blockedByLocalAdmission;
}

enum AuthPhase { stable, transitioning, loggedOut, reauthRequired }

String authPhaseName(AuthPhase p) => switch (p) {
  AuthPhase.stable => 'stable',
  AuthPhase.transitioning => 'transitioning',
  AuthPhase.loggedOut => 'logged_out',
  AuthPhase.reauthRequired => 'reauth_required',
};
AuthPhase _phase(Object? p) => switch (p) {
  'stable' => AuthPhase.stable,
  'transitioning' => AuthPhase.transitioning,
  'logged_out' => AuthPhase.loggedOut,
  'reauth_required' => AuthPhase.reauthRequired,
  _ => throw const AuthFenceWait('auth_row_invalid'),
};
bool _text(Object? v) => v is String && v.isNotEmpty;
void _require(bool ok, String code) {
  if (!ok) throw AuthFenceWait(code);
}

/// One external read, outside SQL. A credential reference, not write authority.
class ExternalAuthSession {
  const ExternalAuthSession({
    this.ownerId,
    this.loginInstance,
    required this.usable,
  });
  final String? ownerId, loginInstance;
  final bool usable;
  bool matches(String? owner, String? login) =>
      ownerId == owner && loginInstance == login;
}

/// Immutable exact local/binding snapshot. Null context is a real no-context
/// state; it does not waive a consumer's consent/lease/business preconditions.
class AuthScopeSnapshot {
  AuthScopeSnapshot._(this.localDataset, this.context);
  final String localDataset;
  final Map<String, Object?>? context;
  static const fields = [
    'state',
    'dataset_key',
    'contributor_fingerprint',
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
  ];
  static Future<AuthScopeSnapshot> read(DatabaseExecutor ex) async {
    final local = await FenceFacts.metaRows(ex, 'local_dataset_id');
    _require(
      local.length == 1 && _text(local.single['value']),
      'scope_unavailable',
    );
    final rows = await FenceFacts.contextRows(ex);
    return AuthScopeSnapshot._(
      local.single['value'] as String,
      rows.isEmpty
          ? null
          : Map.unmodifiable({for (final k in fields) k: rows.single[k]}),
    );
  }

  Future<bool> matches(DatabaseExecutor ex) async {
    final live = await read(ex);
    return localDataset == live.localDataset &&
        jsonEncode(context) == jsonEncode(live.context);
  }
}

/// Native execution identity only. auth_generation is deliberately absent.
class AuthExecutionIdentity {
  const AuthExecutionIdentity({
    required this.ledgerEpoch,
    required this.processEpoch,
    required this.engineId,
    required this.handle,
    required this.dbUuid,
  });
  final String ledgerEpoch, processEpoch, engineId, handle, dbUuid;
  bool get valid =>
      [ledgerEpoch, processEpoch, engineId, handle, dbUuid].every(_text);
  bool same(AuthExecutionIdentity x) =>
      ledgerEpoch == x.ledgerEpoch &&
      processEpoch == x.processEpoch &&
      engineId == x.engineId &&
      handle == x.handle &&
      dbUuid == x.dbUuid;
}

enum AuthNativeGrant { firstExecution, observed, denied }

class AuthPermitReservation {
  const AuthPermitReservation({
    required this.permitId,
    required this.execution,
    required this.granted,
    this.replayed = false,
  });
  final String permitId;
  final AuthExecutionIdentity execution;
  final bool granted, replayed;
}

class AuthPermitEntry {
  const AuthPermitEntry({
    required this.permitId,
    required this.execution,
    required this.grant,
    this.replayed = false,
  });
  final String permitId;
  final AuthExecutionIdentity execution;
  final AuthNativeGrant grant;
  final bool replayed;
}

/// M1f adapter maps r1 beginWrite/enterWrite/actualTxnEnd without copying auth
/// state into native. Null provider and observation/replay never execute SQL.
abstract interface class AuthNativeWritePort {
  AuthExecutionIdentity get identity;
  Future<void> observeDbIdentity(AuthDbObservation observation);
  Future<AuthPermitReservation> beginWrite();
  Future<AuthPermitEntry> enterWrite(String permitId);
  Future<void> actualTxnEnd(String permitId);
  Future<T> runActual<T>(String permitId, Future<T> Function() start);
}

class AuthExecutionContext {
  AuthExecutionContext._(this.port, this.identity, this._actualChildren);
  final AuthNativeWritePort port;
  final AuthExecutionIdentity identity;
  final List<Future<Object?>> _actualChildren;
  bool _active = true;
  static final _zone = Object();
  static AuthExecutionContext? get current =>
      Zone.current[_zone] as AuthExecutionContext?;

  /// Starts independent application work without inheriting a native unit.
  static Future<T> runOutsideUnit<T>(Future<T> Function() body) async {
    AuthCommitFence.requireOutsideSql();
    return runZoned(body, zoneValues: {_zone: null});
  }

  /// The actual I/O owner calls this BEFORE invoking raw HTTP/stream/cancel.
  /// A timeout on the returned Future cannot settle the enrolled completion.
  /// This tracks only this original unit's work; it mints no SQL authority.
  Future<T> runActual<T>(Future<T> Function() start) {
    _require(_active && identical(current, this), 'execution_unavailable');
    final settled = Completer<Object?>();
    _actualChildren.add(settled.future);
    final raw = Future<T>.sync(start);
    raw.then<void>(
      (_) {
        settled.complete();
      },
      onError: (Object _, StackTrace _) {
        settled.complete();
      },
    );
    return raw;
  }

  /// Wrap the actual unit/resource Future, including joined children. An outer
  /// timeout must not replace this Future or native unit termination.
  static Future<T> run<T>(
    AuthNativeWritePort? port,
    Future<T> Function(AuthExecutionContext execution) body, {
    List<Future<Object?>>? actualChildren,
  }) async {
    _require(
      port != null && port.identity.valid,
      'native_execution_unavailable',
    );
    final context = AuthExecutionContext._(
      port!,
      port.identity,
      actualChildren ?? [],
    );
    T? value;
    Object? failure;
    StackTrace? failureStack;
    try {
      value = await runZoned(() => body(context), zoneValues: {_zone: context});
    } catch (error, stack) {
      failure = error;
      failureStack = stack;
    } finally {
      context._active = false;
      // Seal late enrollment first. A timed-out caller may have returned while
      // raw I/O remains; join every original child before the unit can End.
      for (var i = 0; i < context._actualChildren.length; i++) {
        try {
          await context._actualChildren[i];
        } catch (error, stack) {
          failure ??= error;
          failureStack ??= stack;
        }
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
    return value as T;
  }
}

class AuthTicket {
  AuthTicket._(
    this._database,
    this.execution,
    this.dbUuid,
    this.authGeneration,
    this.ownerId,
    this.loginInstance,
    this.scope,
  );
  final Database _database;
  final AuthExecutionContext execution;
  final String dbUuid, ownerId, loginInstance;
  final int authGeneration;
  final AuthScopeSnapshot scope;
}

/// Minted only after a native first grant and actual writer transaction entry.
/// It cannot be constructed from a naked executor or kept after actual settle.
class AuthWriteContext {
  AuthWriteContext._(this._fence, this.executor, this.execution, this.permitId);
  final AuthCommitFence _fence;
  final Transaction executor;
  final AuthExecutionContext execution;
  final String permitId;
  bool _open = true;
  static final _zone = Object();
  static AuthWriteContext? get current =>
      Zone.current[_zone] as AuthWriteContext?;

  /// SQL helper lifetime check. This does not replace canonical auth/scope
  /// checks in the surrounding common writer transaction.
  void requireBoundExecutor(DatabaseExecutor tx, AuthTicket ticket) {
    _require(
      _open &&
          identical(current, this) &&
          identical(executor, tx) &&
          identical(ticket._database, _fence.store.db) &&
          identical(ticket.execution, execution) &&
          execution._active &&
          identical(AuthExecutionContext.current, execution) &&
          execution.identity.same(execution.port.identity),
      'write_context_required',
    );
  }
}

class AuthWriteRules {
  const AuthWriteRules({
    this.before,
    this.after,
    this.onTxEnter,
    this.onTxExit,
  });
  final Future<void> Function(Transaction, AuthWriteContext)? before, after;

  /// Optional transaction-scoped hooks invoked strictly outside both
  /// [FenceFacts.window] blocks (S4: ephemeral lease acquire on entry, release
  /// before commit). Must never be used for business writes.
  final Future<void> Function(Transaction)? onTxEnter, onTxExit;
}

/// Snapshot for request CAS/diagnostics, never a business ticket.
class AuthAuthoritySnapshot {
  AuthAuthoritySnapshot._(this.row);
  final Map<String, Object?> row;
  String get dbUuid => row['db_incarnation'] as String;
  int get generation => row['auth_generation'] as int;
  AuthPhase get phase => _phase(row['phase']);
  String? get ownerId => row['owner_id'] as String?;
  String? get loginInstance => row['login_instance'] as String?;
  String? get pendingOpId => row['pending_op_id'] as String?;
  String? get transitionKind => row['transition_kind'] as String?;
  String get stamp => jsonEncode(row);
}

/// The sole authentication authority lives in this database, not in a meta
/// counter, work_generation, secure-storage mirror, or native permit ledger.
class AuthCommitFence {
  AuthCommitFence({
    required this.store,
    required this.dbUuid,
    String Function()? newId,
  }) : newId = newId ?? newUuidV4 {
    _require(_text(dbUuid), 'db_incarnation_unavailable');
  }
  final CommunityStore store;
  final String dbUuid;
  final String Function() newId;
  static final _sqlZone = Object();
  static bool get sqlActive => Zone.current[_sqlZone] == true;
  static void requireOutsideSql() =>
      _require(!sqlActive, 'external_io_inside_auth_sql');
  static const schema = '''CREATE TABLE IF NOT EXISTS auth_authority(
    id INTEGER PRIMARY KEY CHECK(id=1),format_version INTEGER NOT NULL,
    db_incarnation TEXT NOT NULL,auth_generation INTEGER NOT NULL,
    phase TEXT NOT NULL,owner_id TEXT,login_instance TEXT,
    pending_op_id TEXT,transition_kind TEXT,target_descriptor TEXT,
    last_completed_op_id TEXT,last_completed_descriptor TEXT,
    last_completed_generation INTEGER,last_completed_phase TEXT)''';

  Future<String> readDbUuid(DatabaseExecutor ex) async {
    try {
      final rows = await ex.query(
        'meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: ['db_incarnation'],
      );
      _require(
        rows.length == 1 && _text(rows.single['value']),
        'db_incarnation_unavailable',
      );
      return rows.single['value'] as String;
    } on AuthFenceWait {
      rethrow;
    } catch (_) {
      throw const AuthStorageWait();
    }
  }

  Future<AuthAuthoritySnapshot?> readAuthority([
    DatabaseExecutor? executor,
  ]) async {
    final ex = executor ?? store.db;
    try {
      final tablePresent = (await FenceFacts.rows(
        ex,
        'sqlite_master:auth_authority',
        () => ex.rawQuery(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='auth_authority'",
        ),
      )).isNotEmpty;
      return authorityFromRows(
        tablePresent: tablePresent,
        rows: tablePresent
            ? await FenceFacts.rows(
                ex,
                'auth_authority',
                () => ex.query('auth_authority', where: 'id=1'),
              )
            : const [],
      );
    } on AuthFenceWait {
      rethrow;
    } catch (_) {
      throw const AuthStorageWait();
    }
  }

  /// The authority row checks without a database (D274 B′, design v4.5): [tablePresent] is the
  /// `sqlite_master` answer for `auth_authority`, [rows] every row of `id=1` exactly as sqflite returned them
  /// (or as the native strict copy read hands them over, unwrapped to the same Dart types). The same function
  /// interprets both, so there is one interpreter. Throws [AuthFenceWait] `auth_row_invalid`.
  static AuthAuthoritySnapshot? authorityFromRows({
    required bool tablePresent,
    required List<Map<String, Object?>> rows,
  }) {
    if (!tablePresent) {
      _require(rows.isEmpty, 'auth_row_invalid');
      return null;
    }
    if (rows.isEmpty) return null;
    _require(rows.length == 1, 'auth_row_invalid');
    final r = rows.single;
    final g = r['auth_generation'];
    _require(
      r['format_version'] == 1 &&
          _text(r['db_incarnation']) &&
          g is int &&
          g > 0 &&
          g <= authGenerationMax,
      'auth_row_invalid',
    );
    final phase = _phase(r['phase']);
    final owner = r['owner_id'], login = r['login_instance'];
    _require(
      (owner == null && login == null) || (_text(owner) && _text(login)),
      'auth_row_invalid',
    );
    final receipt = r['last_completed_op_id'];
    _require(
      receipt == null
          ? [
              r['last_completed_descriptor'],
              r['last_completed_generation'],
              r['last_completed_phase'],
            ].every((v) => v == null)
          : _text(receipt) &&
                _text(r['last_completed_descriptor']) &&
                r['last_completed_generation'] is int &&
                (r['last_completed_generation'] as int) > 0 &&
                (r['last_completed_generation'] as int) <= (g as int) &&
                [
                  'stable',
                  'logged_out',
                  'reauth_required',
                ].contains(r['last_completed_phase']),
      'auth_row_invalid',
    );
    if (phase == AuthPhase.stable) {
      _require(_text(owner) && _text(login), 'auth_row_invalid');
    }
    if (phase == AuthPhase.loggedOut) {
      _require(owner == null && login == null, 'auth_row_invalid');
    }
    if (phase == AuthPhase.transitioning) {
      _require(
        _text(r['pending_op_id']) &&
            _text(r['transition_kind']) &&
            _text(r['target_descriptor']),
        'auth_row_invalid',
      );
    } else {
      _require(
        r['pending_op_id'] == null &&
            r['transition_kind'] == null &&
            r['target_descriptor'] == null,
        'auth_row_invalid',
      );
    }
    return AuthAuthoritySnapshot._(Map.unmodifiable(r));
  }

  Future<void> _requireDbIdentity(
    DatabaseExecutor tx,
    AuthExecutionContext execution,
  ) async {
    _require(execution.identity.dbUuid == dbUuid, 'db_replaced');
    final rows = await FenceFacts.metaRows(tx, 'db_incarnation');
    if (rows.length > 1 || (rows.isNotEmpty && !_text(rows.single['value']))) {
      throw const AuthFenceWait('db_incarnation_unavailable');
    }
    final observed = rows.isEmpty ? null : rows.single['value'] as String;
    if (observed != dbUuid) {
      throw AuthDbObservedMismatch._(
        AuthDbObservation._(execution, dbUuid, observed),
      );
    }
  }

  Future<void> verifyExecutionDbInTx(
    Transaction tx,
    AuthExecutionContext execution,
  ) {
    _require(
      identical(tx.database, store.db) &&
          execution._active &&
          identical(AuthExecutionContext.current, execution),
      'execution_unavailable',
    );
    return _requireDbIdentity(tx, execution); // emits no RPC while SQL is open
  }

  Future<void> _notifyDbMismatch(
    AuthNativeWritePort port,
    AuthDbObservedMismatch mismatch,
  ) async {
    try {
      await port.observeDbIdentity(mismatch.observation);
    } catch (error) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authPreparation,
        RuntimeDiagStage.cleanupPending,
        code: 'db_replaced',
        error: error,
      );
      throw AuthDbObservedMismatch._(
        mismatch.observation,
        notificationFailure: error,
      );
    }
  }

  /// The `:151` pre-check's DB identity judgement without a read transaction
  /// (upload cost fix S3): the same read and comparison on the connection,
  /// native notified of a mismatch after the read settled (outside SQL).
  Future<void> verifyExecutionDbOutsideTx(
    AuthExecutionContext execution,
  ) async {
    _require(
      execution._active && identical(AuthExecutionContext.current, execution),
      'execution_unavailable',
    );
    try {
      await _requireDbIdentity(store.db, execution);
    } on AuthDbObservedMismatch catch (error) {
      await _notifyDbMismatch(execution.port, error);
      rethrow;
    }
  }

  /// Read-only preparation under the original native execution. Notify only
  /// after the actual transaction has rolled back/settled, before scope End.
  Future<void> verifyExecutionDb(AuthExecutionContext execution) async {
    _require(
      execution._active && identical(AuthExecutionContext.current, execution),
      'execution_unavailable',
    );
    try {
      await store.db.transaction((tx) => _requireDbIdentity(tx, execution));
    } on AuthDbObservedMismatch catch (error) {
      await _notifyDbMismatch(execution.port, error);
      rethrow;
    }
  }

  Future<AuthTicket> captureTicket({
    required Future<ExternalAuthSession?> Function() readSession,
    required AuthExecutionContext execution,
  }) async {
    _require(!sqlActive, 'external_read_inside_write');
    _require(
      execution._active &&
          identical(AuthExecutionContext.current, execution) &&
          execution.identity.dbUuid == dbUuid,
      'execution_unavailable',
    );
    final session = await readSession(); // single external snapshot; no tx open
    _require(
      session != null &&
          session.usable &&
          _text(session.ownerId) &&
          _text(session.loginInstance),
      'auth_session_unavailable',
    );
    try {
      return await store.db.transaction((tx) async {
        await _requireDbIdentity(tx, execution);
        final row = await readAuthority(tx);
        _require(
          row != null && row.phase == AuthPhase.stable && row.dbUuid == dbUuid,
          'auth_unavailable',
        );
        _require(
          session!.matches(row!.ownerId, row.loginInstance),
          'auth_session_mismatch',
        );
        return AuthTicket._(
          store.db,
          execution,
          dbUuid,
          row.generation,
          row.ownerId!,
          row.loginInstance!,
          await AuthScopeSnapshot.read(tx),
        );
      }, exclusive: true);
    } on AuthDbObservedMismatch catch (error) {
      await _notifyDbMismatch(execution.port, error);
      rethrow;
    } on AuthFenceWait {
      rethrow;
    } catch (_) {
      throw const AuthStorageWait();
    }
  }

  Future<void> requireAuthInTx(
    DatabaseExecutor tx,
    AuthTicket? ticket,
    AuthWriteContext? context,
  ) async {
    _require(
      context != null &&
          context._open &&
          identical(context._fence, this) &&
          identical(context.executor, tx) &&
          identical(AuthWriteContext.current, context),
      'write_context_required',
    );
    _require(
      ticket != null &&
          identical(ticket._database, store.db) &&
          identical(ticket.execution, context!.execution) &&
          ticket.execution._active &&
          identical(AuthExecutionContext.current, ticket.execution) &&
          ticket.execution.identity.same(ticket.execution.port.identity),
      'stale_execution',
    );
    await _requireTicketFacts(tx, ticket!);
  }

  /// [requireAuthInTx] without its write-context clauses (upload cost fix S2′):
  /// the same execution, DB identity, authority row and scope judgement, in a
  /// read transaction that has no native write permit and no AuthWriteContext.
  Future<void> requireAuthInRead(Transaction tx, AuthTicket? ticket) async {
    _require(
      ticket != null &&
          identical(ticket._database, store.db) &&
          ticket.execution._active &&
          identical(AuthExecutionContext.current, ticket.execution) &&
          ticket.execution.identity.same(ticket.execution.port.identity),
      'stale_execution',
    );
    await _requireTicketFacts(tx, ticket!);
  }

  Future<void> _requireTicketFacts(
    DatabaseExecutor tx,
    AuthTicket ticket,
  ) async {
    _require(ticket.dbUuid == dbUuid, 'db_replaced');
    await _requireDbIdentity(tx, ticket.execution);
    final row = await readAuthority(tx);
    _require(
      row != null &&
          row.phase == AuthPhase.stable &&
          row.pendingOpId == null &&
          row.dbUuid == dbUuid &&
          row.generation == ticket.authGeneration &&
          row.ownerId == ticket.ownerId &&
          row.loginInstance == ticket.loginInstance,
      'stale_auth',
    );
    _require(await ticket.scope.matches(tx), 'scope_changed');
  }

  /// Test only: read transactions open right now (I3 — none during HTTP).
  @visibleForTesting
  static int debugOpenReads = 0;

  /// One read-only fence transaction (S2′): the checks [withAuthWrite] runs
  /// around a write, with no native permit, no AuthWriteContext and no write.
  /// It is marked as SQL like a write transaction, so external I/O inside it
  /// is refused ([requireOutsideSql]). A DB identity mismatch is reported to
  /// native after the transaction ended; a DB error is [AuthStorageWait].
  Future<T> withAuthRead<T>({
    required AuthTicket? ticket,
    Future<void> Function(Transaction)? before,
    Future<void> Function(Transaction)? after,
    required Future<T> Function(Transaction) action,
  }) async {
    _require(AuthWriteContext.current == null, 'nested_auth_write');
    requireOutsideSql();
    _require(
      ticket != null &&
          ticket.execution._active &&
          identical(AuthExecutionContext.current, ticket.execution) &&
          identical(ticket._database, store.db),
      'auth_ticket_required',
    );
    final port = ticket!.execution.port;
    _require(ticket.execution.identity.same(port.identity), 'stale_execution');
    try {
      return await store.db.transaction(
        (tx) => runZoned(() async {
          debugOpenReads++;
          try {
            return await FenceFacts.window(tx, () async {
              await requireAuthInRead(tx, ticket);
              await before?.call(tx);
              final value = await action(tx);
              await after?.call(tx);
              await requireAuthInRead(tx, ticket);
              return value;
            });
          } finally {
            debugOpenReads--;
          }
        }, zoneValues: {_sqlZone: true}),
      );
    } on AuthDbObservedMismatch catch (error) {
      await _notifyDbMismatch(port, error);
      rethrow;
    } on DatabaseException {
      throw const AuthStorageWait();
    }
  }

  Future<T> withAuthWrite<T>({
    required AuthTicket? ticket,
    AuthWriteRules rules = const AuthWriteRules(),
    required Future<T> Function(Transaction, AuthWriteContext) action,
  }) async {
    _require(AuthWriteContext.current == null, 'nested_auth_write');
    _require(
      ticket != null &&
          ticket.execution._active &&
          identical(AuthExecutionContext.current, ticket.execution) &&
          identical(ticket._database, store.db),
      'auth_ticket_required',
    );
    final execution = ticket!.execution;
    final port = execution.port;
    _require(execution.identity.same(port.identity), 'stale_execution');
    final reserved = await port.beginWrite(); // never pass auth generation
    _require(
      reserved.granted &&
          !reserved.replayed &&
          _text(reserved.permitId) &&
          reserved.execution.same(execution.identity),
      'write_not_granted',
    );
    final entered = await port.enterWrite(reserved.permitId);
    _require(
      entered.grant == AuthNativeGrant.firstExecution &&
          !entered.replayed &&
          entered.permitId == reserved.permitId &&
          entered.execution.same(execution.identity),
      'write_observation_only',
    );
    // Actual Future includes synchronous transaction-open failure. No timeout or
    // unrelated observation may close the permit before this Future settles.
    final actual = Future<T>.sync(
      () => port.runActual<T>(
        reserved.permitId,
        () => store.db.transaction((tx) async {
          final context = AuthWriteContext._(
            this,
            tx,
            execution,
            reserved.permitId,
          );
          try {
            return await runZoned(() async {
              // S4 ephemeral lease acquire runs strictly before the first
              // FenceFacts window so no open read window ever sees a write.
              await rules.onTxEnter?.call(tx);
              // Same-instant windows (S1): nothing writes between the start
              // check and before, nor between after and the end check. The
              // action runs outside both, so after reads afresh.
              await FenceFacts.window(tx, () async {
                await requireAuthInTx(tx, ticket, context);
                await rules.before?.call(tx, context);
              });
              final value = await action(tx, context);
              _require(value != false, 'write_declined');
              await FenceFacts.window(tx, () async {
                await rules.after?.call(tx, context);
                await requireAuthInTx(tx, ticket, context);
              });
              // S4 ephemeral lease release runs strictly after the second
              // FenceFacts window and immediately before commit. On rollback
              // SQLite discards the entry insert automatically.
              await rules.onTxExit?.call(tx);
              return value;
            }, zoneValues: {AuthWriteContext._zone: context, _sqlZone: true});
          } finally {
            context._open = false;
          }
        }, exclusive: true),
      ),
    );
    try {
      return await actual;
    } on AuthDbObservedMismatch catch (error) {
      // actual is the SQL driver's real transaction future, including rollback.
      await _notifyDbMismatch(port, error);
      rethrow;
    } on DatabaseException {
      throw const AuthStorageWait();
    } finally {
      await actual.then<void>((_) {}, onError: (_) {});
      await port.actualTxnEnd(reserved.permitId);
    }
  }
}
