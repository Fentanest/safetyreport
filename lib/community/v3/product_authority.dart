import 'package:flutter/foundation.dart' show visibleForTesting;
import 'dart:async';
import '../auth/fence_facts.dart';
import 'package:crypto/crypto.dart';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../../services/community_auth_service.dart';
import '../../services/sync_operation_admission.dart';
import '../auth/auth_commit_fence.dart';
import '../community_store.dart';
import '../ownership/admission.dart';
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

/// Normal upload uses the original unit/ticket for its whole attempt, including
/// raw HTTP. Independent uploads acquire personal_sync only for SQL. A collector
/// participation joins its original lease for SQL only; HTTP stays detached.
/// UPLOAD supplies the SAME SharingStatusService.isSharingActive tear-off used
/// by its entry; this deny gate does not replace native/auth/scope authority.
/// A write that followed a `fence()` renews the upload lease in its own
/// transaction (S2′). Open only while that write runs.
final class _LeaseRenewal {
  _LeaseRenewal(this.renew);
  final Future<bool> Function(Transaction tx) renew;
  bool closed = false;
}

class NormalProductAuthority {
  static final Object _renewalKey = Object();

  /// Test only: how many [atomic] and [verifyRead] calls ran.
  @visibleForTesting
  static int debugAtomics = 0, debugVerifies = 0;

  /// Test only (S4 differential test): force independent [atomic] writes back
  /// through the pre-S4 `SyncOperationAdmission.run` two-commit lease path.
  @visibleForTesting
  static bool debugUseLegacyIndependentAdmission = false;

  /// Runs [write] so that every [atomic] it starts first renews the upload
  /// lease with [renew] inside the same write transaction; 0 rows refuses the
  /// write with `context_mismatch` (what `fence()` threw before S2′).
  static Future<T> renewingUploadLease<T>(
    Future<bool> Function(Transaction tx) renew,
    Future<T> Function() write,
  ) async {
    final mark = _LeaseRenewal(renew);
    try {
      return await runZoned(write, zoneValues: {_renewalKey: mark});
    } finally {
      mark.closed = true;
    }
  }

  NormalProductAuthority._(
    this.store,
    this.fence,
    this.ticket,
    this._operation,
    this._isSharingActive,
    this._participation,
  );
  final CommunityStore store;
  final AuthCommitFence fence;
  final AuthTicket ticket;
  final _NormalOperation _operation;
  final Future<bool> Function() _isSharingActive;
  final SyncSqlParticipation? _participation;
  bool _ended = false;
  bool _atomicPending = false;

  static V3Failure _admissionBusy({
    AdmissionRefusalSource source = AdmissionRefusalSource.unknown,
    AdmissionWorkEntry entry = AdmissionWorkEntry.unknown,
    bool? shortSql,
    bool? dead,
  }) {
    const error = V3Failure('normal_admission_busy', retryable: true);
    RuntimeDiagnostics.uploadStall(
      UploadStallPhase.v3Admission,
      error: error,
      refusal: source,
      holderEntry: entry,
      holderShortSql: shortSql,
      holderDead: dead,
    );
    return error;
  }

  static V3Failure _busyFromFacts(SyncAdmissionBusyFacts? facts) =>
      _admissionBusy(
        source: facts?.refusal ?? AdmissionRefusalSource.unknown,
        entry: facts?.entry ?? AdmissionWorkEntry.unknown,
        shortSql: facts?.shortSql,
        dead: facts?.dead,
      );

  static V3Failure _busyFromActiveOwner({
    AdmissionRefusalSource source = AdmissionRefusalSource.activeOwner,
  }) => _busyFromFacts(
    SyncOperationAdmission.diagnosticActiveOwner(source: source),
  );

  static Future<T> _participatingSql<T>(
    SyncSqlParticipation participation,
    Future<T> Function() sql,
  ) async {
    try {
      return await RuntimeDiagnostics.uploadStep(
        UploadStep.authoritySql,
        () => participation.runSql(sql),
      );
    } catch (error) {
      RuntimeDiagnostics.uploadStall(UploadStallPhase.sqlParticipation, error: error);
      rethrow;
    }
  }

  static Future<T> run<T>({
    required CommunityStore store,
    required String owner,
    required Future<ExternalAuthSession?> Function() readSession,
    required Future<bool> Function() isSharingActive,
    required Future<T> Function(NormalProductAuthority) body,
    SyncSqlParticipation? participation,
  }) async {
    AuthCommitFence.requireOutsideSql();
    // A caller cannot inherit an ambient collector zone as authority. Only the
    // original opaque SQL participant can join it, without retaining HTTP.
    if (participation == null && SyncOperationAdmission.ownsCurrentSync) {
      throw _busyFromActiveOwner(source: AdmissionRefusalSource.sameZoneOwner);
    }
    final bool active;
    try {
      active = await RuntimeDiagnostics.uploadStep(
        UploadStep.sharingCheck,
        isSharingActive,
      );
    } catch (error) {
      RuntimeDiagnostics.uploadStall(UploadStallPhase.sharingActive, error: error);
      rethrow;
    }
    if (!active) {
      const error = V3Failure('sharing_not_allowed', retryable: false);
      RuntimeDiagnostics.uploadStall(UploadStallPhase.sharingActive, error: error);
      throw error;
    }
    Future<_NormalOperation> capture() => store.db.transaction((tx) async {
      await participation?.requireInTx(tx);
      final original = await _NormalOperation.capture(store, tx, owner);
      await participation?.requireInTx(tx);
      return original;
    });
    // Stale participant errors propagate. Never fall back to a new admission.
    final _NormalOperation? acquiredOperation;
    SyncAdmissionBusyFacts? busyFacts;
    if (participation == null) {
      try {
        acquiredOperation = await SyncOperationAdmission.run<_NormalOperation?>(
          capture,
          null,
          openStore: () async => store,
          onBusy: (facts) => busyFacts = facts,
        );
      } catch (error) {
        RuntimeDiagnostics.uploadStall(UploadStallPhase.v3Admission, error: error);
        rethrow;
      }
    } else {
      acquiredOperation = await _participatingSql(participation, capture);
    }
    final operation = acquiredOperation;
    if (operation == null) {
      throw _busyFromFacts(busyFacts);
    }
    void requireParticipant() {
      if (participation != null && !participation.isLive) {
        final error = StateError('sync_participation_ended');
        RuntimeDiagnostics.uploadStall(UploadStallPhase.sqlParticipation, error: error);
        throw error;
      }
    }

    Future<T> entered(AuthExecutionContext execution) async {
      final fence = AuthCommitFence(store: store, dbUuid: operation.dbUuid);
      final AuthTicket ticket;
      try {
        ticket = await fence.captureTicket(
          readSession: readSession,
          execution: execution,
        );
        await operation.requireCurrent(fence, ticket, store.db);
      } catch (error) {
        RuntimeDiagnostics.uploadStall(UploadStallPhase.v3Admission, error: error);
        rethrow;
      }
      requireParticipant();
      final authority = NormalProductAuthority._(
        store,
        fence,
        ticket,
        operation,
        isSharingActive,
        participation,
      );
      try {
        return await body(authority);
      } finally {
        authority._ended = true;
      }
    }

    return SyncOperationAdmission.runDetached(() async {
      requireParticipant();
      // Detach only the sync-owner key. Keep the uploader's actual unit zone.
      final existing = AuthExecutionContext.current;
      if (existing != null) return entered(existing);
      var enteredUnit = false;
      try {
        final provider = AuthCommitFenceBindings.businessUnits;
        if (provider == null) {
          throw const V3Failure('native_execution_unavailable', retryable: true);
        }
        return await provider.withUnit(operation.dbUuid, (execution) {
          enteredUnit = true;
          return entered(execution);
        });
      } catch (error) {
        if (!enteredUnit) {
          RuntimeDiagnostics.uploadStall(UploadStallPhase.nativeEntry, error: error);
        }
        rethrow;
      }
    });
  }

  Future<T> atomic<T>(Future<T> Function(Transaction) action) async {
    AuthCommitFence.requireOutsideSql();
    if (_ended) throw const V3Failure('normal_writer_closed', retryable: true);
    if (_atomicPending) {
      throw _admissionBusy(
        source: AdmissionRefusalSource.concurrentSql,
        entry: _participation == null
            ? AdmissionWorkEntry.sharedWork
            : AdmissionWorkEntry.collection,
      );
    }
    if (_participation == null && SyncOperationAdmission.ownsCurrentSync) {
      throw _busyFromActiveOwner(source: AdmissionRefusalSource.sameZoneOwner);
    }
    _atomicPending = true;
    debugAtomics++;
    final renewal = Zone.current[_renewalKey] as _LeaseRenewal?;
    try {
      // Independent uploads fail busy and unwind the original native unit.
      // A valid participant already names the live collector; it acquires,
      // renews and releases no lease of its own.
      if (_participation == null) {
        if (SyncOperationAdmission.hasOwner) {
          throw _busyFromActiveOwner();
        }
        final lease = await store.leaseRow('personal_sync');
        if (lease != null &&
            (lease['until'] as String).compareTo(isoUtc(DateTime.now())) > 0 &&
            !store.isLeaseOwnerDead(lease['owner'] as String)) {
          throw _busyFromFacts(
            SyncOperationAdmission.leaseBusyFacts(
              store,
              lease['owner'] as String,
            ),
          );
        }
      }
      await RuntimeDiagnostics.uploadStep(
        UploadStep.authorityCurrent,
        () => FenceFacts.window(
          store.db,
          () => _operation.requireCurrent(fence, ticket, store.db),
        ),
      );
      if (!await RuntimeDiagnostics.uploadStep(
        UploadStep.sharingCheck,
        _isSharingActive,
      )) {
        throw const V3Failure('sharing_not_allowed', retryable: false);
      }
      Future<_Result<T>> write({
        Future<void> Function(Transaction tx)? onTxEnter,
        Future<void> Function(Transaction tx)? onTxExit,
      }) async {
        // Fresh live-zone fence for EACH DB segment; the original operation and
        // ticket remain immutable across all HTTP and SQL segments.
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
        Future<void> before(Transaction tx, AuthWriteContext context) async {
          await _participation?.requireInTx(tx);
          await _operation.requireCurrent(fence, ticket, tx);
          await admission.requireInTx(tx, context);
        }

        var ownWriteChecked = false;
        String? ownership;
        Future<void> after(Transaction tx, AuthWriteContext context) async {
          await _participation?.requireInTx(tx);
          ownership = await _operation.requireCurrentAfterOwnWrite(
            fence,
            ticket,
            tx,
          );
          ownWriteChecked = true;
          await admission.requireInTx(tx, context);
        }

        final result = await fence.withAuthWrite<_Result<T>>(
          ticket: ticket,
          rules: AuthWriteRules(
            before: before,
            after: after,
            onTxEnter: onTxEnter,
            onTxExit: onTxExit,
          ),
          action: (tx, _) async {
            if (renewal != null &&
                !renewal.closed &&
                !await renewal.renew(tx)) {
              throw const V3Failure('context_mismatch', retryable: false);
            }
            return _Result(await action(tx));
          },
        );
        // Committed: this transaction's own ownership publication becomes the
        // expected value. A rolled-back write never reaches this line.
        if (ownWriteChecked) _operation.adoptCommittedOwnership(ownership);
        return result;
      }

      SyncAdmissionBusyFacts? busyFacts;
      final result = _participation == null
          ? (debugUseLegacyIndependentAdmission
                ? await SyncOperationAdmission.run<_Result<T>?>(
                    write,
                    null,
                    openStore: () async => store,
                    onBusy: (facts) => busyFacts = facts,
                  )
                : await SyncOperationAdmission.runShortIndependentWrite<
                    _Result<T>?
                  >(
                    ({required onTxEnter, required onTxExit}) =>
                        write(onTxEnter: onTxEnter, onTxExit: onTxExit),
                    null,
                    store: store,
                    onBusy: (facts) => busyFacts = facts,
                  ))
          : await _participatingSql(_participation, write);
      if (result == null) {
        throw _busyFromFacts(busyFacts);
      }
      return result.value;
    } finally {
      _atomicPending = false;
    }
  }

  /// Read-only twin of [atomic] for "is this attempt still current" (S2′):
  /// the same memory checks, the same `:151` pre-check, the same sharing
  /// check, and in ONE read transaction the same start/before/after/end
  /// judgements — without a native write permit, an exclusive transaction or
  /// a personal_sync lease. Independent attempts have no admission owner here
  /// (its one-shot owner's baselines are read just before the write and the
  /// original-operation checks are stricter; proven by the differential test).
  Future<T> verifyRead<T>(Future<T> Function(Transaction tx) read) async {
    AuthCommitFence.requireOutsideSql();
    if (_ended) throw const V3Failure('normal_writer_closed', retryable: true);
    if (_atomicPending) {
      throw _admissionBusy(
        source: AdmissionRefusalSource.concurrentSql,
        entry: _participation == null
            ? AdmissionWorkEntry.sharedWork
            : AdmissionWorkEntry.collection,
      );
    }
    if (_participation == null && SyncOperationAdmission.ownsCurrentSync) {
      throw _busyFromActiveOwner(source: AdmissionRefusalSource.sameZoneOwner);
    }
    _atomicPending = true;
    debugVerifies++;
    try {
      if (_participation == null) {
        if (SyncOperationAdmission.hasOwner) {
          throw _busyFromActiveOwner();
        }
        final lease = await store.leaseRow('personal_sync');
        if (lease != null &&
            (lease['until'] as String).compareTo(isoUtc(DateTime.now())) > 0 &&
            !store.isLeaseOwnerDead(lease['owner'] as String)) {
          throw _busyFromFacts(
            SyncOperationAdmission.leaseBusyFacts(
              store,
              lease['owner'] as String,
            ),
          );
        }
      }
      await RuntimeDiagnostics.uploadStep(
        UploadStep.authorityCurrent,
        () => FenceFacts.window(
          store.db,
          () => _operation.requireCurrent(fence, ticket, store.db),
        ),
      );
      if (!await RuntimeDiagnostics.uploadStep(
        UploadStep.sharingCheck,
        _isSharingActive,
      )) {
        throw const V3Failure('sharing_not_allowed', retryable: false);
      }
      Future<T> read0() {
        final admission = _participation == null
            ? null
            : SyncOperationAdmission.accountFence(store, fence, ticket);
        if (_participation != null && admission == null) {
          throw const V3Failure(
            'normal_admission_unavailable',
            retryable: true,
          );
        }
        return fence.withAuthRead<T>(
          ticket: ticket,
          before: (tx) async {
            await _participation?.requireInTx(tx);
            await _operation.requireCurrent(fence, ticket, tx);
            await admission?.requireInRead(tx);
          },
          action: read,
          after: (tx) async {
            await _participation?.requireInTx(tx);
            await _operation.requireCurrentAfterOwnWrite(fence, ticket, tx);
            await admission?.requireInRead(tx);
          },
        );
      }

      return _participation == null
          ? await read0()
          : await _participatingSql(_participation, read0);
    } finally {
      _atomicPending = false;
    }
  }

  Future<bool> currentInTx(DatabaseExecutor executor) async {
    if (_ended || executor is! Transaction) return false;
    final context = AuthWriteContext.current;
    final admission = SyncOperationAdmission.accountFence(store, fence, ticket);
    if (context == null || admission == null) return false;
    await FenceFacts.window(executor, () async {
      await _participation?.requireInTx(executor);
      await _operation.requireCurrent(fence, ticket, executor);
      await admission.requireInTx(executor, context);
    });
    return true;
  }

  /// [currentInTx] for a read-only fence transaction (S5): the same checks
  /// without the write context. Independent attempts have no admission owner
  /// outside a write (as in [verifyRead]).
  Future<bool> currentInRead(DatabaseExecutor executor) async {
    if (_ended || executor is! Transaction) return false;
    final admission = _participation == null
        ? null
        : SyncOperationAdmission.accountFence(store, fence, ticket);
    if (_participation != null && admission == null) return false;
    await FenceFacts.window(executor, () async {
      await _participation?.requireInTx(executor);
      await _operation.requireCurrent(fence, ticket, executor);
      await admission?.requireInRead(executor);
    });
    return true;
  }

  SqlV3State state(String scope) {
    if (_ended) throw const V3Failure('normal_writer_closed', retryable: true);
    return SqlV3State(
      store.db,
      scope,
      authTicket: ticket,
      writeExecutor: atomic,
      transactionCurrent: currentInTx,
    );
  }

  SqlV3State stateIn(Transaction tx, String scope) {
    if (_ended) throw const V3Failure('normal_writer_closed', retryable: true);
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

/// Original attempt evidence, captured BEFORE its native admission and HTTP.
/// No AuthTicket/Context is reconstructed and no later admission refreshes it.
class _NormalOperation {
  _NormalOperation(
    this.dbUuid,
    this.workGeneration,
    this.accessRevision,
    this.authStamp,
    this.scope,
    this._ownershipValue,
  );
  final String dbUuid, workGeneration, accessRevision, authStamp;
  final AuthScopeSnapshot scope;

  /// Expected sharing ownership control. Changes only to a value this same
  /// operation wrote inside its own exclusive authority transaction, and only
  /// after that transaction committed ([adoptCommittedOwnership]).
  String? _ownershipValue;

  static Future<String?> readSharingOwnership(
    CommunityStore store,
    String dbUuid,
    String owner,
    DatabaseExecutor executor,
  ) async {
    final value = await store.meta(ownershipUploadKey(dbUuid, owner), executor);
    if (value == null) {
      return null; // no additional local hold; never upload authority
    }
    final AccountUploadControl control;
    try {
      control = AccountUploadControl.parse(jsonDecode(value));
    } on FormatException {
      throw const AuthFenceWait('ownership_control_invalid');
    }
    if (control.blocked) {
      throw const SyncAdmissionDenied(SyncAdmissionReason.ownershipBlocked);
    }
    return value;
  }

  static Future<_NormalOperation> capture(
    CommunityStore store,
    Transaction tx,
    String owner,
  ) async {
    await SyncOperationAdmission.checkOwnership(executor: tx);
    final uuid = await store.meta('db_incarnation', tx);
    if (uuid == null || uuid.isEmpty) {
      throw const AuthFenceWait('db_incarnation_unavailable');
    }
    final fence = AuthCommitFence(store: store, dbUuid: uuid);
    final auth = await fence.readAuthority(tx);
    if (auth == null ||
        auth.phase != AuthPhase.stable ||
        auth.pendingOpId != null ||
        auth.dbUuid != uuid ||
        auth.ownerId != owner) {
      throw const AuthFenceWait('original_operation_changed');
    }
    final scope = await AuthScopeSnapshot.read(tx);
    final fingerprint = sha256
        .convert(utf8.encode('sr-community-account|v1|$owner'))
        .toString()
        .substring(0, 32);
    if (scope.context?['state'] != 'active' ||
        scope.context?['contributor_fingerprint'] != fingerprint) {
      throw const AuthFenceWait('scope_changed');
    }
    if (await store.meta('access_explicit_denial_v1', tx) != null) {
      throw const AuthFenceWait('access_denial_changed');
    }
    return _NormalOperation(
      uuid,
      await store.meta('work_generation', tx) ?? '0',
      await store.meta('access_denial_revision_v1', tx) ?? '0',
      auth.stamp,
      scope,
      await readSharingOwnership(store, uuid, owner, tx),
    );
  }

  Future<void> requireCurrent(
    AuthCommitFence fence,
    AuthTicket ticket,
    DatabaseExecutor executor,
  ) async {
    await _requireOriginal(fence, ticket, executor);
    if (await readSharingOwnership(
          fence.store,
          dbUuid,
          ticket.ownerId,
          executor,
        ) !=
        _ownershipValue) {
      throw const AuthFenceWait('ownership_control_changed');
    }
    await _requireRevisions(fence, executor);
  }

  /// After-guard of ONE exclusive authority transaction whose before-guard
  /// already matched [_ownershipValue] via [requireCurrent]. No other writer
  /// can commit inside that transaction, so a different value here is this
  /// operation's own publication (the ownership gate runs its SQL through
  /// this writer). Blocked/invalid still throws in [readSharingOwnership].
  /// Returns the value to adopt once the transaction has committed.
  Future<String?> requireCurrentAfterOwnWrite(
    AuthCommitFence fence,
    AuthTicket ticket,
    Transaction tx,
  ) async {
    await _requireOriginal(fence, ticket, tx);
    final value = await readSharingOwnership(
      fence.store,
      dbUuid,
      ticket.ownerId,
      tx,
    );
    await _requireRevisions(fence, tx);
    return value;
  }

  void adoptCommittedOwnership(String? value) => _ownershipValue = value;

  Future<void> _requireOriginal(
    AuthCommitFence fence,
    AuthTicket ticket,
    DatabaseExecutor executor,
  ) async {
    if (executor is Transaction) {
      await fence.verifyExecutionDbInTx(executor, ticket.execution);
    } else {
      // S3: same judgement in place, no read transaction for it.
      await fence.verifyExecutionDbOutsideTx(ticket.execution);
    }
    if (fence.dbUuid != dbUuid ||
        (await fence.readAuthority(executor))?.stamp != authStamp ||
        !await scope.matches(executor) ||
        !await ticket.scope.matches(executor)) {
      throw const AuthFenceWait('original_operation_changed');
    }
  }

  Future<void> _requireRevisions(
    AuthCommitFence fence,
    DatabaseExecutor executor,
  ) async {
    if ((await fence.store.meta('work_generation', executor) ?? '0') !=
        workGeneration) {
      throw const AuthFenceWait('work_generation_changed');
    }
    if ((await fence.store.meta('access_denial_revision_v1', executor) ??
                '0') !=
            accessRevision ||
        await fence.store.meta('access_explicit_denial_v1', executor) != null) {
      throw const AuthFenceWait('access_denial_changed');
    }
  }
}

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
        shortSql: false,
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
