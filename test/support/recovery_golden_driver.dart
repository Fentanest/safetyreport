// D221 D2 skeleton (RECOVERY-PLAN v2 §3.2): the android `dart_native` golden driver for the control-only recovery
// cases 46–56. Every action is answered by the actual recovery host processes and real SQLite files; the golden
// `expect` values never enter this driver (ControlV2GoldenDriver contract). An action without a real handler
// throws [ControlV2GoldenNotImplemented] with the reason it cannot run yet — it is never answered with a guessed
// value, and the golden runner counts it as a failure (NOT_IMPLEMENTED), never as PASS.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/auth/recovery/recovery_source_io_scope.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'control_v2_golden_driver.dart';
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
  'recovery_original_source_verify_and_resume': null,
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

const _installId = '99999999-9999-4999-8999-999999999946';

/// Path-provider root for the account-recovery artifact reader (file.exchange inspection).
final class _SupportPaths extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _SupportPaths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

/// What one product generation observed on the wire (for the measured counts).
final class _Wire {
  final recoveryReplies = <Map<Object?, Object?>>[];
  final probeRefusals = <String>[];
  var normalBeforeApproval = 0;
}

final class AndroidRecoveryGoldenDriver implements ControlV2GoldenDriver {
  Directory? _root;
  PathProviderPlatform? _previousPaths;
  String? _d;
  Map<String, Object?>? _before;

  Directory get root => _root ?? (throw StateError('reset_first'));

  /// The scenario's persistent native directory (control family lives here).
  Directory get directory => Directory('${root.path}/native');
  File get controlFile => File('${directory.path}/campaign_control_v1.db');
  String get _databases => '${root.path}/databases';
  String get communityPath => '$_databases/$communityStoreFileName';
  String get scopeRoot => '${root.path}/creation-scope';

  @override
  Future<void> reset(Map<String, dynamic> seed) async {
    await dispose();
    final r = _root = await Directory.systemTemp.createTemp('d221-golden-');
    for (final d in ['native', 'databases', 'creation-scope', 'support']) {
      await Directory('${r.path}/$d').create();
    }
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(_databases);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    _previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _SupportPaths('${r.path}/support');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/attestation'),
          (call) async => switch (call.method) {
            'inspectExistingInstallation' || 'ensureInstallationForAdoption' =>
              {'status': 'present', 'installId': _installId},
            _ => null,
          },
        );
    LocalDbService.currentKakaoId = () async => '910001';
    await LocalDbService.closeDb();
    final personal = await LocalDbService.db;
    await personal.insert('sync_meta', {
      'key': LocalDbService.kakaoMemberMetaKey,
      'value': '910001',
    });
    await LocalDbService.closeDb();
    AuthControlSharing.bind(
      service: Object(),
      mayQueryServer: () async => true,
      isSharingActive: () async => true,
    );
    // The host has no app_file_storage bridge, so the controlRecoverySource lease cannot be taken against the real
    // native here; native does not require a held lease at the notice (RecoverySourceGate only fences source
    // I/O). The body runs unchanged — no result is produced by this seam. The lease itself is covered by O1's
    // ControlRecoverySourceLeaseTest and recovery_source_io_scope_test.
    RecoverySourceIoScope.debugRunner = <T>(_, _, body) => body();
  }

  Future<void> dispose() async {
    RecoverySourceIoScope.debugRunner = null;
    AuthControlWiring.invoker = null;
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthControlSharing.unbind();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/attestation'),
          null,
        );
    final previous = _previousPaths;
    if (previous != null) PathProviderPlatform.instance = previous;
    _previousPaths = null;
    _d = null;
    _before = null;
    final old = _root;
    _root = null;
    if (old != null && old.existsSync()) {
      await LocalDbService.closeDb();
      await old.delete(recursive: true);
    }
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
      'recovery_original_source_verify_and_resume' => _verifyAndResume(),
      _ => throw StateError('handler_missing: $action'),
    };
  }

  /// One app OS-process lifetime: a new native host process on the same files, fresh Dart control state, and
  /// the product registration (registerM1fAuthProduct) wired to that host.
  Future<T> _generation<T>(
    Future<T> Function(RecoveryHostGeneration host, _Wire wire) body,
  ) async {
    final host = await RecoveryHostGeneration.start(directory);
    final wire = _Wire();
    OwnershipBroker.resetEngineForTest();
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthControlWiring.invoker = (method, args) async {
      final reply = await host.invoke(method, args);
      if (method == 'recoverControl' && reply != null) {
        wire.recoveryReplies.add(reply);
        if (args['action'] == 'sourceVerified' &&
            reply['phase'] == 'awaiting_pending') {
          await _probeNormalAdmission(host, wire);
        }
      }
      return reply;
    };
    registerM1fAuthProduct(
      openStore: () => CommunityStore.open(
        path: communityPath,
        factory: databaseFactoryFfi,
        scopeRoot: scopeRoot,
      ),
      creationScopeRoot: scopeRoot,
    );
    try {
      return await body(host, wire);
    } finally {
      await CommunityStore.closeForTest(communityPath);
      await LocalDbService.closeDb();
      AuthControlWiring.invoker = null;
      AuthCommitFenceBindings.productBootstrap = null;
      await host.close();
    }
  }

  /// Inside the recovery gate (sourceVerified applied, approval not yet), ordinary work with its own consumer
  /// asks for a driver. Every grant is counted; refusals are kept by code.
  Future<void> _probeNormalAdmission(
    RecoveryHostGeneration host,
    _Wire wire,
  ) async {
    final probe = CampaignControlClient(
      host.invoke,
      newRequestId: controlV2NewNonce,
      broker: OwnershipBroker(),
    );
    try {
      final ran = await ControlExecutor(
        control: probe,
        newRequestId: controlV2NewNonce,
        broker: probe.broker,
      ).withDriver<void>(dbUuid: _d!, body: (_, _) async {});
      if (ran.didRun) wire.normalBeforeApproval++;
    } on ControlError catch (error) {
      wire.probeRefusals.add(error.code);
    }
  }

  /// Case 46 step 1: generation A creates the store and binds native to it through the product bootstrap and
  /// exits; then the auxiliary faults are written into that original control family. The reply is MEASURED.
  Future<Map<String, Object?>> _corruptAuxiliary(List<String> faults) async {
    _d = await _generation((_, _) async {
      final resources = await AuthCommitFenceBindings.productBootstrap!();
      return resources.dbUuid;
    });
    _before = await _snapshot();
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

  /// Case 46 step 2: a new app process runs the product bootstrap; the control-only recovery (Dart source →
  /// sourceVerified → restricted original bootstrap/preparation → pendingResolved) must finish inside it, then
  /// one ordinary business unit runs. Every count is read from the wire or the files afterwards.
  Future<Map<String, Object?>> _verifyAndResume() async {
    final d = _d ?? (throw StateError('step_1_first'));
    final (installed, wire, normalAfter) = await _generation((
      host,
      wire,
    ) async {
      final resources = await AuthCommitFenceBindings.productBootstrap!();
      var after = 0;
      await resources.businessUnits.withUnit<void>(resources.dbUuid, (_) async {
        after++;
      });
      return (resources.dbUuid, wire, after);
    });
    final control = await _readControlRow();
    final journal = await _readJournal();
    final after = await _snapshot();
    final approvedReply = wire.recoveryReplies.any(
      (r) => r['state'] == 'recovered' && r['phase'] == 'approved',
    );
    return {
      'archiveCount': await _archiveOperations(),
      'candidateCount': control?['recoveryCandidate'] is Map ? 1 : 0,
      'approvalCount':
          approvedReply &&
              control?['recoveryGatePhase'] == 'approved' &&
              control?['recoveryApproval'] is Map &&
              journal?['phase'] == 'approved'
          ? 1
          : 0,
      'normalBeforeApprovalCount': wire.normalBeforeApproval,
      'normalAfterApprovalCount': normalAfter,
      'originalUuidChanged': installed != d || control?['boundDbUuid'] != d,
      'frozenRequestChanged':
          jsonEncode(after['frozen']) != jsonEncode(_before!['frozen']),
      'personalDataChanged':
          jsonEncode(after['personal']) != jsonEncode(_before!['personal']),
      // Diagnostics only (not golden keys).
      'probeRefusals': wire.probeRefusals,
    };
  }

  /// D, the frozen v3 client state and the personal DB rows, read directly from the files.
  Future<Map<String, Object?>> _snapshot() async {
    final community = await databaseFactoryFfi.openDatabase(
      communityPath,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    final Map<String, Object?> result = {};
    try {
      final tables = {
        for (final r in await community.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table'",
        ))
          r['name'],
      };
      result['d'] = (await community.query(
        'meta',
        where: 'key=?',
        whereArgs: ['db_incarnation'],
      )).single['value'];
      result['frozen'] = tables.contains('v3_client_state')
          ? await community.query('v3_client_state', orderBy: 'rowid')
          : const [];
    } finally {
      await community.close();
    }
    final personal = await databaseFactoryFfi.openDatabase(
      await LocalDbService.getDbPath(),
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    try {
      result['personal'] = await personal.query('sync_meta', orderBy: 'key');
    } finally {
      await personal.close();
    }
    return result;
  }

  Future<int> _archiveOperations() async {
    final ops = <String>{};
    for (final entity in directory.listSync()) {
      final name = entity.uri.pathSegments.last;
      final i = name.indexOf('.corrupt.');
      if (name.startsWith('campaign_control_v1.db') && i > 0) {
        ops.add(name.substring(i + '.corrupt.'.length));
      }
    }
    return ops.length;
  }

  Future<Map<String, Object?>?> _readControlRow() async {
    final db = await databaseFactoryFfi.openDatabase(
      controlFile.path,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    try {
      final rows = await db.rawQuery("SELECT body FROM control WHERE id='1'");
      if (rows.length != 1) return null;
      return (jsonDecode(rows.single['body'] as String) as Map)
          .cast<String, Object?>();
    } finally {
      await db.close();
    }
  }

  Future<Map<String, Object?>?> _readJournal() async {
    final file = File('${directory.path}/campaign_control_recovery_v1.json');
    if (!file.existsSync()) return null;
    return (jsonDecode(await file.readAsString()) as Map)
        .cast<String, Object?>();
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
      final body = await _readControlRow();
      return body != null && body['boundDbUuid'] == _d;
    } catch (_) {
      return false;
    }
  }
}
