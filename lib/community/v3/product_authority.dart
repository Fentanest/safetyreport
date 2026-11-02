import 'package:crypto/crypto.dart';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../../services/community_auth_service.dart';
import '../../services/sync_operation_admission.dart';
import '../auth/auth_commit_fence.dart';
import '../community_store.dart';
import 'client.dart';
import 'run_identity.dart';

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

  static Future<T> run<T>({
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
          return provider.withUnit(uuid, inUnit);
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

  /// Legacy owns the SQL action; the common executor owns the ONLY actual tx.
  /// Box a domain false (no resolution) separately from a guard denial. Preserve
  /// domain rollback exceptions such as metadata overflow for deferred scans.
  Future<T> atomic<T>(Future<T> Function(Transaction) action) async {
    if (_ended) {
      throw const V3Failure('legacy_authority_ended', retryable: true);
    }
    Object? original;
    StackTrace? originalStack;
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
          } catch (e, s) {
            original = e;
            originalStack = s;
            throw const AuthFenceWait('legacy_action_rollback');
          }
        },
      );
      return result.value;
    } on AuthFenceWait catch (e) {
      if (original != null) {
        Error.throwWithStackTrace(original!, originalStack!);
      }
      throw V3Failure('legacy_${e.code}', retryable: true);
    }
  }
}

class _Result<T> {
  _Result(this.value);
  final T value;
}
