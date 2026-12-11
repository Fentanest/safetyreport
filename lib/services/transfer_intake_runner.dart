// optlink-4.9.1 CREATION-SCOPE §6 F6 (D245/D247/D248) & issue 151: startup fence, V4 restart step,
// evidence observation, and completion of any historical in-progress quarantine.
//
// Runs before any shared consumer (community task registration, community store open, auth/product bootstrap).
// Issue 151 disables starting any new T2/T3 device-transfer quarantine (this runner never calls
// `transferQuarantineBegin`). Unfinished historical T2/V4 quarantines (`inProgress`) still resume to
// completion, and failures are never swallowed: the community fence stays closed for this session.
import 'package:app_file_storage/app_file_storage.dart'
    show DatabaseStorageBusy, PrivateFiles, TransferChannel;

import 'dart:convert';
import 'dart:io' show Directory, Platform;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show getDatabasesPath;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community/auth/auth_commit_fence.dart' show AuthSessionWriterLatch;
import '../community/community_store.dart' show communityStoreFileName;
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/creation_scope_record.dart';
import '../community/creation_activation_port.dart' show creationScopeLockFile;
import '../community/installation_identity_port.dart';
import '../community/sharing_restart_state.dart';
import 'app_storage_scope.dart';
import 'community_auth_config.dart';
import 'control_bootstrap_inspection.dart';
import 'local_db_service.dart';
import 'orphan_db_recovery.dart';
import 'sharing_restart_facts.dart';
import 'sharing_restart_judge.dart';
import 'sharing_restart_native.dart';
import 'sharing_restart_request.dart';
import 'shared_history_upload_obligations.dart';
import 'transfer_family.g.dart';
import 'transfer_intake.dart';
import 'transfer_owner_facts.dart';
import 'unbound_legacy_restart_judge.dart';

/// D274 (design v4.5 §2.3): what the user-confirmed restart step did at this start.
sealed class SharingRestartStep {
  const SharingRestartStep();
}

/// No `requested` record (none, or already applied / not applied at an earlier start).
final class RestartStepNone extends SharingRestartStep {
  const RestartStepNone();
}

/// The restart was applied at this start (quarantine complete, record `applied`).
final class RestartStepApplied extends SharingRestartStep {
  const RestartStepApplied();
}

/// The re-judgment did not apply it. [reason] null = healthy now (no stop text).
final class RestartStepNotApplied extends SharingRestartStep {
  const RestartStepNotApplied(this.reason);
  final SharingRestartRefusal? reason;
}

/// The step could not finish: the community side stays closed this session, the next start retries.
final class RestartStepFailed extends SharingRestartStep {
  const RestartStepFailed(this.failure, {this.failedStarts});
  final SharingRestartStepFailure failure;

  /// For a readable `requested` record: how many starts in a row this restart did not finish (counted in the
  /// record, `failedStarts`). Null when the record was unreadable or the count could not be written.
  final int? failedStarts;
}

/// Typed failure of the restart step (its code is the runtime diagnostic code).
final class SharingRestartStepFailure implements Exception {
  const SharingRestartStepFailure(this.code, [this.cause]);

  /// `sharing_restart_request_unreadable` | `sharing_restart_claim_refused` | `sharing_restart_step_failed`.
  final String code;
  final Object? cause;
  static const requestUnreadable = 'sharing_restart_request_unreadable';
  static const claimRefused = 'sharing_restart_claim_refused';
  static const stepFailed = 'sharing_restart_step_failed';
  @override
  String toString() => 'SharingRestartStepFailure($code)';
}

class TransferIntakeOutcome {
  const TransferIntakeOutcome(
    this.decision, {
    this.failure,
    this.evidence,
    this.manifestIncarnations = const [],
    this.manifestFailure,
    this.restart = const RestartStepNone(),
  });

  /// D274: the restart step of this start.
  final SharingRestartStep restart;

  TransferIntakeOutcome _withRestart(SharingRestartStep step) =>
      TransferIntakeOutcome(
        decision,
        failure: failure,
        evidence: evidence,
        manifestIncarnations: manifestIncarnations,
        manifestFailure: manifestFailure,
        restart: step,
      );
  final TransferDecision decision;

  /// The T2 read or the T3 step that failed (kept as is; never folded into "not transferred").
  final Object? failure;

  /// The evidence the decision was made from (null when it could not be read;
  /// the decision is TransferUnresolved then). The D246 gateway input.
  final TransferEvidence? evidence;

  /// The recorded incarnation of every complete quarantine manifest
  /// (`transferManifestIncarnations` wire values), read next to the decision
  /// and never re-read later. Only filled when the evidence names a complete
  /// quarantine; a transport failure lands in [manifestFailure] and the
  /// community side stays open (legacy-adoption input only, not a T2/T3 fault).
  final List<Object?> manifestIncarnations;

  /// The manifest read itself failed: D246 cannot compare, with this cause.
  final Object? manifestFailure;

  /// False while a transfer quarantine could not finish: the community side stays closed this session.
  bool get communityAllowed => failure == null;

  /// A changed input before any publication or move invalidates the evidence.
  /// Foreground startup can read it again under the fence.
  bool get canReobserveAtStartup =>
      restart is RestartStepNone &&
      evidence == null &&
      _isChangedFamily(failure);
}

bool _isChangedFamily(Object? failure) =>
    failure is PlatformException &&
    failure.code == 'RECOVERY_SOURCE' &&
    failure.details == 'changedFamily';

PlatformException _changedFamily() =>
    PlatformException(code: 'RECOVERY_SOURCE', details: 'changedFamily');

class TransferIntakeRunner {
  TransferIntakeRunner({
    MethodChannel? channel,
    FlutterSecureStorage? secure,
    CommunityAuthConfig? authConfig,
    String Function()? newId,
    bool? android,
    SharingRestartRequestStore? restartRequests,
    SharingRestartNative? restartNative,
    SharedHistoryRestartChannel? sharedHistory,
    Future<SharedUploadObligations> Function(String?)? readSharedUpload,
    Future<String?> Function()? readPersonalMember,
    Future<T> Function<T>(Future<T> Function())? sharedHistoryWriterFence,
    Future<TransferRead> Function()? readPersonalChange,
    Future<String> Function()? communityKey,
    Future<InstallationIdentityRead> Function()? installationIdentity,
    Future<CreationRecordRead> Function()? creationRecord,
    void Function()? onWorkerWait,
  }) : _channel =
           channel ??
           const MethodChannel('com.fentanest.app_file_storage/files'),
       _secure =
           secure ??
           const FlutterSecureStorage(
             aOptions: appSecureStorageOptions,
             iOptions: appIosSecureStorageOptions,
           ),
       _authConfig = authConfig,
       _android = android ?? Platform.isAndroid,
       _restartRequests = restartRequests ?? SharingRestartRequestStore(),
       _restartNative =
           restartNative ?? ChannelSharingRestartNative(channel: channel),
       _sharedHistory =
           sharedHistory ?? SharedHistoryRestartChannel(channel: channel),
       _readSharedUpload = readSharedUpload,
       _readPersonalMember =
           readPersonalMember ?? readPersonalKakaoMemberForRestart,
       _sharedHistoryWriterFence =
           sharedHistoryWriterFence ?? _withSharedHistoryWriterFence,
       _readPersonalChange =
           readPersonalChange ?? inspectTransferPersonalChange,
       _communityKey = communityKey ?? _defaultCommunityKey,
       _installationIdentity =
           installationIdentity ?? InstallationIdentityPort.inspectExisting,
       _creationRecord = creationRecord ?? _defaultCreationRecord,
       _onWorkerWait = onWorkerWait;

  final MethodChannel _channel;
  final FlutterSecureStorage _secure;
  final CommunityAuthConfig? _authConfig;
  final bool _android;
  final SharingRestartRequestStore _restartRequests;
  final SharingRestartNative _restartNative;
  final SharedHistoryRestartChannel _sharedHistory;
  final Future<SharedUploadObligations> Function(String?)? _readSharedUpload;
  final Future<String?> Function() _readPersonalMember;
  final Future<T> Function<T>(Future<T> Function()) _sharedHistoryWriterFence;
  final Future<TransferRead> Function() _readPersonalChange;
  final Future<String> Function() _communityKey;
  final Future<InstallationIdentityRead> Function() _installationIdentity;
  final Future<CreationRecordRead> Function() _creationRecord;
  final void Function()? _onWorkerWait;

  static Future<CreationRecordRead> _defaultCreationRecord() async =>
      creationRecordRead(await _communityPath());

  Future<TransferEvidence?> _evidenceFrom(
    Object? wire,
    TransferRead keys,
  ) async {
    final parsed = TransferEvidence.fromWire(
      wire,
      expectedSharedFiles: transferSharedFiles,
      sharedPrefsKeys: keys,
    );
    return parsed?.withOwnerFacts(
      cRowMismatch: await cRowMismatchFrom(
        parsed.creationReceipt,
        installation: _installationIdentity,
        creationRecord: _creationRecord,
      ),
      personalAccountChange: await _readPersonalChange(),
    );
  }

  static Future<String> _communityPath() async =>
      p.join(await getDatabasesPath(), communityStoreFileName);

  static Future<String> _defaultCommunityKey() async =>
      CreationScopeRecord.keyFor(
        await CreationScopeRecord.canonicalize(await _communityPath()),
      );

  static bool _matches(String key, List<(String, bool)> catalog) =>
      catalog.any((e) => e.$2 ? key.startsWith(e.$1) : key == e.$1);

  /// Fail-closed: the process fence (every engine's community open) is set BEFORE T2 and released only when the
  /// decision completed normally; any failure leaves it set.
  Future<TransferIntakeOutcome> run() async {
    if (!_android) {
      // CREATION-SCOPE §6 (F9): the iOS transfer boundary is not established; nothing is decided or moved.
      return const TransferIntakeOutcome(
        TransferUnresolved('ios_transfer_boundary_not_established'),
      );
    }
    final failures = <TransferFailure>{};
    final outcome = await _runAndroid(failures);
    final evidence = outcome.evidence;
    if (evidence != null) {
      if (evidence.nativeControlFamily == TransferRead.unreadable) {
        failures.add(TransferFailure.controlFamily);
      }
      if (evidence.attestationSequence == TransferRead.unreadable) {
        failures.add(TransferFailure.sequence);
      }
      if (evidence.nativeWorkState == TransferRead.unreadable) {
        failures.add(TransferFailure.workDb);
      }
      if (evidence.ownerCreationRecord == TransferRead.unreadable) {
        failures.add(TransferFailure.ownerCreation);
      }
      if (evidence.ledger == TransferLedger.unreadable) {
        failures.add(TransferFailure.ledger);
      }
      if (evidence.cRowMismatch == TransferRead.unreadable) {
        failures.add(TransferFailure.cRow);
      }
      if (evidence.sharedFiles.containsValue(TransferRead.unreadable)) {
        failures.add(TransferFailure.sharedFiles);
      }
      if (evidence.sharedPrefsKeys == TransferRead.unreadable) {
        failures.add(TransferFailure.sharedPrefs);
      }
    }
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.bootstrap,
      outcome.failure == null
          ? RuntimeDiagStage.observed
          : RuntimeDiagStage.error,
      code: outcome.failure != null
          ? 'legacy_transfer_intake_failed'
          : switch (outcome.decision) {
              TransferUnresolved() => 'legacy_transfer_unresolved',
              TransferResume() => 'legacy_transfer_resume',
              NotTransferred() => 'legacy_transfer_not_transferred',
              TransferredIn() => 'legacy_transfer_intake_failed',
            },
      phase: evidence?.ledger.name ?? 'ledger_not_read',
      failureMask: failures.isEmpty
          ? null
          : failures.fold<int>(0, (mask, failure) => mask | failure.bit),
    );
    return outcome;
  }

  Future<TransferIntakeOutcome> _runAndroid(
    Set<TransferFailure> failures,
  ) async {
    try {
      await _acquireCommunityFence();
    } catch (error) {
      failures.add(TransferFailure.fenceAcquire);
      return TransferIntakeOutcome(
        const TransferUnresolved('community fence unavailable'),
        failure: error,
      );
    }
    // D274 §2.3: the user-confirmed restart runs inside the fence, BEFORE T2/T3 of this start.
    final restart = await _restartStep();
    if (restart case RestartStepFailed(:final failure)) {
      return TransferIntakeOutcome(
        const TransferUnresolved('sharing restart step failed'),
        failure: failure,
        restart: restart,
      );
    }
    final outcome = (await _decideAndQuarantine(
      failures,
    ))._withRestart(restart);
    if (!outcome.communityAllowed) return outcome;
    try {
      await _transfer(TransferChannel.releaseCommunityFence, {
        'allowSharedWork': outcome.decision is! TransferUnresolved,
      });
    } catch (error) {
      failures.add(TransferFailure.fenceRelease);
      if (outcome.decision is NotTransferred && _isChangedFamily(error)) {
        return TransferIntakeOutcome(
          const TransferUnresolved('transfer evidence changed before opening'),
          failure: error,
          restart: restart,
        );
      }
      return TransferIntakeOutcome(
        outcome.decision,
        failure: error,
        evidence: outcome.evidence,
        manifestIncarnations: outcome.manifestIncarnations,
        manifestFailure: outcome.manifestFailure,
        restart: restart,
      );
    }
    return outcome;
  }

  Future<void> _acquireCommunityFence() async {
    while (true) {
      final disposition = await _transfer(TransferChannel.fenceCommunity);
      if (disposition == null) return;
      if (disposition is! Map || disposition['ticket'] is! String) {
        throw const FormatException('transfer_fence_reply');
      }
      final ticket = disposition['ticket'] as String;
      _onWorkerWait?.call();
      while (true) {
        final wake = await _transfer(TransferChannel.awaitCommunityFence, {
          'ticket': ticket,
        });
        if (wake == 'ready') break;
        if (wake != 'reclaim') throw StateError('transfer_fence_unavailable');
        await OrphanDbRecovery.reclaimAtEngineStart();
      }
    }
  }

  Future<TransferEvidence> _readEvidence(SharedPreferences prefs) async {
    final keys = await readSharedPrefsEvidence(prefs);
    final evidence = await _evidenceFrom(
      await _transfer(TransferChannel.evidence, {
        'sharedFiles': transferSharedFiles,
      }),
      keys,
    );
    if (evidence == null) throw const FormatException('transferEvidence');
    return evidence;
  }

  static Future<TransferRead> readSharedPrefsEvidence(SharedPreferences prefs) async {
    await prefs.reload();
    return prefs.getKeys().any((key) => _matches(key, transferSharedPrefsKeys))
        ? TransferRead.present
        : TransferRead.absent;
  }

  /// D274 §2.3 ①~⑥ (v4.3 F-1: claim BEFORE the re-judgment). Nothing moves unless the re-judgment applies.
  /// A failure leaves the record `requested` (or the manifest open) for the next start; never swallowed.
  Future<SharingRestartStep> _restartStep() async {
    final read = await _restartRequests.read();
    final SharingRestartRecord record;
    switch (read) {
      case RestartRequestAbsent():
        return const RestartStepNone();
      case RestartRequestUnreadable(:final reason):
        return RestartStepFailed(
          SharingRestartStepFailure(
            SharingRestartStepFailure.requestUnreadable,
            reason,
          ),
        );
      case RestartRequestPresent(record: final r):
        if (r.state != SharingRestartRequestState.requested) {
          return const RestartStepNone();
        }
        record = r;
    }
    if (record.isSharedHistory) return _restartSharedHistory(record);
    try {
      await _restartNative.claim();
    } on RestartClaimRefused catch (e) {
      return _failedAgain(
        record,
        SharingRestartStepFailure(SharingRestartStepFailure.claimRefused, e),
      );
    } catch (e) {
      return _failedAgain(
        record,
        SharingRestartStepFailure(SharingRestartStepFailure.stepFailed, e),
      );
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final evidence = await _readEvidence(prefs);
      final id = record.restartId;
      // This restart's own manifest: continue it (no re-judgment once bytes may have moved).
      if (evidence.userRestartId == id) {
        if (evidence.userRestart == TransferQuarantineState.inProgress) {
          if (evidence.quarantinePhase == 'moving') {
            await _moveRecordReset(prefs, id);
          } else {
            await _resetKeys(prefs);
            await _complete(id);
          }
        }
        await _restartRequests.write(record.applied());
        return const RestartStepApplied();
      }
      final decision = decideTransfer(evidence);
      final apply = judgeRestartApply(
        requestedVerdict: record.eligibility!,
        requestedSourceReason: record.sourceReason,
        native: await _restartNative.eligibility(),
        facts: restartFactsAtStart(
          android: _android,
          evidence: evidence,
          decision: decision,
          personalChange: evidence.personalAccountChange,
          communityFileKey: 'databases/$communityStoreFileName',
        ),
      );
      switch (apply) {
        case RestartApply():
          await _restartNative.begin(
            id: id,
            communityKey: await _communityKey(),
            sharedFiles: transferSharedFiles,
          );
          await _moveRecordReset(prefs, id);
          await _restartRequests.write(record.applied());
          return const RestartStepApplied();
        case RestartNowHealthy():
          await _restartRequests.write(
            record.notApplied(SharingRestartOutcome.nowHealthy),
          );
          return const RestartStepNotApplied(null);
        case RestartNotApplied(:final reason):
          await _restartRequests.write(record.notApplied(reason.wire));
          return RestartStepNotApplied(reason);
      }
    } catch (e) {
      return _failedAgain(
        record,
        SharingRestartStepFailure(SharingRestartStepFailure.stepFailed, e),
      );
    }
  }

  Future<SharingRestartStep> _restartSharedHistory(
    SharingRestartRecord record,
  ) async {
    try {
      return await _sharedHistoryWriterFence(() async {
        try {
          await _restartNative.claim();
          return await _applySharedHistoryRestart(record);
        } catch (error) {
          final failure = SharingRestartStepFailure(
            error is RestartClaimRefused
                ? SharingRestartStepFailure.claimRefused
                : SharingRestartStepFailure.stepFailed,
            error is RestartClaimRefused ? error : 'shared_history_restart',
          );
          try {
            final next = record.failedStart();
            await _sharedHistory.update(next);
            return RestartStepFailed(failure, failedStarts: next.failedStarts);
          } catch (_) {
            return RestartStepFailed(failure);
          }
        }
      });
    } catch (_) {
      return const RestartStepFailed(
        SharingRestartStepFailure(
          SharingRestartStepFailure.stepFailed,
          'shared_history_writer_unavailable',
        ),
      );
    }
  }

  @visibleForTesting
  static Future<T> withSharedHistoryWriterFenceForTest<T>(
    Future<T> Function() body,
  ) => _withSharedHistoryWriterFence(body);

  static Future<T> _withSharedHistoryWriterFence<T>(
    Future<T> Function() body,
  ) async {
    var entered = false;
    Future<T> attempt() => AuthSessionWriterLatch().run(() async {
      final personalPath = await LocalDbService.getDbPath();
      return LocalDbService.withStorageExchange(personalPath, () async {
        final target = await CreationScopeRecord.canonicalize(
          await _communityPath(),
        );
        // The framework can spell its trusted no-backup root through an alias.
        // Resolve that root only. OWNER still verifies all names below it.
        final root = Directory(await CreationScopeRoots.resolve());
        final canonicalRoot = await root.parent.resolveSymbolicLinks();
        final slot = await CreationScopeRecord.fileFor(
          target,
          scopeRoot: p.join(canonicalRoot, p.basename(root.path)),
        );
        await PrivateFiles.ensureDirectory(slot.parent);
        final hold = await PrivateFiles.holdExclusiveLock(
          creationScopeLockFile(slot),
        );
        try {
          entered = true;
          return await body();
        } finally {
          await hold.release();
        }
      }, waitForDrain: true);
    });

    if (LocalDbService.openingInProgress) {
      await LocalDbService.waitForPendingOpen();
    }
    try {
      return await attempt();
    } on DatabaseStorageBusy catch (error) {
      if (!entered &&
          error.detail?['reason'] == LocalDbService.pendingOpenBusyReason) {
        await LocalDbService.waitForPendingOpen();
        try {
          return await attempt();
        } on DatabaseStorageBusy catch (retryError) {
          RuntimeDiagnostics.localDb(
            'shared_history_writer_fence',
            retryError,
          );
          rethrow;
        }
      }
      RuntimeDiagnostics.localDb('shared_history_writer_fence', error);
      rethrow;
    }
  }

  Future<SharingRestartStep> _applySharedHistoryRestart(
    SharingRestartRecord record,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final evidence = await _readEvidence(prefs);
    final id = record.restartId;
    if (evidence.userRestartId == id) {
      switch (await _sharedHistory.resume(id)) {
        case SharedHistoryManifestState.moving:
          await _moveRecordReset(prefs, id);
        case SharedHistoryManifestState.keysRecorded:
          await _resetKeys(prefs);
          await _complete(id);
        case SharedHistoryManifestState.complete:
          break;
      }
      await _sharedHistory.update(record.applied());
      return const RestartStepApplied();
    }
    Future<SharingRestartStep> refuse(
      String wire,
      SharingRestartRefusal reason,
    ) async {
      await _sharedHistory.update(record.notApplied(wire));
      return RestartStepNotApplied(reason);
    }

    Future<SharingRestartStep> outstanding() => refuse(
      SharedHistoryRestartRefusal.outstanding.wire,
      SharingRestartRefusal.sourceReasonChanged,
    );

    final decision = decideTransfer(evidence);
    final facts = restartFactsAtStart(
      android: _android,
      evidence: evidence,
      decision: decision,
      personalChange: evidence.personalAccountChange,
      communityFileKey: 'databases/$communityStoreFileName',
    );
    if (decision is TransferUnresolved ||
        sharedHistoryTransferReadFailed(evidence) ||
        facts.officialScopePending == TransferRead.unreadable ||
        facts.deletionPending == TransferRead.unreadable) {
      throw const FormatException('shared_history_transfer_unreadable');
    }
    if (sharedHistoryRestartBlock(facts) case final reason?) {
      if (reason == SharingRestartRefusal.sharedStoreUnreadable) {
        throw const FormatException('shared_history_store_unreadable');
      }
      return refuse(reason.wire, reason);
    }
    return _sharedHistory.withCapture((read) async {
      if (read is SharedHistoryUnknown) {
        throw const FormatException('shared_history_source_unreadable');
      }
      if (read is SharedHistoryOutstanding) return outstanding();
      if (read case SharedHistoryNotApplicable(
        original: NativeEligibilityNotEligible(
          reason: SharingRestartRefusal.healthy,
        ),
      )) {
        await _sharedHistory.update(
          record.notApplied(SharingRestartOutcome.nowHealthy),
        );
        return const RestartStepNotApplied(null);
      }
      Future<SharingRestartStep> changed() => refuse(
        SharedHistoryRestartRefusal.sourceChanged.wire,
        SharingRestartRefusal.sourceReasonChanged,
      );
      if (read is! SharedHistoryCapture || read.sourceRef != record.sourceRef) {
        return changed();
      }
      final isUnboundFresh =
          read.kind == SharedHistoryEvidenceKind.unboundFresh;
      if (record.isUnboundLegacy != isUnboundFresh) {
        return changed();
      }
      if (record.isUnboundLegacy) {
        final snapshotPath = read.snapshotPath;
        if (snapshotPath == null) {
          return changed();
        }
        final verdict = await classifyUnboundLegacyUnadoptable(
          snapshotPath: snapshotPath,
          secure: _secure,
          prefs: prefs,
          authConfig: _authConfig,
          readPersonalMember: _readPersonalMember,
        );
        if (verdict is UnboundLegacyUnknown) {
          throw const FormatException('shared_history_unbound_unreadable');
        }
        if (verdict is! UnboundLegacyPermanent ||
            verdict.reason != record.unboundSourceReason) {
          return changed();
        }
      }
      final override = _readSharedUpload;
      final (
        obligations: activity,
        unlinkNoticePending: unlinkNoticePending,
      ) = override == null
          ? await readSharedHistoryRestartEvidence(
              read.snapshotPath,
              _secure,
              captureRetryPath: read.captureRetryPath,
              prefs: prefs,
            )
          : (
              obligations: await override(read.snapshotPath),
              unlinkNoticePending: false,
            );
      if (unlinkNoticePending) {
        const reason = SharingRestartRefusal.kakaoUnlinked;
        return refuse(reason.wire, reason);
      }
      switch (activity) {
        case SharedUploadObligations.unknown:
          throw const FormatException('shared_history_obligations_unreadable');
        case SharedUploadObligations.outstanding:
          return outstanding();
        case SharedUploadObligations.idle:
          switch (await _sharedHistory.begin(id, read)) {
            case SharedHistoryBegin.sourceChanged:
              return changed();
            case SharedHistoryBegin.outstanding:
              return outstanding();
            case SharedHistoryBegin.started:
              break;
          }
          await _moveRecordReset(prefs, id);
          await _sharedHistory.update(record.applied());
          return const RestartStepApplied();
      }
    });
  }

  /// R2 수리 1회차: the step did not finish again. The record stays `requested` (the next start retries) and
  /// counts it, so the screen stops promising "reopen" from the second time on. A failed count write is not
  /// swallowed: the step reports no count (the screen then shows the "확인하지 못해" text).
  Future<RestartStepFailed> _failedAgain(
    SharingRestartRecord record,
    SharingRestartStepFailure failure,
  ) async {
    final next = record.failedStart();
    try {
      await _restartRequests.write(next);
    } catch (_) {
      return RestartStepFailed(failure);
    }
    return RestartStepFailed(failure, failedStarts: next.failedStarts);
  }

  Future<TransferIntakeOutcome> _decideAndQuarantine(
    Set<TransferFailure> failures,
  ) async {
    final SharedPreferences prefs;
    final TransferRead keysRead;
    final Map<String, Object?> prefsValues;
    try {
      prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      prefsValues = _sharedPrefsValues(prefs);
      keysRead = prefsValues.isEmpty ? TransferRead.absent : TransferRead.present;
    } catch (error) {
      failures.add(TransferFailure.sharedPrefs);
      return TransferIntakeOutcome(
        const TransferUnresolved('shared prefs keys read failed'),
        failure: error,
      );
    }
    final TransferEvidence? evidence;
    try {
      evidence = await _evidenceFrom(
        await _transfer(TransferChannel.evidence, {
          'sharedFiles': transferSharedFiles,
        }),
        keysRead,
      );
    } catch (error) {
      failures.add(switch (error) {
        PlatformException(code: 'RECOVERY_SOURCE', details: 'unsafePath') =>
          TransferFailure.unsafePath,
        PlatformException(code: 'RECOVERY_SOURCE', details: 'changedFamily') =>
          TransferFailure.changedFamily,
        _ => TransferFailure.evidenceCall,
      });
      return TransferIntakeOutcome(
        const TransferUnresolved('transfer evidence read failed'),
        failure: error,
      );
    }
    if (evidence == null) {
      failures.add(TransferFailure.wireShape);
      return TransferIntakeOutcome(
        const TransferUnresolved('transfer evidence malformed'),
        failure: const FormatException('transferEvidence'),
      );
    }
    final decision = decideTransfer(evidence);
    // D246 lineage input, read next to the decision (never re-read later):
    // every complete manifest's recorded incarnation. A failed read is kept
    // as a failure for the gateway (D246 rejects without it); it never
    // closes the community side and never becomes Absent.
    List<Object?> manifests = const [];
    Object? manifestFailure;
    if (evidence.quarantine == TransferQuarantineState.complete) {
      try {
        final raw = await _transfer(TransferChannel.manifestIncarnations);
        if (raw is! List) throw StateError('transfer_manifest_incarnations');
        manifests = List<Object?>.from(raw);
      } catch (error) {
        failures.add(TransferFailure.manifestRead);
        manifestFailure = error;
      }
    }
    var mutationStarted = false;
    void markMutationStarted() => mutationStarted = true;
    try {
      switch (decision) {
        case TransferResume(:final quarantineId):
          if (evidence.quarantinePhase == 'moving') {
            final prefsStamp = jsonEncode(prefsValues);
            await _requireSharedPrefsStamp(prefs, prefsStamp);
            await _moveRecordReset(
              prefs,
              quarantineId,
              expectedPrefs: prefsStamp,
              onMoved: markMutationStarted,
            );
          } else {
            // Raw values already recorded: only the key reset (idempotent) and completion are left.
            await _requireSharedPrefsEvidence(prefs, keysRead);
            markMutationStarted();
            await _resetKeys(prefs);
            await _complete(quarantineId);
          }
          await _requireSharedPrefsEvidence(prefs, TransferRead.absent);
        case NotTransferred():
          // The decision uses presence only and never archives these values.
          await _requireSharedPrefsEvidence(prefs, keysRead);
        case TransferUnresolved():
          break;
        case TransferredIn():
          // Issue 151: new T2/T3 quarantine initiation is disabled (never call transferQuarantineBegin).
          throw StateError('transfer_quarantine_begin_disabled');
      }
    } catch (error) {
      if (!mutationStarted && _isChangedFamily(error)) {
        failures.add(TransferFailure.changedFamily);
        return TransferIntakeOutcome(
          const TransferUnresolved('transfer evidence changed before mutation'),
          failure: error,
        );
      }
      failures.add(TransferFailure.quarantineAction);
      return TransferIntakeOutcome(
        decision,
        failure: error,
        evidence: evidence,
        manifestIncarnations: manifests,
        manifestFailure: manifestFailure,
      );
    }
    return TransferIntakeOutcome(
      decision,
      evidence: evidence,
      manifestIncarnations: manifests,
      manifestFailure: manifestFailure,
    );
  }

  static Map<String, Object?> _sharedPrefsValues(SharedPreferences prefs) => {
    for (final key in prefs.getKeys().toList()..sort())
      if (_matches(key, transferSharedPrefsKeys)) key: prefs.get(key),
  };

  static Future<void> _requireSharedPrefsEvidence(
    SharedPreferences prefs,
    TransferRead expected,
  ) async {
    if (await readSharedPrefsEvidence(prefs) != expected) {
      throw _changedFamily();
    }
  }

  static Future<void> _requireSharedPrefsStamp(
    SharedPreferences prefs,
    String expected,
  ) async {
    await prefs.reload();
    if (jsonEncode(_sharedPrefsValues(prefs)) != expected) {
      throw _changedFamily();
    }
  }

  Future<void> _moveRecordReset(
    SharedPreferences prefs,
    String id, {
    String? expectedPrefs,
    void Function()? onMoved,
  }) async {
    await _transfer(TransferChannel.quarantineMove, {'id': id});
    onMoved?.call();
    if (expectedPrefs != null) {
      await _requireSharedPrefsStamp(prefs, expectedPrefs);
    }
    final raw = await _rawKeys(prefs, id);
    if (expectedPrefs != null) {
      await _requireSharedPrefsStamp(prefs, expectedPrefs);
    }
    await _transfer(TransferChannel.quarantineRecordKeys, {
      'id': id,
      'keys': Uint8List.fromList(utf8.encode(jsonEncode(raw))),
    });
    await _resetKeys(prefs);
    await _complete(id);
  }

  /// Every transfer call goes through the one argument table shared with the native side (S20 device defect: a
  /// call without arguments used to fail inside the plugin).
  Future<Object?> _transfer(
    String method, [
    Map<String, Object?> values = const {},
  ]) => _channel.invokeMethod<Object?>(
    method,
    TransferChannel.arguments(method, values),
  );

  Future<void> _complete(String id) =>
      _transfer(TransferChannel.quarantineComplete, {'id': id});

  /// Secure raw values are kept INSIDE the Keystore-protected secure storage under this quarantine namespace
  /// (review F6 P3-3: no secret is ever written as plaintext to disk). The prefix matches no catalog key, so the
  /// shared-key reset never removes these copies.
  static String secureQuarantineKey(String id, String key) =>
      'sr_transfer_quarantine_v1:$id:$key';

  /// T-c: the raw values of the shared catalog keys (never logged). Prefs values (already plaintext app files) go
  /// into the no-backup quarantine record; secure values are copied within secure storage and the record keeps
  /// only their names and where they were kept. A secure read failure propagates (T3 stays open, resumes).
  Future<Map<String, Object?>> _rawKeys(
    SharedPreferences prefs,
    String id,
  ) async {
    final prefsValues = <String, Object?>{};
    for (final k in prefs.getKeys().toList()..sort()) {
      if (!_matches(k, transferSharedPrefsKeys)) continue;
      final v = prefs.get(k);
      prefsValues[k] = {
        'type': switch (v) {
          String() => 'string',
          bool() => 'bool',
          int() => 'int',
          double() => 'double',
          List() => 'stringList',
          _ => throw StateError('shared_prefs_value_type'),
        },
        'value': v,
      };
    }
    final secureAll = await _secure.readAll();
    final secureKept = <String, Object?>{};
    for (final e
        in (secureAll.entries.toList()
          ..sort((a, b) => a.key.compareTo(b.key)))) {
      if (!_matches(e.key, transferSharedSecureKeys)) continue;
      final kept = secureQuarantineKey(id, e.key);
      await _secure.write(key: kept, value: e.value);
      if (await _secure.read(key: kept) != e.value) {
        throw StateError('secure_quarantine_copy_unconfirmed');
      }
      secureKept[e.key] = {'keptIn': 'secureStorage', 'key': kept};
    }
    return {'formatVersion': 2, 'prefs': prefsValues, 'secure': secureKept};
  }

  /// Removes ONLY the shared catalog keys; personal keys stay exactly as transferred (D245).
  Future<void> _resetKeys(SharedPreferences prefs) async {
    for (final k in prefs.getKeys().toList()) {
      if (_matches(k, transferSharedPrefsKeys) && !await prefs.remove(k)) {
        throw StateError('shared_prefs_reset_failed');
      }
    }
    for (final k in (await _secure.readAll()).keys.toList()) {
      if (_matches(k, transferSharedSecureKeys)) await _secure.delete(key: k);
    }
  }
}
