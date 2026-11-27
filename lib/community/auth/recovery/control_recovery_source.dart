// D221 RECOVERY-PLAN v2 §1.2-3..6, §1.3, §1.4, §7.5 (D1): the CONTROL Dart private source of a verified
// control-only cold recovery. Native preserved the damaged control family, published a gated candidate that
// keeps the original continuity (bound D, reset state) and is waiting for this source. The source:
//
//  1. reads the ORIGINAL independent records — install/D/auth/personal/exchange observation
//     (`inspectControlBootstrapSources`), the auth authority row (`AuthCommitFence.readAuthority`), the frozen
//     requests/sequence bounds/references (`inspectRecoveryFrozenSnapshot`) and their signatures/keys/counters
//     (`inspectRecoveryFrozenContinuity` + native read-only `inspectSequence`) — all inside the
//     `controlRecoverySource=<sourceCheckId>` lease ([RecoverySourceIoScope]), never through
//     `CommunityStore.open` or a normal loader (no migration, cursor move, cleanup, key or sequence);
//  2. decides the RecoveryProgram ONLY from values it read (no pending + Ready → bootstrap_only, the original
//     auth pending → auth_pending; native rejects a program that does not match its continuity, e.g. a reset
//     InProgress, which has no Dart workflow: U2);
//  3. rechecks A (D + authority) and F (frozen references) right before the notice, closes SQL, then notifies
//     inside the same lease;
//  4. between sourceVerified and pendingResolved hands the original obligation to [ControlRecoveryContinuation]
//     (restricted entry under the recovery consumer), then validates the CURRENT source again under the next
//     checkId and sends pendingResolved only when the program is unchanged.
//
// Unreadable/malformed is never absence; a failed read sends no notice (§1.4): the original stays preserved,
// the candidate stays gated and the next actual restart validates again. No timer, retry or default value.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../../../services/control_bootstrap_inspection.dart';
import '../../../services/file_storage.dart'
    show ControlStorageScope, DatabaseStorageBusy;
import '../../../services/sqlite_connection.dart';
import '../../campaign/control/control_recovery_approval.dart';
import '../../campaign/control/control_recovery_types.dart';
import '../../campaign/control/control_v2_codec.dart';
import '../../campaign/control/control_v2_transport.dart';
import '../../community_store.dart' show CommunityStore;
import '../../installation_identity_port.dart';
import '../../v3/recovery_frozen_snapshot.dart';
import '../auth_commit_fence.dart';
import 'control_recovery_program_record.dart';
import 'frozen_continuity.dart';
import 'recovery_source_io_scope.dart';

/// The result of one control-only recovery run (§7.5). None of these is consent, an AuthTicket or a send
/// permission; ordinary work still goes through the normal status/bootstrap/admission after approval.
sealed class ControlRecoveryOutcome {
  const ControlRecoveryOutcome();
}

/// Native answered pendingResolved with recovered/approved.
final class ControlRecoveryApproved extends ControlRecoveryOutcome {
  const ControlRecoveryApproved();
  @override
  String toString() => 'ControlRecoveryApproved()';
}

/// The source could not be verified (or names an obligation no workflow continues). No notice was sent for
/// the failing step; the original stays preserved and the gate closed until the next actual restart.
final class ControlRecoveryRefused extends ControlRecoveryOutcome {
  const ControlRecoveryRefused(this.reason);
  final String reason;
  @override
  String toString() => 'ControlRecoveryRefused($reason)';
}

/// Not finished yet and nothing failed: native is in a phase this run does not answer, or the original
/// obligation is legitimately waiting (e.g. an official-scope pending awaiting the user's own login).
/// What a [ControlRecoveryWaiting] waits for (D274 R2: the screen promises "reopen the app" only where a new
/// process actually changes the answer).
enum ControlRecoveryWaitKind {
  /// Native's plan is in a phase this run does not answer; a new OS process observes and continues it.
  nativePhase,

  /// The source I/O lease of this engine is not registered (engine lost); a new process registers it again.
  engineLease,

  /// The original obligation legitimately waits (e.g. official-scope pending awaiting the user's login).
  /// Reopening does not change it.
  originalObligation,

  /// A native wait answer (storage busy, …); retrying in this process may already succeed.
  nativeWait,
}

final class ControlRecoveryWaiting extends ControlRecoveryOutcome {
  const ControlRecoveryWaiting(this.reason, this.kind);
  final String reason;
  final ControlRecoveryWaitKind kind;
  @override
  String toString() => 'ControlRecoveryWaiting($reason)';
}

/// The original obligation of a verified program, continued between sourceVerified and pendingResolved under
/// native's recovery consumer (Sol §5.1): bootstrap_only → beginBootstrap/bootstrapDbVerified(D)/ActualEnd and
/// the read-only preparation unit; auth_pending → the original pending under community_prepare. It must not
/// start new intents, writes, signatures, sequences or POSTs (native's ControlRecoveryGate refuses them too).
abstract interface class ControlRecoveryContinuation {
  /// Returns `null` when the obligation finished, or a waiting reason when it legitimately cannot finish yet.
  /// Throws on failure (the run propagates it; pendingResolved is not sent).
  Future<String?> resume({
    required RecoveryProgram program,
    required ControlRecoveryReply applied,
  });
}

/// One successful validation: the program decided from actual reads.
final class _Verified {
  const _Verified(this.program, this.authority);
  final RecoveryProgram program;

  /// The authority row this validation read (null: no row), for the expected-transition check.
  final AuthAuthoritySnapshot? authority;
}

final class _Refusal implements Exception {
  const _Refusal(this.reason);
  final String reason;
}

final class ControlRecoverySource {
  ControlRecoverySource({
    required ControlV2Transport transport,
    required String communityPath,
    required ControlRecoveryContinuation continuation,
    String? scopeRoot,
    String Function()? newRevision,
    Future<InstallationIdentityRead> Function()? installPort,
  }) : _transport = transport,
       _communityPath = communityPath,
       _continuation = continuation,
       _scopeRoot = scopeRoot,
       _newRevision = newRevision ?? controlV2NewNonce,
       _installPort = installPort,
       _record = ControlRecoveryProgramRecord(
         communityPath: communityPath,
         scopeRoot: scopeRoot,
       );

  final ControlV2Transport _transport;
  final String _communityPath;
  final ControlRecoveryContinuation _continuation;
  final String? _scopeRoot;
  final String Function() _newRevision;
  final Future<InstallationIdentityRead> Function()? _installPort;
  final ControlRecoveryProgramRecord _record;

  /// Answers [observed], native's observe reply of a control-only plan.
  Future<ControlRecoveryOutcome> run(ControlRecoveryReply observed) async {
    AuthCommitFence.requireOutsideSql();
    if (observed.state != ControlRecoveryState.recovering ||
        observed.origin != ControlRecoveryOrigin.verifiedControlOnly) {
      throw ArgumentError.value(
        observed,
        'observed',
        'not a control-only plan',
      );
    }
    var latest = observed;
    if (latest.phase != ControlRecoveryPhase.awaitingSource &&
        latest.phase != ControlRecoveryPhase.awaitingPending) {
      return ControlRecoveryWaiting(
        'native_${latest.phase.wire}',
        ControlRecoveryWaitKind.nativePhase,
      );
    }
    // The program this source already recorded for THIS recovery, if any (K1 회신 2): a new OS process sees
    // awaiting_source again although native's journal holds the applied program.
    final retained = await _record.read(
      recoveryId: latest.recoveryId!,
      candidateEpoch: latest.candidateEpoch!,
    );
    final RecoveryProgram? recorded;
    switch (retained) {
      case RetainedProgramFailed(:final reason):
        return ControlRecoveryRefused(reason);
      case RetainedProgramPresent(:final program):
        recorded = program;
      case RetainedProgramAbsent() || RetainedProgramOther():
        if (latest.phase == ControlRecoveryPhase.awaitingPending) {
          // awaiting_pending is reported only in the process that applied sourceVerified, and this source
          // records before it notifies: a missing record here is a lost record, never guessed.
          return const ControlRecoveryRefused('recovery_record_absent');
        }
        recorded = null;
    }
    final RecoveryProgram program;
    if (latest.phase == ControlRecoveryPhase.awaitingSource) {
      final first = await _validate(
        latest,
        ControlRecoveryStep.sourceVerified,
        expected: recorded,
      );
      if (first is! _Applied) return first as ControlRecoveryOutcome;
      program = first.program;
      latest = first.reply;
      if (latest.state != ControlRecoveryState.recovering ||
          latest.phase != ControlRecoveryPhase.awaitingPending) {
        return _nativeOutcome(latest);
      }
    } else {
      // The same process (e.g. a new engine binding) after sourceVerified was applied: the earlier validation is
      // never reused; the current source is validated again against the recorded program.
      final current = await _validate(latest, null, expected: recorded);
      if (current is! _Applied) return current as ControlRecoveryOutcome;
      program = current.program;
    }
    final waiting = await _continuation.resume(
      program: program,
      applied: latest,
    );
    if (waiting != null) {
      return ControlRecoveryWaiting(
        waiting,
        ControlRecoveryWaitKind.originalObligation,
      );
    }
    final last = await _validate(
      latest,
      ControlRecoveryStep.pendingResolved,
      expected: program,
    );
    if (last is! _Applied) return last as ControlRecoveryOutcome;
    final done = last.reply;
    if (done.state == ControlRecoveryState.recovered &&
        done.phase == ControlRecoveryPhase.approved) {
      return const ControlRecoveryApproved();
    }
    return _nativeOutcome(done);
  }

  ControlRecoveryOutcome _nativeOutcome(ControlRecoveryReply reply) =>
      reply.state == ControlRecoveryState.fault
      ? ControlRecoveryRefused('native_${reply.reason.wire}')
      : ControlRecoveryWaiting(
          'native_${reply.phase.wire}',
          ControlRecoveryWaitKind.nativePhase,
        );

  /// One validation run inside the lease of [latest]'s sourceCheckId. With [step] the notice is sent inside
  /// the same lease after the final A/F recheck; without it only the program is returned. [expected] is the
  /// program the earlier step applied. The current source must still carry that same obligation, or show
  /// exactly its expected completion ([_completedOriginalPending]); then [expected] itself is re-sent. Anything
  /// else is `source_changed`, never re-sent.
  Future<Object> _validate(
    ControlRecoveryReply latest,
    ControlRecoveryStep? step, {
    RecoveryProgram? expected,
  }) async {
    final checkId = latest.sourceCheckId!;
    try {
      return await RecoverySourceIoScope.run<
        Object
      >(checkId, _communityPath, () async {
        final reads = ControlStorageScope.create();
        final _Verified verified;
        try {
          verified = await reads.run(() => _readSource(latest));
        } finally {
          // The sqflite facade can mark a handle closed after its transport
          // reports a failed close. Require the storage manager's raw ACK.
          try {
            await reads.closeRelated();
          } on DatabaseStorageBusy {
            throw const _Refusal('source_close_failed');
          }
        }
        final program = expected ?? verified.program;
        if (expected != null &&
            controlV2Canonical(expected.toWire()) !=
                controlV2Canonical(verified.program.toWire()) &&
            !_completedOriginalPending(expected, verified)) {
          throw const _Refusal('source_changed');
        }
        if (step == null) return _Applied(program, latest);
        if (expected == null) {
          // Record before the first notice of this recovery; a program that could not be recorded is not sent.
          try {
            await _record.write(
              recoveryId: latest.recoveryId!,
              candidateEpoch: latest.candidateEpoch!,
              program: program,
            );
          } catch (_) {
            throw const _Refusal('recovery_record_write_failed');
          }
        }
        final reply = await _transport.resolveControlRecovery(
          step,
          latest: latest,
          proof: ControlRecoverySourceProof.verified(
            program: program,
            sourceRevision: _newRevision(),
          ),
        );
        return _Applied(program, reply);
      });
    } on _Refusal catch (refusal) {
      return ControlRecoveryRefused(refusal.reason);
    } on RecoverySourceIoUnregistered catch (error) {
      return ControlRecoveryWaiting(
        error.code,
        ControlRecoveryWaitKind.engineLease,
      );
    } on ControlV2Wait catch (wait) {
      return ControlRecoveryWaiting(
        wait.reason,
        ControlRecoveryWaitKind.nativeWait,
      );
    }
  }

  Future<_Verified> _readSource(ControlRecoveryReply latest) async {
    AuthCommitFence.requireOutsideSql();
    // Raw secure single slots first, outside any SQL transaction (RECOVERY-QA "OUTSIDE SQL tx").
    final secure = await readRecoveryFrozenSecureReadSet();
    final inspection = await inspectControlBootstrapSources(
      communityPath: _communityPath,
      installPort: _installPort,
      scopeRoot: _scopeRoot,
    );
    final d = _gateInspection(inspection);
    final Database db;
    try {
      db = await openAppDatabase(
        _communityPath,
        readOnly: true,
        singleInstance: false,
      );
    } catch (_) {
      throw const _Refusal('source_unreadable');
    }
    var closed = false;
    Future<void> close() async {
      if (closed) return;
      closed = true;
      await db.close();
    }

    try {
      final fence = AuthCommitFence(
        store: CommunityStore.attached(db),
        dbUuid: d,
      );
      // One read snapshot: D, A and F are read together.
      final first = await _readSnapshot(db, fence, d, secure);
      final program = _decideProgram(fence, d, first.authority);
      final continuity = await inspectRecoveryFrozenContinuity(
        database: db,
        snapshot: first.frozen,
        recoveryId: latest.recoveryId!,
        inspectExistingSequence: (scopeHash) =>
            _transport.inspectSequence(latest: latest, scopeHash: scopeHash),
      );
      // Its last step is the final A/F recheck (`recheckRecoveryFrozenSnapshot`: the authority digest covers
      // meta D, auth_authority and the context binding; the frozen digest covers F). Personal unsigned draft
      // appends (P) are outside both digests and do not restart or block anything (case 56).
      if (continuity.kind == FrozenContinuityKind.blocked) {
        throw _Refusal('frozen_${continuity.reason.name}');
      }
      await close();
      return _Verified(program, first.authority);
    } on _Refusal {
      rethrow;
    } on Error {
      rethrow;
    } catch (_) {
      throw const _Refusal('source_unreadable');
    } finally {
      try {
        await close();
      } catch (_) {
        // A close failure after a decided refusal keeps that refusal; after success it is a refusal below.
      }
    }
  }

  /// The only accepted change between the notices (RECOVERY-QA "expected transition"): the continuation
  /// finished the ORIGINAL auth pending of [expected] — the authority row is no longer transitioning, keeps D and
  /// the generation, and records that exact operation, target and generation as its last completion
  /// (`AuthTransitionController._finish`). A different op/target/generation or a new pending is not this.
  bool _completedOriginalPending(RecoveryProgram expected, _Verified current) {
    final row = current.authority;
    if (expected.kind != RecoveryProgramKind.authPending ||
        current.program.kind != RecoveryProgramKind.bootstrapOnly ||
        current.program.dbUuid != expected.dbUuid ||
        row == null ||
        row.phase == AuthPhase.transitioning ||
        row.generation != expected.authGeneration) {
      return false;
    }
    final descriptor = row.row['last_completed_descriptor'];
    return row.row['last_completed_op_id'] == expected.pendingOperationId &&
        row.row['last_completed_generation'] == expected.authGeneration &&
        descriptor is String &&
        controlRecoveryTargetDigest(descriptor) == expected.targetDigest;
  }

  /// The observation items the control-only source needs readable. Every item is required to be a real read
  /// (present or absent); unreadable/malformed anywhere refuses — the inspection already reports unknown
  /// retained items as malformed (`inventoryUnclassified`).
  String _gateInspection(OwnerBootstrapInspection inspection) {
    if (inspection.closeFailed) throw const _Refusal('source_close_failed');
    if (!inspection.communityFileExists) {
      throw const _Refusal('source_community_absent');
    }
    final items = <BootstrapItem>[
      inspection.dbIncarnation,
      inspection.authority,
      inspection.preparationCount,
      inspection.revokePending,
      inspection.denialRevision,
      inspection.localDatasetId,
      inspection.context,
      inspection.sharedChangeRecord,
      inspection.creationReceipt,
      inspection.activationTrace,
      inspection.currentGenerationTrace,
      inspection.secureConsentHistory,
      inspection.secureSession,
      inspection.securePendingLogin,
      inspection.secureConsumedCallback,
      inspection.secureConnection,
      inspection.secureSessionWait,
      inspection.secureSessionRejected,
      inspection.prefsSharedAccess,
      inspection.metaAccess,
      inspection.fileExchange,
      inspection.sharedLeases,
      inspection.datasetExchange,
      inspection.inventoryUnclassified,
      inspection.personalDb,
      inspection.personalOwner,
      inspection.personalPending,
      inspection.personalRestart,
      inspection.personalPhase,
      inspection.configurationRevision,
      inspection.prefsV10Migrated,
      inspection.prefsV11Initialized,
      inspection.sessionKey,
    ];
    if (items.any((i) => i.state == BootstrapItemState.unreadable)) {
      throw const _Refusal('source_unreadable');
    }
    if (items.any((i) => i.state == BootstrapItemState.malformed)) {
      throw const _Refusal('source_malformed');
    }
    final d = inspection.dbIncarnation;
    if (d.state != BootstrapItemState.present || d.value is! String) {
      // Bound continuity with no readable original D: never minted, never guessed (필수 보완 A).
      throw const _Refusal('source_uuid_absent');
    }
    // An in-progress personal account change or personal DB exchange is an obligation no RecoveryProgram
    // carries; it is not continued, guessed finished or discarded here.
    if (inspection.personalPending.state == BootstrapItemState.present ||
        inspection.personalPhase.state == BootstrapItemState.present) {
      throw const _Refusal('personal_change_pending');
    }
    if (inspection.fileExchange.state == BootstrapItemState.present) {
      throw const _Refusal('exchange_in_progress');
    }
    // case 47 `authority_required_but_absent`: an auth transition preparation receipt is written only inside a
    // transition capability, and beginning a transition creates the authority row (auth_transition.dart
    // `tx.insert('auth_authority', row)`). A preparation row with no authority row is an inconsistent original,
    // never "no auth obligation" (bootstrap_only).
    final preparations = inspection.preparationCount;
    if (inspection.authority.state == BootstrapItemState.absent &&
        preparations.state == BootstrapItemState.present &&
        preparations.value is int &&
        (preparations.value as int) > 0) {
      throw const _Refusal('authority_required_but_absent');
    }
    return d.value as String;
  }

  Future<({AuthAuthoritySnapshot? authority, RecoveryFrozenSnapshot frozen})>
  _readSnapshot(
    Database db,
    AuthCommitFence fence,
    String d,
    RecoveryFrozenSecureReadSet secure,
  ) => db.transaction((tx) async {
    await _requireSameD(tx, d);
    final authority = await _authority(fence, tx, d);
    final frozen = await inspectRecoveryFrozenSnapshot(
      tx,
      secureReadSet: secure,
    );
    return (authority: authority, frozen: frozen);
  }, exclusive: false);

  Future<void> _requireSameD(DatabaseExecutor tx, String d) async {
    final rows = await tx.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: ['db_incarnation'],
    );
    if (rows.length != 1 || rows.single['value'] != d) {
      throw const _Refusal('source_changed');
    }
  }

  Future<AuthAuthoritySnapshot?> _authority(
    AuthCommitFence fence,
    DatabaseExecutor tx,
    String d,
  ) async {
    final AuthAuthoritySnapshot? authority;
    try {
      authority = await fence.readAuthority(tx);
    } on AuthFenceWait {
      throw const _Refusal('auth_unreadable');
    }
    if (authority != null && authority.dbUuid != d) {
      throw const _Refusal('auth_scope_inconsistent');
    }
    return authority;
  }

  /// The program from the values actually read (§1.3 last paragraph). A transitioning authority row is the
  /// original auth pending: its op/target/generation are passed on unchanged; a descriptor the controller
  /// cannot parse is an unsupported original pending (case 49), never replaced.
  RecoveryProgram _decideProgram(
    AuthCommitFence fence,
    String d,
    AuthAuthoritySnapshot? authority,
  ) {
    if (authority == null || authority.phase != AuthPhase.transitioning) {
      return RecoveryProgram.fromWire({
        'kind': RecoveryProgramKind.bootstrapOnly.wire,
        'dbUuid': d,
        'pendingOperationId': null,
        'targetDigest': null,
        'authGeneration': null,
        'targetDbUuid': null,
      });
    }
    try {
      AuthTransitionController(
        fence: fence,
        protection: null,
      ).observedPending(authority);
    } on AuthFenceWait {
      throw const _Refusal('auth_pending_unsupported');
    }
    final descriptor = authority.row['target_descriptor'] as String;
    try {
      return RecoveryProgram.fromWire({
        'kind': RecoveryProgramKind.authPending.wire,
        'dbUuid': d,
        'pendingOperationId': authority.pendingOpId,
        'targetDigest': controlRecoveryTargetDigest(descriptor),
        'authGeneration': authority.generation,
        'targetDbUuid': null,
      });
    } on ControlV2ProtocolError {
      // e.g. an original op id longer than the contract allows: unsupported, never shortened.
      throw const _Refusal('auth_pending_unsupported');
    }
  }
}

final class _Applied {
  const _Applied(this.program, this.reply);
  final RecoveryProgram program;
  final ControlRecoveryReply reply;
}

/// RecoveryProgram.targetDigest of an original auth pending: lowercase SHA-256 of the UTF-8 bytes of the
/// authority row's stored `target_descriptor`, exactly as stored (no re-canonicalization).
String controlRecoveryTargetDigest(String storedDescriptor) =>
    sha256.convert(utf8.encode(storedDescriptor)).toString();
