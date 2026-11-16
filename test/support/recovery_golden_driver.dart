// D221 D2 skeleton (RECOVERY-PLAN v2 §3.2): the android `dart_native` golden driver for the control-only recovery
// cases 46–56. Every action is answered by the actual recovery host processes and real SQLite files; the golden
// `expect` values never enter this driver (ControlV2GoldenDriver contract). An action without a real handler
// throws [ControlV2GoldenNotImplemented] with the reason it cannot run yet — it is never answered with a guessed
// value, and the golden runner counts it as a failure (NOT_IMPLEMENTED), never as PASS.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'control_v2_golden_driver.dart';
import 'fixture_first_bind.dart';
import 'recovery_host_generation.dart';

/// The action has no actual executor yet. [reason] is one of [RecoveryGoldenGap].
final class ControlV2GoldenNotImplemented implements Exception {
  const ControlV2GoldenNotImplemented(this.action, this.reason);
  final String action;
  final RecoveryGoldenGap reason;
  @override
  String toString() => 'NOT_IMPLEMENTED($action: ${reason.name})';
}

/// Why an action cannot run on this tree yet.
enum RecoveryGoldenGap {
  /// Native still refuses sourceVerified(verified_control_only) / has no recovery gate status (K1a/K1b).
  nativeRecoveryPath,

  /// Needs the plan's U2 user decision (case 50 second step: no supported original exchange workflow).
  userDecisionU2,

  /// The FLOW typed states/screens (F1, approved texts D273) are not in this tree.
  flowTypedStates,
}

/// Every action of the android dart_native recovery cases 46–56 and how this driver answers it. The skeleton
/// test checks this table against golden-transitions.json so a contract action cannot silently go missing.
const recoveryGoldenActions = <String, RecoveryGoldenGap?>{
  // null = real handler in this driver.
  'recovery_corrupt_auxiliary_keep_actual_continuity': null,
  'recovery_original_source_verify_and_resume':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_inject_source_fault_matrix': RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_load_actual_auth_pending_preparation':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_run_original_protected_preparation_and_finish':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_check_unsupported_original_pending':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_unknown_native_target_or_unbound_workflow':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_run_supported_original_exchange_source':
      RecoveryGoldenGap.userDecisionU2,
  'recovery_hold_remote_unknown_original_frozen_batch':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_validate_without_sign_or_allocate':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_approve_then_existing_normal_resume':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_original_source_chain_vs_foreign_normal_work':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_run_unselected_personal_entrypoints':
      RecoveryGoldenGap.flowTypedStates,
  'recovery_run_selected_typed_phase_transitions':
      RecoveryGoldenGap.flowTypedStates,
  'recovery_personal_draft_append_during_snapshot_and_final_check':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_change_source_or_drop_lease_before_approval':
      RecoveryGoldenGap.nativeRecoveryPath,
  'recovery_reenter_original_source_current_validation':
      RecoveryGoldenGap.nativeRecoveryPath,
};

/// The bound D generation A writes (a fixture-owned canonical UUID, never a golden value).
const recoveryGoldenDbUuid = '30000000-0000-4000-8000-000000000046';

final class AndroidRecoveryGoldenDriver implements ControlV2GoldenDriver {
  Directory? _directory;

  /// The scenario's persistent native directory (control family lives here).
  Directory get directory => _directory ?? (throw StateError('reset_first'));
  File get controlFile => File('${directory.path}/campaign_control_v1.db');

  @override
  Future<void> reset(Map<String, dynamic> seed) async {
    await dispose();
    _directory = await Directory.systemTemp.createTemp('d221-golden-');
  }

  Future<void> dispose() async {
    final old = _directory;
    _directory = null;
    if (old != null && old.existsSync()) await old.delete(recursive: true);
  }

  @override
  Future<Map<String, Object?>> act(
    String action,
    Map<String, dynamic> args,
  ) async {
    if (!recoveryGoldenActions.containsKey(action)) {
      throw ArgumentError.value(action, 'action', 'not a recovery action');
    }
    final gap = recoveryGoldenActions[action];
    if (gap != null) throw ControlV2GoldenNotImplemented(action, gap);
    return switch (action) {
      'recovery_corrupt_auxiliary_keep_actual_continuity' => _corruptAuxiliary(
        (args['faults'] as List).cast<String>(),
      ),
      _ => throw StateError('handler_missing: $action'),
    };
  }

  /// Case 46 step 1: generation A creates and binds a real ledger through the product bootstrap and exits;
  /// then the auxiliary faults are written into that original family; the reply is MEASURED from the files.
  Future<Map<String, Object?>> _corruptAuxiliary(List<String> faults) async {
    final a = await RecoveryHostGeneration.start(directory);
    try {
      final client = CampaignControlClient(
        a.invoke,
        newRequestId: controlV2NewNonce,
      );
      final result = await AuthControlBootstrap(
        firstBind: FixtureFirstBind(),
        client: client,
        newId: controlV2NewNonce,
        bootstrapDb: () async => recoveryGoldenDbUuid,
      ).run(endCapabilityOnFailure: true);
      if (result.reason != 'BootstrapReady') {
        throw StateError('generation_a_not_bound: ${result.reason}');
      }
    } finally {
      await a.close();
    }
    for (final fault in faults) {
      switch (fault) {
        case 'resource_json_invalid':
          await _withControl(
            (db) =>
                db.insert('barrier', {'id': 'd221-golden', 'body': '{broken'}),
          );
        case 'auxiliary_sqlite_page_corrupt':
          await _corruptRootPage('evaluation_event');
        default:
          throw ArgumentError.value(fault, 'fault', 'unknown golden fault');
      }
    }
    return {'originalContinuityReadable': await _continuityReadable()};
  }

  Future<T> _withControl<T>(Future<T> Function(Database db) body) async {
    final db = await databaseFactoryFfi.openDatabase(
      controlFile.path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      final result = await body(db);
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
      return result;
    } finally {
      await db.close();
    }
  }

  /// Overwrites the b-tree root page of [table] in the checkpointed main file (the control row's page is
  /// another page and stays intact).
  Future<void> _corruptRootPage(String table) async {
    final (root, size) = await _withControl((db) async {
      final r = await db.rawQuery(
        "SELECT rootpage FROM sqlite_master WHERE type='table' AND name=?",
        [table],
      );
      final s = await db.rawQuery('PRAGMA page_size');
      return (r.single['rootpage'] as int, s.single.values.single as int);
    });
    final file = await controlFile.open(mode: FileMode.append);
    try {
      await file.setPosition((root - 1) * size);
      await file.writeFrom(Uint8List(size)..fillRange(0, size, 0xA5));
      await file.flush();
    } finally {
      await file.close();
    }
  }

  /// The original continuity row read directly from the family: exactly one control row `1` whose JSON carries
  /// the bound D generation A wrote.
  Future<bool> _continuityReadable() async {
    try {
      final db = await databaseFactoryFfi.openDatabase(
        controlFile.path,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      try {
        final rows = await db.rawQuery('SELECT id, body FROM control');
        if (rows.length != 1 || rows.single['id'] != '1') return false;
        final body = jsonDecode(rows.single['body'] as String);
        return body is Map && body['boundDbUuid'] == recoveryGoldenDbUuid;
      } finally {
        await db.close();
      }
    } catch (_) {
      return false;
    }
  }
}
