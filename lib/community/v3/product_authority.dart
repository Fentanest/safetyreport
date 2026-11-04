import 'package:crypto/crypto.dart';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../../services/community_auth_service.dart';
import '../../services/sync_operation_admission.dart';
import '../auth/auth_commit_fence.dart';
import '../community_store.dart';
import '../diagnostics/runtime_diagnostics.dart';
import 'client.dart';
import 'run_identity.dart';
import 'persistence.dart';

/// SQL-only bridge for the already admitted original legacy core writer.
/// No nullable ticket, DTO reconstruction, new transaction or writer fallback.
SqlV3State legacyAuthorizedSqlState({
  required Transaction transaction,
  required AuthTicket ticket,
  required AuthWriteContext writeContext,
  required String scope,
  Future<bool> Function(DatabaseExecutor)? transactionCurrent,
}) => SqlV3State.inWrite(
  transaction,
  scope,
  ticket: ticket,
  writeContext: writeContext,
  transactionCurrent: transactionCurrent,
);

/// Q2 local commit authority. Historical Q1/Q4/resolution evidence is separate.
/// This adapter owns no auth generation, session mirror, or physical auth fence.
class LegacyProductAuthority {
  LegacyProductAuthority._(
    this.store,
    this.fence,
    this.ticket,
    this.snapshot,
    this.admission,
  );
  final CommunityStore store;
  final AuthCommitFence fence;
  final AuthTicket ticket;
  final UploadRunSnapshot snapshot;
  final AccountOpFence admission;
  bool _ended = false;
  static bool get canAttempt =>
      (AuthCommitFenceBindings.businessUnits != null ||
          AuthExecutionContext.current != null) &&
      (!SyncOperationAdmission.hasOwner ||
          SyncOperationAdmission.ownsCurrentSync);
  static bool isUnavailable(V3Failure failure) =>
      failure.code.startsWith('legacy_') &&
      !{
        'legacy_StorageWait',
        'legacy_CapacityWait',
        'legacy_action_rollback',
      }.contains(failure.code);

  static Future<T> run<T>({
    String legacyTrigger = 'other',
    required CommunityStore store,
    required CommunityAuthService auth,
    required UploadRunSnapshot? snapshot,
    required ({String owner, String loginEpoch}) identity,
    required Future<T> Function(LegacyProductAuthority) body,
  }) async {
    if (snapshot == null ||
        (AuthExecutionContext.current != null &&
            !SyncOperationAdmission.ownsCurrentSync)) {
      throw const V3Failure('legacy_auth_fence_unavailable', retryable: true);
    }
    try {
      final result = await SyncOperationAdmission.run<_Result<T>?>(
        () async {
          final uuid = await store.meta('db_incarnation');
          if (uuid == null || uuid.isEmpty) {
            throw const AuthFenceWait('db_incarnation_unavailable');
          }
          final fence = AuthCommitFence(store: store, dbUuid: uuid);
          Future<_Result<T>> inUnit(AuthExecutionContext execution) async {
            final ticket = await fence.captureTicket(
              readSession: auth.externalAuthSession,
              execution: execution,
            );
            final admission = SyncOperationAdmission.accountFence(
              store,
              fence,
              ticket,
            );
            if (admission == null ||
                ticket.ownerId != snapshot.owner ||
                ticket.ownerId != identity.owner) {
              throw const AuthFenceWait('legacy_admission_unavailable');
            }
            final authority = LegacyProductAuthority._(
              store,
              fence,
              ticket,
              snapshot,
              admission,
            );
            if (!await authority._scopeMatches(store.db)) {
              throw const AuthFenceWait('scope_changed');
            }
            try {
              return _Result(await body(authority));
            } finally {
              authority._ended = true;
            }
          }

          final existing = AuthExecutionContext.current;
          if (existing != null) return inUnit(existing);
          final provider = AuthCommitFenceBindings.businessUnits;
          if (provider == null) {
            throw const AuthFenceWait('native_execution_unavailable');
          }
          return RuntimeDiagnostics.scope(
            () => provider.withUnit(uuid, inUnit),
            trigger: legacyTrigger,
          );
        },
        null,
        openStore: () async => store,
      );
      if (result == null) {
        throw const V3Failure('legacy_admission_busy', retryable: true);
      }
      return result.value;
    } on V3Failure {
      rethrow;
    } on AuthFenceWait catch (e) {
      throw V3Failure('legacy_${e.code}', retryable: true);
    }
  }

  Future<bool> _scopeMatches(DatabaseExecutor tx) async {
    final context = await store.activeContext(tx);
    final local = await store.localDatasetId(tx);
    final fingerprint = sha256
        .convert(utf8.encode('sr-community-account|v1|${ticket.ownerId}'))
        .toString()
        .substring(0, 32);
    return snapshot.matches(
          owner: ticket.ownerId,
          context: context,
          local: local,
        ) &&
        snapshot.contributorFingerprint == fingerprint;
  }

  /// Compatibility predicate only inside THIS actual shared writer context.
  /// No external callback/session read and no naked executor authorization.
  Future<bool> current(DatabaseExecutor tx) async {
    if (_ended || tx is! Transaction) return false;
    final context = AuthWriteContext.current;
    if (context == null) return false;
    try {
      await admission.requireInTx(tx, context);
      return await _scopeMatches(tx);
    } on AuthFenceWait {
      return false;
    }
  }

  SqlV3State sqlState(Transaction tx, String scope) {
    if (_ended) {
      throw const V3Failure('legacy_authority_ended', retryable: true);
    }
    final context = AuthWriteContext.current;
    if (context == null) throw const AuthFenceWait('write_context_required');
    return legacyAuthorizedSqlState(
      transaction: tx,
      ticket: ticket,
      writeContext: context,
      scope: scope,
      transactionCurrent: current,
    );
  }

  /// Legacy owns the SQL action; the common executor owns the ONLY actual tx.
  /// Box a domain false (no resolution) separately from a guard denial.
  /// Common SQL preserves domain exceptions; no exception masking workaround.
  Future<T> atomic<T>(Future<T> Function(Transaction) action) async {
    if (_ended) {
      throw const V3Failure('legacy_authority_ended', retryable: true);
    }
    AuthFenceWait? actionWait;
    try {
      final result = await fence.withAuthWrite<_Result<T>>(
        ticket: ticket,
        rules: AuthWriteRules(
          before: (tx, w) async {
            await admission.requireInTx(tx, w);
            if (!await _scopeMatches(tx)) {
              throw const AuthFenceWait('scope_changed');
            }
          },
          after: (tx, w) async {
            await admission.requireInTx(tx, w);
            if (!await _scopeMatches(tx)) {
              throw const AuthFenceWait('scope_changed');
            }
          },
        ),
        action: (tx, w) async {
          try {
            return _Result(await action(tx));
          } on AuthFenceWait catch (e) {
            actionWait = e;
            rethrow;
          }
        },
      );
      return result.value;
    } on AuthFenceWait catch (e) {
      if (identical(e, actionWait)) rethrow;
      throw V3Failure('legacy_${e.code}', retryable: true);
    }
  }
}

class _Result<T> {
  _Result(this.value);
  final T value;
}

/// A reservation found INSIDE the ordinary selection transaction is retried
/// only after that read transaction settles. Its H/Q/event/intent writes then
/// share this one guarded writer; unrelated observations use the normal lane.
class LegacySelectionExecutor {
  LegacySelectionExecutor({
    required this.store,
    required this.auth,
    required this.snapshot,
    required this.identity,
    required this.scope,
    required this.queueFence,
  });
  final CommunityStore store;
  final CommunityAuthService auth;
  final UploadRunSnapshot? snapshot;
  final ({String owner, String loginEpoch}) identity;
  final String scope;
  final Future<bool> Function(DatabaseExecutor) queueFence;
  Future<Map<String, Object?>?> select(
    Future<Map<String, Object?>?> Function(SqlV3State, LegacyProductAuthority)
    action,
  ) async {
    if (!LegacyProductAuthority.canAttempt) return null;
    try {
      return await LegacyProductAuthority.run(
        legacyTrigger: 'legacy_select',
        store: store,
        auth: auth,
        snapshot: snapshot,
        identity: identity,
        body: (authority) => authority.atomic((tx) async {
          if (!await queueFence(tx)) {
            throw const V3Failure('context_mismatch', retryable: false);
          }
          final state = authority.sqlState(tx, scope);
          final result = await action(state, authority);
          if (!await queueFence(tx)) {
            throw const V3Failure('context_mismatch', retryable: false);
          }
          return result;
        }),
      );
    } on V3Failure catch (e) {
      if (LegacyProductAuthority.isUnavailable(e)) return null;
      rethrow;
    }
  }
}
