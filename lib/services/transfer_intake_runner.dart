// optlink-4.9.1 CREATION-SCOPE §6 F6 (D245/D247/D248): the startup step that decides T2 and runs T3.
//
// Runs in main() after the secure-storage readiness check and BEFORE any shared consumer (community task
// registration, community store open, auth/product bootstrap). T2 is the pure decision in transfer_intake.dart
// over native strict reads; T3 moves the shared family byte-for-byte into the no-backup quarantine (native,
// manifest first), records the raw values of the shared catalog prefs/secure keys there, resets those keys and
// marks the quarantine complete. Personal data/keys are never touched (D245). Nothing is deleted except the
// shared keys after their raw values were durably recorded; nothing quarantined is ever read back as input.
// A failure is never swallowed: it is returned so main keeps the community side closed for this session, and
// the next start resumes the SAME quarantine (never a second genesis).
import 'package:app_file_storage/app_file_storage.dart' show TransferChannel;
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community/campaign/control/control_v2_transport.dart'
    show controlV2NewNonce;
import '../community/community_store.dart' show communityStoreFileName;
import '../community/creation_scope_record.dart';
import '../community/installation_identity_port.dart';
import '../community/sharing_restart_state.dart';
import 'app_storage_scope.dart';
import 'control_bootstrap_inspection.dart';
import 'sharing_restart_facts.dart';
import 'sharing_restart_judge.dart';
import 'sharing_restart_native.dart';
import 'sharing_restart_request.dart';
import 'transfer_family.g.dart';
import 'transfer_intake.dart';
import 'transfer_owner_facts.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show getDatabasesPath;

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
}

class TransferIntakeRunner {
  TransferIntakeRunner({
    MethodChannel? channel,
    FlutterSecureStorage? secure,
    String Function()? newId,
    bool? android,
    SharingRestartRequestStore? restartRequests,
    SharingRestartNative? restartNative,
    Future<TransferRead> Function()? readPersonalChange,
    Future<String> Function()? communityKey,
    Future<InstallationIdentityRead> Function()? installationIdentity,
    Future<CreationRecordRead> Function()? creationRecord,
  }) : _channel =
           channel ??
           const MethodChannel('com.fentanest.app_file_storage/files'),
       _secure =
           secure ??
           const FlutterSecureStorage(
             aOptions: appSecureStorageOptions,
             iOptions: appIosSecureStorageOptions,
           ),
       _newId = newId ?? controlV2NewNonce,
       _android = android ?? Platform.isAndroid,
       _restartRequests = restartRequests ?? SharingRestartRequestStore(),
       _restartNative =
           restartNative ?? ChannelSharingRestartNative(channel: channel),
       _readPersonalChange = readPersonalChange ?? _defaultPersonalChange,
       _communityKey = communityKey ?? _defaultCommunityKey,
       _installationIdentity =
           installationIdentity ?? InstallationIdentityPort.inspectExisting,
       _creationRecord = creationRecord ?? _defaultCreationRecord;

  final MethodChannel _channel;
  final FlutterSecureStorage _secure;
  final String Function() _newId;
  final bool _android;
  final SharingRestartRequestStore _restartRequests;
  final SharingRestartNative _restartNative;
  final Future<TransferRead> Function() _readPersonalChange;
  final Future<String> Function() _communityKey;
  final Future<InstallationIdentityRead> Function() _installationIdentity;
  final Future<CreationRecordRead> Function() _creationRecord;

  static Future<CreationRecordRead> _defaultCreationRecord() async =>
      creationRecordRead(await _communityPath());

  /// D274 O3: the reply plus the C row Dart computes from the receipt rows (contract E9-2; the T4 rows are not
  /// evidence: the restart step reads them, design §8). Null = malformed reply (the caller treats it as unreadable).
  Future<TransferEvidence?> _evidenceFrom(
    Object? wire,
    TransferRead keys,
  ) async => TransferEvidence.fromWire(
    wire,
    expectedSharedFiles: transferSharedFiles,
    sharedPrefsKeys: keys,
    cRowMismatch: await cRowMismatchFrom(
      TransferEvidence.communityRowsOf(wire),
      installation: _installationIdentity,
      creationRecord: _creationRecord,
    ),
  );

  static Future<String> _communityPath() async =>
      p.join(await getDatabasesPath(), communityStoreFileName);

  /// The personal account-change facts from their Dart source (design §8: the 정본 for the restart). The
  /// community items of the inspection are unreadable under the fence and are not used here.
  static Future<TransferRead> _defaultPersonalChange() async {
    try {
      return personalChangeFrom(
        await inspectControlBootstrapSources(
          communityPath: await _communityPath(),
        ),
      );
    } catch (_) {
      return TransferRead.unreadable;
    }
  }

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
    try {
      await _transfer(TransferChannel.fenceCommunity);
    } catch (error) {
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
    final outcome = (await _decideAndQuarantine())._withRestart(restart);
    if (!outcome.communityAllowed) return outcome;
    try {
      await _transfer(TransferChannel.releaseCommunityFence);
    } catch (error) {
      return TransferIntakeOutcome(
        outcome.decision,
        failure: error,
        restart: restart,
      );
    }
    return outcome;
  }

  Future<TransferEvidence> _readEvidence(SharedPreferences prefs) async {
    await prefs.reload();
    final keys =
        prefs.getKeys().any((k) => _matches(k, transferSharedPrefsKeys))
        ? TransferRead.present
        : TransferRead.absent;
    final evidence = await _evidenceFrom(
      await _transfer(TransferChannel.evidence, {
        'sharedFiles': transferSharedFiles,
      }),
      keys,
    );
    if (evidence == null) throw const FormatException('transferEvidence');
    return evidence;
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
        requestedVerdict: record.eligibility,
        requestedSourceReason: record.sourceReason,
        native: await _restartNative.eligibility(),
        facts: restartFactsAtStart(
          android: _android,
          evidence: evidence,
          decision: decision,
          personalChange: await _readPersonalChange(),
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

  Future<TransferIntakeOutcome> _decideAndQuarantine() async {
    final SharedPreferences prefs;
    final TransferRead keysRead;
    try {
      prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      keysRead =
          prefs.getKeys().any((k) => _matches(k, transferSharedPrefsKeys))
          ? TransferRead.present
          : TransferRead.absent;
    } catch (error) {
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
      return TransferIntakeOutcome(
        const TransferUnresolved('transfer evidence read failed'),
        failure: error,
      );
    }
    if (evidence == null) {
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
        manifestFailure = error;
      }
    }
    try {
      switch (decision) {
        case TransferredIn(:final route, :final content):
          final id = _newId();
          await _transfer(TransferChannel.quarantineBegin, {
            'id': id,
            'route': route.name,
            'content': content.name,
            'sharedFiles': transferSharedFiles,
          });
          await _moveRecordReset(prefs, id);
        case TransferResume(:final quarantineId):
          if (evidence.quarantinePhase == 'moving') {
            await _moveRecordReset(prefs, quarantineId);
          } else {
            // Raw values already recorded: only the key reset (idempotent) and completion are left.
            await _resetKeys(prefs);
            await _complete(quarantineId);
          }
        case NotTransferred() || TransferUnresolved():
          break;
      }
    } catch (error) {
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

  Future<void> _moveRecordReset(SharedPreferences prefs, String id) async {
    await _transfer(TransferChannel.quarantineMove, {'id': id});
    await _transfer(TransferChannel.quarantineRecordKeys, {
      'id': id,
      'keys': Uint8List.fromList(
        utf8.encode(jsonEncode(await _rawKeys(prefs, id))),
      ),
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
