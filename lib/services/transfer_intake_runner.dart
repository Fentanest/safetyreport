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
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show getDatabasesPath;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community/campaign/control/control_v2_transport.dart'
    show controlV2NewNonce;
import '../community/community_store.dart' show communityStoreFileName;
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/installation_identity_port.dart';
import 'app_storage_scope.dart';
import 'control_bootstrap_inspection.dart';
import 'transfer_family.g.dart';
import 'transfer_intake.dart';
import 'transfer_owner_facts.dart';

class TransferIntakeOutcome {
  const TransferIntakeOutcome(
    this.decision, {
    this.failure,
    this.evidence,
    this.manifestIncarnations = const [],
    this.manifestFailure,
  });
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
       _android = android ?? Platform.isAndroid;

  final MethodChannel _channel;
  final FlutterSecureStorage _secure;
  final String Function() _newId;
  final bool _android;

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
              TransferredIn() => 'legacy_transferred',
              TransferUnresolved() => 'legacy_transfer_unresolved',
              TransferResume() => 'legacy_transfer_resume',
              NotTransferred() => 'legacy_transfer_not_transferred',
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
      await _transfer(TransferChannel.fenceCommunity);
    } catch (error) {
      failures.add(TransferFailure.fenceAcquire);
      return TransferIntakeOutcome(
        const TransferUnresolved('community fence unavailable'),
        failure: error,
      );
    }
    final outcome = await _decideAndQuarantine(failures);
    if (!outcome.communityAllowed) return outcome;
    try {
      await _transfer(TransferChannel.releaseCommunityFence);
    } catch (error) {
      failures.add(TransferFailure.fenceRelease);
      return TransferIntakeOutcome(
        outcome.decision,
        failure: error,
        evidence: outcome.evidence,
        manifestIncarnations: outcome.manifestIncarnations,
        manifestFailure: outcome.manifestFailure,
      );
    }
    return outcome;
  }

  Future<TransferIntakeOutcome> _decideAndQuarantine(
    Set<TransferFailure> failures,
  ) async {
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
      failures.add(TransferFailure.sharedPrefs);
      return TransferIntakeOutcome(
        const TransferUnresolved('shared prefs keys read failed'),
        failure: error,
      );
    }
    final TransferEvidence? evidence;
    try {
      final parsed = TransferEvidence.fromWire(
        await _transfer(TransferChannel.evidence, {
          'sharedFiles': transferSharedFiles,
        }),
        expectedSharedFiles: transferSharedFiles,
        sharedPrefsKeys: keysRead,
      );
      evidence = parsed?.withOwnerFacts(
        cRowMismatch: await cRowMismatchFrom(
          parsed.creationReceipt,
          installation: InstallationIdentityPort.inspectExisting,
          creationRecord: () async => creationRecordRead(
            p.join(await getDatabasesPath(), communityStoreFileName),
          ),
        ),
        personalAccountChange: await inspectTransferPersonalChange(),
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
