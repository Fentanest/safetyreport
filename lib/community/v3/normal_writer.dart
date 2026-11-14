import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';
import '../../services/sync_operation_admission.dart';
import '../auth/auth_commit_fence.dart';
import '../community_store.dart';
import '../sharing/sharing_status.dart';
import 'client.dart';
import 'persistence.dart';

/// Retained common auth entry. One original unit/ticket spans the run, but the
/// personal_sync lease is held ONLY around a SQL action, never around HTTP.
class NormalV3Writer {
  NormalV3Writer._(
    this.store,
    this.fence,
    this.ticket,
    this.sharing,
    this._operation,
  );
  final CommunityStore store;
  final AuthCommitFence fence;
  final AuthTicket ticket;
  final SharingStatusService sharing;
  final _Operation _operation;
  bool _closed = false;

  static Future<T> run<T>({
    required CommunityStore store,
    required SharingStatusService sharing,
    required String owner,
    required Future<ExternalAuthSession?> Function() readSession,
    required Future<T> Function(NormalV3Writer) body,
  }) async {
    AuthCommitFence.requireOutsideSql();
    if (!await sharing.isSharingActive()) {
      throw const V3Failure('sharing_not_allowed', retryable: false);
    }
    // Capture cancellation/access evidence BEFORE HTTP and before entering a
    // native unit. A later SQL admission must not adopt newer revisions.
    final operation = await SyncOperationAdmission.run<_Operation?>(
      () async => store.db.transaction(
        (tx) async => _Operation(
          await store.meta('work_generation', tx) ?? '0',
          await store.meta('access_denial_revision_v1', tx) ?? '0',
        ),
      ),
      null,
      openStore: () async => store,
    );
    if (operation == null) {
      throw const V3Failure('normal_admission_busy', retryable: true);
    }
    final uuid = await store.meta('db_incarnation');
    if (uuid == null || uuid.isEmpty) {
      throw const V3Failure('db_incarnation_unavailable', retryable: true);
    }
    Future<T> entered(AuthExecutionContext execution) async {
      final fence = AuthCommitFence(store: store, dbUuid: uuid);
      final ticket = await fence.captureTicket(
        readSession: readSession,
        execution: execution,
      );
      final fingerprint = sha256
          .convert(utf8.encode('sr-community-account|v1|$owner'))
          .toString()
          .substring(0, 32);
      if (ticket.ownerId != owner ||
          ticket.scope.context?['contributor_fingerprint'] != fingerprint) {
        throw const V3Failure('context_mismatch', retryable: false);
      }
      final writer = NormalV3Writer._(store, fence, ticket, sharing, operation);
      try {
        return await body(writer);
      } finally {
        writer._closed = true;
      }
    }

    final existing = AuthExecutionContext.current;
    if (existing != null) return entered(existing);
    final units = AuthCommitFenceBindings.businessUnits;
    if (units == null) {
      throw const V3Failure('native_execution_unavailable', retryable: true);
    }
    return units.withUnit(uuid, entered);
  }

  Future<T> atomic<T>(Future<T> Function(Transaction) action) async {
    if (_closed) {
      throw const V3Failure('normal_writer_closed', retryable: true);
    }
    await _failFastBusy();
    await _checkFixed(store.db);
    if (!await sharing.isSharingActive()) {
      throw const V3Failure('sharing_not_allowed', retryable: false);
    }
    final result = await SyncOperationAdmission.run<_Value<T>?>(
      () async {
        // A NEW live-zone fence for this DB owner, plus the FIXED original
        // operation revisions. No previous AccountOpFence crosses the HTTP gap.
        final admission = SyncOperationAdmission.accountFence(
          store,
          fence,
          ticket,
        );
        if (admission == null) {
          throw const V3Failure(
            'normal_admission_unavailable',
            retryable: true,
          );
        }
        final value = await fence.withAuthWrite<T>(
          ticket: ticket,
          rules: AuthWriteRules(
            before: (tx, context) async {
              await admission.requireInTx(tx, context);
              await _checkFixed(tx);
            },
            after: (tx, context) async {
              await admission.requireInTx(tx, context);
              await _checkFixed(tx);
            },
          ),
          action: (tx, context) => action(tx),
        );
        return _Value(value);
      },
      null,
      openStore: () async => store,
    );
    if (result == null) {
      throw const V3Failure('normal_admission_busy', retryable: true);
    }
    return result.value;
  }

  /// Non-blocking admission only while the original unit is alive. Account
  /// changes take personal_sync then stop/drain; waiting here would invert it.
  Future<void> _failFastBusy() async {
    if (SyncOperationAdmission.hasOwner &&
        !SyncOperationAdmission.ownsCurrentSync) {
      throw const V3Failure('normal_admission_busy', retryable: true);
    }
    if (!SyncOperationAdmission.ownsCurrentSync) {
      final lease = await store.leaseRow('personal_sync');
      if (lease != null &&
          (lease['until'] as String).compareTo(isoUtc(DateTime.now())) > 0) {
        throw const V3Failure('normal_admission_busy', retryable: true);
      }
    }
  }

  Future<void> _checkFixed(DatabaseExecutor ex) async {
    if (await fence.readDbUuid(ex) != ticket.dbUuid) {
      throw const AuthFenceWait('db_replaced');
    }
    if ((await store.meta('work_generation', ex) ?? '0') !=
        _operation.workGeneration) {
      throw const AuthFenceWait('work_generation_changed');
    }
    if ((await store.meta('access_denial_revision_v1', ex) ?? '0') !=
            _operation.accessRevision ||
        await store.meta('access_explicit_denial_v1', ex) != null) {
      throw const AuthFenceWait('access_denial_changed');
    }
    // Early negative check before a fresh sharing check can do external I/O.
    // This is not authorization: the original withAuthWrite still checks the
    // actual ticket/context in its real transaction before and after action.
    final auth = await fence.readAuthority(ex);
    if (auth == null ||
        auth.phase != AuthPhase.stable ||
        auth.pendingOpId != null ||
        auth.dbUuid != ticket.dbUuid ||
        auth.generation != ticket.authGeneration ||
        auth.ownerId != ticket.ownerId ||
        auth.loginInstance != ticket.loginInstance ||
        !await ticket.scope.matches(ex)) {
      throw const AuthFenceWait('original_operation_changed');
    }
  }

  Future<bool> currentInTx(DatabaseExecutor executor) async {
    if (_closed || executor is! Transaction) return false;
    final context = AuthWriteContext.current;
    final admission = SyncOperationAdmission.accountFence(store, fence, ticket);
    if (context == null || admission == null) return false;
    await admission.requireInTx(executor, context);
    await _checkFixed(executor);
    return true;
  }

  /// Both views use the original core AuthTicket; no DTO ticket or naked
  /// executor authorization is manufactured here.
  SqlV3State state(String scope) => SqlV3State(
    store.db,
    scope,
    authTicket: ticket,
    writeExecutor: atomic,
    transactionCurrent: currentInTx,
  );
  SqlV3State stateIn(Transaction tx, String scope) {
    final context = AuthWriteContext.current;
    if (context == null) throw const AuthFenceWait('write_context_required');
    return SqlV3State.inWrite(
      tx,
      scope,
      ticket: ticket,
      writeContext: context,
      transactionCurrent: currentInTx,
    );
  }
}

class _Value<T> {
  const _Value(this.value);
  final T value;
}

class _Operation {
  const _Operation(this.workGeneration, this.accessRevision);
  final String workGeneration, accessRevision;
}
