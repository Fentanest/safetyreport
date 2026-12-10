// D221 D2 skeleton (RECOVERY-PLAN v2 §3.2): the android `dart_native` golden driver for the control-only recovery
// cases 46–56. Every action is answered by the actual recovery host processes and real SQLite files; the golden
// `expect` values never enter this driver (ControlV2GoldenDriver contract). An action without a real handler
// throws [ControlV2GoldenNotImplemented] with the reason it cannot run yet — it is never answered with a guessed
// value, and the golden runner counts it as a failure (NOT_IMPLEMENTED), never as PASS.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart'
    show CreationIdentityPresent;
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/auth/recovery/control_recovery_source.dart';
import 'package:safetyreport/community/auth/recovery/recovery_source_io_scope.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/capture/server_completed.dart'
    as completed;
import 'package:safetyreport/community/upload/upload_background.dart'
    show openCommunityStoreForBackground;
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/main.dart' as app;
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/file_storage.dart' show DatabaseStorage;
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/community/creation_scope.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:pointycastle/asn1.dart';
import 'package:pointycastle/export.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:sqflite_common/src/sqflite_import.dart'
    show buildDatabaseFactory;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/database_factory_ffi_io.dart'
    show ffiMethodCallHandleNoIsolate;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;

import 'case61_local_stack.dart';
import 'control_v2_golden_driver.dart';
import 'recovery_host_generation.dart';
import '../community/v3/upload_test.dart' as production;

/// The action has no actual executor yet. [reason] is one of [RecoveryGoldenGap]; [alsoWaitsFor] names the other
/// missing pieces of the same action (case 61 actions wait on more than one chunk); [evidence] is what the actual
/// host answered when the driver asked for the missing piece (measured, never assumed).
final class ControlV2GoldenNotImplemented implements Exception {
  const ControlV2GoldenNotImplemented(
    this.action,
    this.reason, {
    this.alsoWaitsFor = const [],
    this.evidence,
  });
  final String action;
  final RecoveryGoldenGap reason;
  final List<RecoveryGoldenGap> alsoWaitsFor;
  final String? evidence;
  @override
  String toString() =>
      'NOT_IMPLEMENTED($action: ${[reason, ...alsoWaitsFor].map((g) => g.name).join('+')}'
      ' — waits for: ${[reason, ...alsoWaitsFor].map((g) => recoveryGoldenGapWaitsFor[g]).join(' / ')}'
      '${evidence == null ? '' : '; measured: $evidence'})';
}

/// Why an action cannot run on this tree yet.
enum RecoveryGoldenGap {
  /// Native still refuses sourceVerified(verified_control_only) / has no recovery gate status (K1a/K1b).
  nativeRecoveryPath,

  /// Case 54 step 1 runs the app's own personal creators before the sharing choice (main, notification,
  /// background open race). Those call `CommunityStore.open()` with the platform creation-scope root, and
  /// `CreationScopeRoots.resolveWith` refuses a non-Android host (`unsupportedHost`,
  /// creation_scope_record.dart:54-59); the host harness has no app-channel entry for them either (same limit
  /// as int14 case 15). Not imitated with an injected root.
  flowTypedStates,

  /// No actual original-source construction for this variant yet (never imitated).
  actualSourceConstruction,
}

/// What each gap waits for, in the NOT_IMPLEMENTED failure message (one line each).
const recoveryGoldenGapWaitsFor = <RecoveryGoldenGap, String>{
  RecoveryGoldenGap.nativeRecoveryPath:
      'native sourceVerified(verified_control_only) / recovery gate status (K1a/K1b)',
  RecoveryGoldenGap.flowTypedStates:
      'an app-entry harness for the unselected creators main/notification/background open race '
      '(CommunityStore.open() needs the Android creation-scope root; host refuses unsupportedHost)',
  RecoveryGoldenGap.actualSourceConstruction:
      'an actual-source construction of this variant (never imitated); reason given per variant',
};

/// Every action of the android dart_native recovery cases 46–56 and how this driver answers it. The skeleton
/// test checks this table against golden-transitions.json so a contract action cannot silently go missing.
const recoveryGoldenActions = <String, RecoveryGoldenGap?>{
  // null = real handler in this driver.
  'recovery_corrupt_auxiliary_keep_actual_continuity': null,
  'recovery_original_source_verify_and_resume': null,
  'recovery_inject_source_fault_matrix': null,
  'recovery_load_actual_auth_pending_preparation': null,
  'recovery_run_original_protected_preparation_and_finish': null,
  'recovery_check_unsupported_original_pending': null,
  'recovery_unknown_native_target_or_unbound_workflow': null,
  // E9 (D274) android stepAssignments `no_original_exchange_workflow_D274`: measured on the step-1 original.
  'recovery_run_supported_original_exchange_source': null,
  'recovery_hold_remote_unknown_original_frozen_batch': null,
  'recovery_validate_without_sign_or_allocate': null,
  'recovery_approve_then_existing_normal_resume': null,
  'recovery_original_source_chain_vs_foreign_normal_work': null,
  'recovery_run_unselected_personal_entrypoints': null,
  // D2+ (총괄 결정): the phases are measured on the actual host reply `ControlRecoveryReply.state`.
  'recovery_run_selected_typed_phase_transitions': null,
  'recovery_personal_draft_append_during_snapshot_and_final_check': null,
  'recovery_change_source_or_drop_lease_before_approval': null,
  'recovery_reenter_original_source_current_validation': null,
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
typedef RecoveryGoldenHostInvoke =
    Future<Map<Object?, Object?>?> Function(String, Map<String, Object?>);

final class RecoveryGoldenWire {
  final recoveryReplies = <Map<Object?, Object?>>[];
  final notices = <String>[];
  final sentPrograms = <Map?>[];
  final calledMethods = <String>[];
  final probeRefusals = <String>[];
  var normalBeforeApproval = 0;

  /// Requests made inside the gate right before pendingResolved: label → reply code (or refusal code).
  final attempts = <String, String>{};
}

final class AndroidRecoveryGoldenDriver implements ControlV2GoldenDriver {
  Directory? _root;
  PathProviderPlatform? _previousPaths;

  /// The installation identity the native identity reader answers (the phone the app runs on).
  String _currentInstallId = _installId;
  final _locked = <File>[];
  String? _sessionLatchOwner;

  /// Runs inside the gate after the original chain ended, right before pendingResolved is delivered.
  Future<void> Function(
    RecoveryHostGeneration host,
    RecoveryGoldenWire wire,
    Map<String, Object?> pendingResolved,
  )?
  beforePendingResolved;
  bool sharingActive = true;

  /// Runs after each recoverControl reply reached the app (e.g. while the source holds its snapshot).
  Future<void> Function(String action, Map<Object?, Object?> reply)?
  afterRecoveryReply;
  String? _d;
  String? _originalEpoch;
  Map<String, Object?>? _before;

  Directory get root => _root ?? (throw StateError('reset_first'));

  /// The scenario's persistent native directory (control family lives here).
  Directory get directory => Directory('${root.path}/no_backup');
  File get controlFile => File('${directory.path}/campaign_control_v1.db');
  String get _databases => '${root.path}/databases';
  String get communityPath => '$_databases/$communityStoreFileName';
  String get scopeRoot => _scopeAtNoBackup
      ? '${directory.path}/creation-scope'
      : '${root.path}/creation-scope';
  bool _scopeAtNoBackup = false;

  @override
  Future<void> reset(
    Map<String, dynamic> seed, {
    bool scopeAtNoBackup = false,
  }) async {
    await dispose();
    _scopeAtNoBackup = scopeAtNoBackup;
    final r = _root = await Directory.systemTemp.createTemp('d221-golden-');
    final previousGenesis = InstallationIdentityPort.genesisReadForTest;
    addTearDown(
      () => InstallationIdentityPort.genesisReadForTest = previousGenesis,
    );
    InstallationIdentityPort.genesisReadForTest = () async =>
        InstallationIdentityRead.present(_currentInstallId);
    _currentInstallId = _installId;
    for (final d in ['no_backup', 'databases', 'creation-scope', 'support']) {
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
          (call) async {
            switch (call.method) {
              case 'inspectExistingInstallation' ||
                  'ensureInstallationForAdoption':
                return {'status': 'present', 'installId': _currentInstallId};
              // The physical session-writer latch (one holder at a time), as the plugin keeps it.
              case 'authLockSessionAcquire':
                final id = (call.arguments as Map)['lease_id'] as String;
                if (_sessionLatchOwner != null && _sessionLatchOwner != id) {
                  return false;
                }
                _sessionLatchOwner = id;
                return true;
              case 'authLockSessionRelease':
                final id = (call.arguments as Map)['lease_id'] as String;
                if (_sessionLatchOwner != id) {
                  throw StateError('session_latch_foreign_release');
                }
                _sessionLatchOwner = null;
                return null;
            }
            throw MissingPluginException(call.method);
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
      isSharingActive: () async => sharingActive,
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
    _originalEpoch = null;
    _before = null;
    for (final f in _locked) {
      if (f.existsSync()) await Process.run('chmod', ['600', f.path]);
    }
    _locked.clear();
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
    if (!recoveryGoldenActions.containsKey(action) &&
        !case57ReceiptActions.containsKey(action)) {
      throw ArgumentError.value(action, 'action', 'not a recovery action');
    }
    final gap = recoveryGoldenActions[action] ?? case57ReceiptActions[action];
    if (gap != null) throw ControlV2GoldenNotImplemented(action, gap);
    return switch (action) {
      'recovery_corrupt_auxiliary_keep_actual_continuity' => _corruptAuxiliary(
        (args['faults'] as List).cast<String>(),
      ),
      'recovery_original_source_verify_and_resume' => _verifyAndResume(),
      'recovery_load_actual_auth_pending_preparation' => _loadAuthPending(),
      'recovery_run_original_protected_preparation_and_finish' =>
        _finishAuthPending(),
      'recovery_check_unsupported_original_pending' =>
        _unsupportedAuthPending(),
      'recovery_hold_remote_unknown_original_frozen_batch' =>
        _holdRemoteUnknown(),
      'recovery_validate_without_sign_or_allocate' => _validateWithoutSign(),
      'recovery_approve_then_existing_normal_resume' => _approveThenResume(),
      'recovery_original_source_chain_vs_foreign_normal_work' =>
        _chainVsForeign((args['illegalSameConsumer'] as List).cast<String>()),
      'recovery_personal_draft_append_during_snapshot_and_final_check' =>
        _draftAppendDuringCheck(),
      'recovery_change_source_or_drop_lease_before_approval' =>
        _sourceChangeMatrix((args['faults'] as List).cast<String>()),
      'recovery_reenter_original_source_current_validation' =>
        _reenterAfterCut(),
      'recovery_unknown_native_target_or_unbound_workflow' => _resetVariants(
        (args['faults'] as List).cast<String>(),
      ),
      'recovery_inject_source_fault_matrix' => _faultMatrix(
        (args['faults'] as List).cast<String>(),
      ),
      'recovery_run_supported_original_exchange_source' =>
        _noExchangeWorkflowOriginal(),
      'recovery_run_unselected_personal_entrypoints' =>
        _unselectedPersonalEntries(
          (args['beforeChoiceCreators'] as List).cast<String>(),
        ),
      'recovery_run_selected_typed_phase_transitions' => _selectedTypedPhases(),
      'qa_case57_receipt_sources_matrix' => qaCase57ReceiptSources(
        (args['faults'] as List).cast<String>(),
      ),
      _ => throw StateError('handler_missing: $action'),
    };
  }

  /// One app OS-process lifetime: a new native host process on the same files, fresh Dart control state, and
  /// the product registration (registerM1fAuthProduct) wired to that host.
  Future<T> _generation<T>(
    Future<T> Function(RecoveryHostGeneration host, RecoveryGoldenWire wire)
    body, {
    String? cut,
    bool appDataRoot = false,
  }) async {
    final host = await RecoveryHostGeneration.start(
      directory,
      environment: {
        if (appDataRoot) 'SR_RECOVERY_DATA_ROOT': root.path,
        if (cut != null) ...{
          'SR_RECOVERY_CUT': cut,
          'SR_RECOVERY_CUT_OUT': '${root.path}/cut-$cut.json',
        },
      },
    );
    final wire = RecoveryGoldenWire();
    OwnershipBroker.resetEngineForTest();
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthControlWiring.invoker = (method, args) async {
      wire.calledMethods.add(method);
      final before = beforePendingResolved;
      if (method == 'recoverControl' &&
          args['action'] == 'pendingResolved' &&
          before != null) {
        await before(host, wire, args);
      }
      final reply = await host.invoke(method, args);
      if (method == 'recoverControl' && reply != null) {
        wire.recoveryReplies.add(reply);
        wire.notices.add(args['action'] as String);
        wire.sentPrograms.add(args['program'] as Map?);
        await afterRecoveryReply?.call(args['action'] as String, reply);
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
    RecoveryGoldenWire wire,
  ) async {
    final code = await _attempt(host.invoke, 'enterOrCoalesceDriver', {
      'dbUuid': _d!,
    }, controlV2NewNonce());
    if (_grants.contains(code)) {
      wire.normalBeforeApproval++;
    } else {
      wire.probeRefusals.add(code);
    }
  }

  /// Case 46 step 1: generation A creates the store and binds native to it through the product bootstrap and
  /// exits; then the auxiliary faults are written into that original control family. The reply is MEASURED.
  ///
  /// [beforeBootstrap] runs inside generation A before the product bootstrap (case 57 supplement: the app was
  /// stopped after the store's genesis and before its first bind).
  Future<Map<String, Object?>> _corruptAuxiliary(
    List<String> faults, {
    Future<void> Function()? beforeBootstrap,
  }) async {
    _d = await _generation((_, _) async {
      await beforeBootstrap?.call();
      final resources = await AuthCommitFenceBindings.productBootstrap!();
      return resources.dbUuid;
    });
    _before = await _snapshot();
    _originalEpoch = (await _readControlRow())?['ledgerEpoch'] as String?;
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

  static const _pendingOp = '49494949-4949-4949-8949-494949494949';
  static const _pendingOwner = 'owner-49', _pendingLogin = 'login-49';
  static const _pendingGeneration = 3;

  String _loginDescriptor() => jsonEncode({
    'v': 1,
    'kind': 'login',
    'phase': 'stable',
    'owner': _pendingOwner,
    'login': _pendingLogin,
    'scope': null,
  });

  /// The original auth pending in the exact shape the production transition leaves when the app dies after its
  /// preparation receipt and before the finish: authority `transitioning` with the op/target, and the
  /// `auth_transition_preparation` receipt for the same op/generation (auth_session_transitions.dart insert).
  Future<void> _seedAuthPending({required String descriptor}) async {
    final db = await databaseFactoryFfi.openDatabase(
      communityPath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      await db.transaction((tx) async {
        await tx.execute(AuthCommitFence.schema);
        await tx.insert('auth_authority', {
          'id': 1,
          'format_version': 1,
          'db_incarnation': _d,
          'auth_generation': _pendingGeneration,
          'phase': 'transitioning',
          'owner_id': null,
          'login_instance': null,
          'pending_op_id': _pendingOp,
          'transition_kind': 'login',
          'target_descriptor': descriptor,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await tx.execute(
          '''CREATE TABLE IF NOT EXISTS auth_transition_preparation(
          id INTEGER PRIMARY KEY CHECK(id=1),producer_version INTEGER NOT NULL,
          db_incarnation TEXT NOT NULL,auth_generation INTEGER NOT NULL,
          operation_id TEXT NOT NULL,descriptor TEXT NOT NULL)''',
        );
        await tx.insert('auth_transition_preparation', {
          'id': 1,
          'producer_version': 1,
          'db_incarnation': _d,
          'auth_generation': _pendingGeneration,
          'operation_id': _pendingOp,
          'descriptor': descriptor,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      await db.close();
    }
  }

  Future<Map<String, Object?>?> _authorityRow() async {
    final db = await databaseFactoryFfi.openDatabase(
      communityPath,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    try {
      final rows = await db.query('auth_authority', where: 'id=1');
      return rows.isEmpty ? null : rows.single;
    } finally {
      await db.close();
    }
  }

  /// Case 49 step 1: a control-only original whose community DB holds an original auth pending.
  Future<Map<String, Object?>> _loadAuthPending() async {
    await _corruptAuxiliary(const ['resource_json_invalid']);
    await _seedAuthPending(descriptor: _loginDescriptor());
    final row = await _authorityRow();
    return {
      'originalPendingOpPreserved':
          row?['phase'] == 'transitioning' &&
          row?['pending_op_id'] == _pendingOp,
    };
  }

  /// A new app process entered the way the app starts: AuthProductLifecycle.start with the session reader.
  Future<(Object?, RecoveryGoldenWire)> _startProduct({String? cut}) =>
      _generation((host, wire) async {
        try {
          await AuthProductLifecycle.start(
            readSession: () async => const ExternalAuthSession(
              ownerId: _pendingOwner,
              loginInstance: _pendingLogin,
              usable: true,
            ),
          );
          return (null, wire);
        } catch (error) {
          return (error, wire);
        }
      }, cut: cut);

  /// Case 49 step 2: the original pending is finished inside the recovery gate, then approval.
  Future<Map<String, Object?>> _finishAuthPending() async {
    final (failure, wire) = await _startProduct();
    final row = await _authorityRow();
    final completed =
        row?['phase'] == 'stable' && row?['last_completed_op_id'] == _pendingOp;
    final approved = wire.recoveryReplies.any(
      (r) => r['state'] == 'recovered' && r['phase'] == 'approved',
    );
    final pendingResolvedSent = wire.notices.contains('pendingResolved');
    return {
      'normalBeforePendingResolvedCount': wire.normalBeforeApproval,
      'pendingOperationIdChangedCount':
          row?['last_completed_op_id'] == _pendingOp ||
              row?['pending_op_id'] == _pendingOp
          ? 0
          : 1,
      'originalCompletionCount': completed && approved && pendingResolvedSent
          ? 1
          : 0,
      'failure': _describe(failure),
      'recoveryWire': [
        for (final r in wire.recoveryReplies)
          '${r['state']}/${r['phase']}/${r['reason']}',
      ],
    };
  }

  /// Case 49 step 3: an original pending whose target no controller can parse — never replaced or approved,
  /// and the stop is a typed, explained refusal.
  Future<Map<String, Object?>> _unsupportedAuthPending() async {
    await reset(const {});
    await _corruptAuxiliary(const ['resource_json_invalid']);
    await _seedAuthPending(
      descriptor: jsonEncode({'v': 1, 'kind': 'future_transition_kind'}),
    );
    final (failure, wire) = await _startProduct();
    final approved = wire.recoveryReplies
        .where((r) => r['state'] == 'recovered')
        .length;
    final row = await _authorityRow();
    final refused = failure is ControlRecoveryInstallationWait
        ? failure.outcome
        : null;
    return {
      'unsupportedPendingApprovalCount': approved,
      'explainedFault':
          refused is ControlRecoveryRefused &&
          refused.reason == 'auth_pending_unsupported' &&
          row?['pending_op_id'] == _pendingOp,
      'failure': _describe(failure),
    };
  }

  /// The synthetic published test key (private 1 → public G), used both to sign the retained batch and as the
  /// host's existing public key fixture (`import_existing_public_key`, ControlRecoveryNativeHost).
  static Map<String, Object?> _fixtureJwk() {
    final domain = ECDomainParameters('prime256v1');
    String coord(BigInt n) => base64UrlEncode(
      List<int>.generate(
        32,
        (i) => ((n >> ((31 - i) * 8)) & BigInt.from(255)).toInt(),
      ),
    ).replaceAll('=', '');
    return {
      'kty': 'EC',
      'crv': 'P-256',
      'x': coord(domain.G.x!.toBigInteger()!),
      'y': coord(domain.G.y!.toBigInteger()!),
    };
  }

  Map<String, Object?>? _frozenBody;

  /// Durable effects a sign/allocate/ensureKey/loader/cursor move would leave: the retained v3 client state,
  /// the source cursor/queue rows, the native sequence files and the existing-key fixture.
  Future<Map<String, Object?>> _uploadState() async {
    final db = await databaseFactoryFfi.openDatabase(
      communityPath,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    final Map<String, Object?> state = {};
    try {
      final tables = {
        for (final r in await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table'",
        ))
          r['name'],
      };
      for (final t in [
        'v3_client_state',
        'v3_source_cursor',
        'v3_source_queue',
      ]) {
        state[t] = tables.contains(t)
            ? await db.query(t, orderBy: 'rowid')
            : const <Object?>[];
      }
    } finally {
      await db.close();
    }
    state['sequence'] = {
      for (final e in directory.listSync(recursive: true))
        if (e is File && e.uri.pathSegments.last.startsWith('sequence-'))
          e.uri.pathSegments.last: base64Encode(e.readAsBytesSync()),
    };
    final key = File('${directory.path}/recovery-host-public-jwk.json');
    state['key'] = key.existsSync() ? key.readAsStringSync() : null;
    return state;
  }

  Map<String, Object?>? _uploadBefore;

  /// Case 52 step 1: a control-only original holding a coherent remote-unknown frozen batch (signed, never
  /// ACKed) with the host's existing key and a counter past the batch sequence; a cold restart of the native
  /// alone (status → hold routing) leaves the request and the counter untouched.
  Future<Map<String, Object?>> _holdRemoteUnknown() async {
    await _corruptAuxiliary(const ['resource_json_invalid']);
    await _seedFrozenSource();
    final held = await _uploadState();
    _uploadBefore = held;
    final cold = await RecoveryHostGeneration.start(directory);
    final Map<Object?, Object?>? status;
    try {
      status = await cold.invoke('status', {'protocol': 2});
    } finally {
      await cold.close();
    }
    final after = await _uploadState();
    return {
      'originalRequestChanged':
          jsonEncode(after['v3_client_state']) !=
          jsonEncode(held['v3_client_state']),
      'originalSequenceChanged':
          jsonEncode(after['sequence']) != jsonEncode(held['sequence']),
      'coldStatus': status?['code'],
    };
  }

  Future<void> _seedFrozenSource({
    int counter = 20,
    bool badAck = false,
  }) async {
    final body = _frozenBody = await _signedBatch();
    final scope = v3Hash(production.issued().sessionId);
    final setup = await RecoveryHostGeneration.start(directory);
    try {
      await setup.command({
        'op': 'import_existing_public_key',
        'publicKeyJwk': _fixtureJwk(),
      });
      for (var i = 0; i < counter; i++) {
        await setup.command({'op': 'allocate_sequence', 'scopeHash': scope});
      }
    } finally {
      await setup.close();
    }
    final db = await databaseFactoryFfi.openDatabase(
      communityPath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      final state = SqlV3State(db, 'original-scope');
      await state.initialize();
      await state.write(
        'batch:${(body['events'] as List).first['event_id']}',
        body,
      );
      if (badAck) {
        final ack = await (production.Api()..badAck = true).post(
          '/community-ingest-v3',
          body,
          compressed: true,
        );
        await state.write(
          'ack:${(body['events'] as List).first['event_id']}',
          ack,
        );
      }
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      await db.close();
    }
  }

  /// Case 52 step 2: the product start recovers; the source validates the retained batch with the existing
  /// key/counter only. Each count is the number of durable effects of that kind (state diff), not a guess.
  Future<Map<String, Object?>> _validateWithoutSign() async {
    final before = _uploadBefore ?? (throw StateError('step_1_first'));
    final (failure, wire) = await _startProduct();
    final after = await _uploadState();
    List<String> keys(Object? rows) => [
      for (final r in (rows as List).cast<Map>()) '${r['key']}',
    ];
    final newKeys = keys(
      after['v3_client_state'],
    ).where((k) => !keys(before['v3_client_state']).contains(k)).toList();
    final approved = wire.recoveryReplies.any(
      (r) => r['state'] == 'recovered' && r['phase'] == 'approved',
    );
    return {
      'nextSequenceCallCount':
          jsonEncode(after['sequence']) == jsonEncode(before['sequence'])
          ? 0
          : 1,
      'newSignatureCount': newKeys
          .where((k) => k.startsWith('batch:') || k.startsWith('qbatch:'))
          .length,
      'newPostCount': newKeys
          .where(
            (k) =>
                k.startsWith('ack:') ||
                k.startsWith('receipt:') ||
                k.startsWith('tracking:'),
          )
          .length,
      'ensureKeyCallCount': after['key'] == before['key'] ? 0 : 1,
      'normalLoaderCallCount':
          jsonEncode(after['v3_source_queue']) ==
              jsonEncode(before['v3_source_queue'])
          ? 0
          : 1,
      'cursorMovedCount':
          jsonEncode(after['v3_source_cursor']) ==
              jsonEncode(before['v3_source_cursor'])
          ? 0
          : 1,
      'approved': approved,
      'failure': _describe(failure),
      'inspectedScopes': wire.notices
          .where((n) => n == 'inspectSequence')
          .length,
    };
  }

  /// Case 52 step 3: after approval a further ordinary app start resumes; the original frozen request stays
  /// byte-identical and no ACK is fabricated.
  Future<Map<String, Object?>> _approveThenResume() async {
    final before = _uploadBefore ?? (throw StateError('step_1_first'));
    final (failure, _) = await _startProduct();
    final after = await _uploadState();
    final rows = (after['v3_client_state'] as List).cast<Map>();
    final id = (_frozenBody!['events'] as List).first['event_id'];
    final batch = rows.where((r) => r['key'] == 'batch:$id').toList();
    final beforeBatch = (before['v3_client_state'] as List)
        .cast<Map>()
        .where((r) => r['key'] == 'batch:$id')
        .toList();
    return {
      'originalFrozenRequestPreserved':
          batch.length == 1 && jsonEncode(batch) == jsonEncode(beforeBatch),
      'fabricatedAckCount': rows
          .where(
            (r) =>
                '${r['key']}'.startsWith('ack:') ||
                '${r['key']}'.startsWith('qack:'),
          )
          .length,
      'failure': _describe(failure),
    };
  }

  static const _grants = {'Granted', 'Reserved', 'Held', 'InUse', 'Running'};

  /// One raw request through a fresh probe client (own broker, own transport, attached by its own status),
  /// answered by the actual native. A refused request leaves that client unusable, so every attempt has its own.
  Future<String> _attempt(
    RecoveryGoldenHostInvoke invoke,
    String method,
    Map<String, Object?> payload,
    String consumer,
  ) async {
    final client = CampaignControlClient(
      invoke,
      newRequestId: controlV2NewNonce,
      broker: OwnershipBroker(),
    );
    ControlRequestIntent? intent;
    String code;
    try {
      await client.status();
      intent = client.request(
        method: method,
        payload: payload,
        consumerOwner: consumer,
        consume: (_, _) => ControlConsumption.observed,
        onCancelled: (_) {},
      );
      code = (await client.execute(intent)).code;
    } on ControlError catch (error) {
      code = error.code;
    } on ControlV2Wait catch (wait) {
      code = 'wait:${wait.reason}';
    } on ControlV2ProtocolError catch (error) {
      return 'local:${error.rule}';
    }
    // A refused intent stays this engine's producer-lane head (same attachment as the app's own client) until
    // its transport cancels it, exactly as the product transport does; leaving it would block the app's next
    // intent (CampaignControlV2.issue: another current intent → IntentOwnerMismatch).
    if (intent != null && !intent.retired) {
      try {
        await client.transport.cancelUnaccepted(intent);
      } on ControlError catch (error) {
        code = '$code+cancel:${error.code}';
      } on ControlV2NativeError catch (error) {
        code = '$code+cancel:${error.code}';
      }
    }
    return code;
  }

  /// Case 53: inside the recovery gate, after the original chain ended and before pendingResolved, ordinary
  /// work under its own consumer and six illegal uses of the recovery consumer are asked of the actual native.
  /// The sharing gate reports no active consent the whole time.
  Future<Map<String, Object?>> _chainVsForeign(List<String> illegal) async {
    await _corruptAuxiliary(const ['resource_json_invalid']);
    final authBefore = jsonEncode(await _authorityRowOrNull());
    sharingActive = false;
    beforePendingResolved = (host, wire, args) async {
      final consumer =
          wire.recoveryReplies.last['recoveryConsumerOwner'] as String;
      final d = _d!;
      String fresh() => controlV2NewNonce();
      final probe = host.invoke;
      wire.attempts['foreign:driver'] = await _attempt(
        probe,
        'enterOrCoalesceDriver',
        {'dbUuid': d},
        fresh(),
      );
      wire.attempts['foreign:beginWrite'] = await _attempt(
        probe,
        'beginWrite',
        {'handle': fresh(), 'dbUuid': d},
        fresh(),
      );
      for (final kind in illegal) {
        if (kind == 'other_engine') continue;
        wire.attempts['same:$kind'] = await _attempt(
          probe,
          switch (kind) {
            'new_intent' => 'enterOrCoalesceDriver',
            'other_parent' => 'reserveUnit',
            'other_kind' => 'acquireStop',
            'beginWrite' => 'beginWrite',
            'new_official_scope' => 'beginProtected',
            _ => throw ArgumentError.value(kind, 'illegalSameConsumer'),
          },
          switch (kind) {
            'new_intent' => {'dbUuid': d},
            'other_parent' => {
              'dbUuid': d,
              'unit': 'U-C.local',
              'parentHandle': fresh(),
              'covered': true,
            },
            'other_kind' => {'ownerId': 'auth-${fresh()}', 'ttlMs': 1000},
            'beginWrite' => {'handle': fresh(), 'dbUuid': d},
            _ => {
              'barrierId': fresh(),
              'ownerId': 'auth-${fresh()}',
              'generation': 1,
              'dbUuid': d,
              'kind': 'personal_destructive',
            },
          },
          consumer,
        );
      }
      if (illegal.contains('other_engine')) {
        final original =
            (await host.command({'op': 'current_session'}))!['currentSession']
                as Map;
        await host.command({'op': 'new_session', 'kind': 'engine'});
        try {
          final code = await _attempt(host.invoke, 'enterOrCoalesceDriver', {
            'dbUuid': d,
          }, consumer);
          wire.attempts['same:other_engine'] = code;
        } finally {
          await host.command({
            'op': 'use_session',
            'sessionId': original['sessionId'],
          });
        }
      }
    };
    final (failure, wire) = await _startProduct();
    beforePendingResolved = null;
    sharingActive = true;
    final approved = wire.recoveryReplies.any(
      (r) => r['state'] == 'recovered' && r['phase'] == 'approved',
    );
    int grants(bool Function(String label) pick) => wire.attempts.entries
        .where((e) => pick(e.key) && _grants.contains(e.value))
        .length;
    return {
      'recoveryWaitsForNormal': !approved,
      'recoveryWaitsForActiveConsent': !approved,
      'foreignConsumerGrantCount': grants((l) => l.startsWith('foreign:')),
      'normalUploadBeforeApprovalCount': grants(
        (l) => l == 'foreign:beginWrite',
      ),
      'newAccountIntentCount':
          jsonEncode(await _authorityRowOrNull()) == authBefore ? 0 : 1,
      'nonResetProtectedWhileInProgressCount': grants(
        (l) => l == 'same:other_kind' || l == 'same:new_official_scope',
      ),
      'illegalSameConsumerGrantCount': grants((l) => l.startsWith('same:')),
      'attempts': wire.attempts,
      'failure': _describe(failure),
    };
  }

  Future<Map<String, Object?>?> _authorityRowOrNull() async {
    try {
      return await _authorityRow();
    } on DatabaseException catch (error) {
      if ('$error'.contains('no such table')) return null;
      rethrow;
    }
  }

  /// A coherent remote-unknown original (case 52 setup) without the cold restart.
  Future<void> _frozenOriginal() async {
    await _corruptAuxiliary(const ['resource_json_invalid']);
    final body = _frozenBody = await _signedBatch();
    final scope = v3Hash(production.issued().sessionId);
    final setup = await RecoveryHostGeneration.start(directory);
    try {
      await setup.command({
        'op': 'import_existing_public_key',
        'publicKeyJwk': _fixtureJwk(),
      });
      for (var i = 0; i < 20; i++) {
        await setup.command({'op': 'allocate_sequence', 'scopeHash': scope});
      }
    } finally {
      await setup.close();
    }
    await _community((db) async {
      final state = SqlV3State(db, 'original-scope');
      await state.initialize();
      await state.write(
        'batch:${(body['events'] as List).first['event_id']}',
        body,
      );
    });
  }

  Future<void> _community(Future<void> Function(Database db) body) async {
    final db = await databaseFactoryFfi.openDatabase(
      communityPath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      await body(db);
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      await db.close();
    }
  }

  /// Case 56 step 1: (a) while the source holds its snapshot (first native sequence read), a personal unsigned
  /// draft is appended — recovery must neither block it nor restart/refuse for it; (b) on another original, an
  /// existing frozen request is changed at the same point — that change must not be accepted.
  Future<Map<String, Object?>> _draftAppendDuringCheck() async {
    await reset(const {});
    await _frozenOriginal();
    var appended = false;
    Object? appendError;
    afterRecoveryReply = (action, reply) async {
      if (action != 'inspectSequence' || appended || appendError != null) {
        return;
      }
      try {
        // A personal capture with no active sharing context, in the production writer's column set
        // (community_capture.dart source_journal insert): unsigned, unreferenced by any frozen request.
        await _community((db) async {
          final dataset = (await db.query(
            'meta',
            where: 'key=?',
            whereArgs: ['local_dataset_id'],
          )).single['value'];
          await db.insert('source_journal', {
            'event_id': controlV2NewNonce(),
            'project_namespace': 'personal',
            'local_dataset_id': dataset,
            'source_report_id': 'd221-report',
            'source_revision': 900001,
            'event_type': 'upsert',
            'captured_at': DateTime.utc(2026, 11, 17).toIso8601String(),
            'capture_trigger': 'sync',
            'schema_version': 1,
            'parser_version': 'd221',
            'payload_json': '{}',
            'payload_sha256': '0' * 64,
            'eligible': 0,
            'personal_save_state': 'pending',
            'blocked_reason': 'no_active_context',
          });
        });
        appended = true;
      } catch (error) {
        appendError = error;
      }
    };
    final (failA, wireA) = await _startProduct();
    afterRecoveryReply = null;
    final approvedA = wireA.recoveryReplies.any(
      (r) => r['state'] == 'recovered' && r['phase'] == 'approved',
    );

    await reset(const {});
    await _frozenOriginal();
    var mutated = false;
    afterRecoveryReply = (action, reply) async {
      if (action != 'inspectSequence' || mutated) return;
      await _community((db) async {
        final state = SqlV3State(db, 'original-scope');
        final id = (_frozenBody!['events'] as List).first['event_id'];
        await state.write('batch:$id', {
          ...(await state.read('batch:$id'))!,
          'sequence': 13,
        });
      });
      mutated = true;
    };
    final (failB, wireB) = await _startProduct();
    afterRecoveryReply = null;
    return {
      'personalDraftAppendSucceeded': appended,
      'normalGrantBeforeApprovalCount':
          wireA.normalBeforeApproval + wireB.normalBeforeApproval,
      'inventoryRestartFromDraftOnlyCount': appended && approvedA ? 0 : 1,
      'existingFrozenMutationAcceptedCount': mutated
          ? wireB.recoveryReplies.where((r) => r['state'] == 'recovered').length
          : 1,
      'failureA': _describe(failA),
      'appendError': appendError?.toString(),
      'failureB': _describe(failB),
    };
  }

  Future<Map<String, Object?>> _sourceChangeMatrix(List<String> faults) async {
    var premature = 0;
    for (final f in faults) {
      premature +=
          (await sourceChangeVariant(f))['prematureNormalGrantCount'] as int;
    }
    return {'prematureNormalGrantCount': premature};
  }

  /// One case 56 step 2 variant on a fresh control-only original. Ordinary work is probed inside the gate and,
  /// after the interruption, in the next process before the app runs.
  Future<Map<String, Object?>> sourceChangeVariant(String fault) async {
    await reset(const {});
    await _corruptAuxiliary(const ['resource_json_invalid']);
    var premature = 0;
    Object? failure;
    switch (fault) {
      case 'source_revision_change':
        // Between the two notices an original auth pending appears: the program the source verified is no
        // longer the current original.
        afterRecoveryReply = (action, reply) async {
          if (action != 'sourceVerified') return;
          await _seedAuthPending(descriptor: _loginDescriptor());
        };
        final (f, wire) = await _startProduct();
        afterRecoveryReply = null;
        failure = f;
        premature += wire.normalBeforeApproval;
        premature += wire.recoveryReplies
            .where((r) => r['state'] == 'recovered')
            .length;
      case 'lease_lost':
        final (f, wire) = await _loseSourceLease();
        failure = f;
        premature += wire.normalBeforeApproval;
        premature += wire.recoveryReplies
            .where((reply) => reply['state'] == 'recovered')
            .length;
      case 'crash_between_approval_commits':
        final (f, wire) = await _startProduct(
          cut: 'approval_candidate_committed',
        );
        failure = f;
        premature += wire.normalBeforeApproval;
        _cutReached = File(
          '${root.path}/cut-approval_candidate_committed.json',
        ).existsSync();
      default:
        throw ArgumentError.value(fault, 'fault');
    }
    premature += await _probeNextProcess();
    return {
      'prematureNormalGrantCount': premature,
      'failure': _describe(failure),
      'cutReached': _cutReached,
    };
  }

  Future<(Object?, RecoveryGoldenWire)> _loseSourceLease() async {
    final previous = RecoverySourceIoScope.debugRunner;
    try {
      return await _generation((host, wire) async {
        const hostId = 'abcdef12';
        var reservation = 0;
        String? activeLease;
        var lost = false;
        Future<Map<Object?, Object?>?> storage(
          String method,
          Map<String, Object?> args,
        ) => host.command({
          'op': 'storage_call',
          'method': method,
          'args': args,
        });

        expect(
          (await host.command({'op': 'storage_attach'}))?['attached'],
          isTrue,
        );
        RecoverySourceIoScope.debugRunner = <T>(check, path, body) async {
          final current = ++reservation;
          final connected = await storage('dbConnect', {
            'path': path,
            'role': 'activity',
            'hostId': hostId,
            'scopeReservation': current,
            'controlRecoverySource': check,
          });
          final token = connected?['value'];
          expect(
            token,
            isA<String>(),
            reason: 'OWNER granted the source lease',
          );
          activeLease = token as String;
          try {
            return await body();
          } finally {
            if (!lost) {
              final released = await storage('dbRelease', {'token': token});
              expect(released?.containsKey('storageError'), isFalse);
            }
            activeLease = null;
          }
        };
        beforePendingResolved = (host, wire, args) async {
          expect(reservation, 2);
          expect(activeLease, isNotNull);
          expect(
            (await host.command({'op': 'detach'}))?['sessionDetached'],
            isTrue,
          );
          expect(
            (await host.command({'op': 'storage_detach'}))?['detached'],
            isTrue,
          );
          await host.command({'op': 'new_session', 'kind': 'engine'});
          expect(
            (await host.command({'op': 'storage_attach'}))?['attached'],
            isTrue,
          );
          final takeover = await host.invoke('recoverControl', {
            'protocol': 2,
            'action': 'observe',
          });
          expect(takeover?['code'], 'CompletionPending');
          final foreign = await storage('dbRelease', {'token': activeLease});
          expect(foreign?['storageError'], isA<String>());
          lost = true;
        };
        Object? failure;
        try {
          await AuthCommitFenceBindings.productBootstrap!();
        } catch (error) {
          failure = error;
        }
        expect(
          lost,
          isTrue,
          reason: 'the original engine must actually detach',
        );
        expect(failure, isNotNull);
        return (failure, wire);
      }, appDataRoot: true);
    } finally {
      beforePendingResolved = null;
      RecoverySourceIoScope.debugRunner = previous;
    }
  }

  bool _cutReached = false;

  /// A new process before the app runs: ordinary status and ordinary work under its own consumer.
  Future<int> _probeNextProcess() async {
    final host = await RecoveryHostGeneration.start(directory);
    try {
      final status = await host.invoke('status', {'protocol': 2});
      final code = await _attempt(host.invoke, 'enterOrCoalesceDriver', {
        'dbUuid': _d,
      }, controlV2NewNonce());
      return (status?['code'] == 'Ready' ? 1 : 0) +
          (_grants.contains(code) ? 1 : 0);
    } finally {
      await host.close();
    }
  }

  /// Case 56 step 3: after the cut between the two approval commits, the next app start validates the CURRENT
  /// source again (a new sourceVerified in this process) before any approval it reports.
  Future<Map<String, Object?>> _reenterAfterCut() async {
    if (!_cutReached) throw StateError('step_2_crash_variant_first');
    final authBefore = jsonEncode(await _authorityRowOrNull());
    final (failure, wire) = await _startProduct();
    var validated = false, unchecked = 0;
    for (var i = 0; i < wire.notices.length; i++) {
      if (wire.notices[i] == 'sourceVerified') validated = true;
      if (wire.recoveryReplies[i]['state'] == 'recovered' && !validated) {
        unchecked++;
      }
    }
    final approved = wire.recoveryReplies.any(
      (r) => r['state'] == 'recovered' && r['phase'] == 'approved',
    );
    return {
      'sourceRevalidated': validated && approved,
      'pendingOperationIdChangedCount':
          jsonEncode(await _authorityRowOrNull()) == authBefore ? 0 : 1,
      'uncheckedCachedSuccessCount': unchecked,
      'failure': _describe(failure),
      'recoveryWire': [
        for (var i = 0; i < wire.notices.length; i++)
          '${wire.notices[i]}->${wire.recoveryReplies[i]['state']}/${wire.recoveryReplies[i]['phase']}/${wire.recoveryReplies[i]['reason']}',
      ],
    };
  }

  /// A control-only original whose native continuity is reset InProgress with no target, made the only way the
  /// product makes it: the app's preparation unit observes a local D different from the bound D and notifies
  /// native (dbResetObserved). The local D is then the original again; only native's fence remains.
  Future<void> _resetObservedOriginal() async {
    const other = '13131313-1313-4131-8131-131313131313';
    final observed = await _generation((_, _) async {
      final resources = await AuthCommitFenceBindings.productBootstrap!();
      _d = resources.dbUuid;
      // Same app process: the local DB's D is replaced under the bound ledger (retained_db_incarnation_test).
      final store = await CommunityStore.open(
        path: communityPath,
        factory: databaseFactoryFfi,
        scopeRoot: scopeRoot,
      );
      await store.db.update(
        'meta',
        {'value': other},
        where: 'key=?',
        whereArgs: ['db_incarnation'],
      );
      OwnershipBroker.resetEngineForTest();
      try {
        await AuthCommitFenceBindings.productBootstrap!();
        return null;
      } catch (error) {
        return error;
      } finally {
        await store.db.update(
          'meta',
          {'value': _d},
          where: 'key=?',
          whereArgs: ['db_incarnation'],
        );
      }
    });
    if (observed == null) throw StateError('local_d_change_not_observed');
    final row = await _readControlRow();
    if (row?['resetState'] != 'InProgress' || row?['resetTargetUuid'] != null) {
      throw StateError(
        'reset_in_progress_not_produced: ${row?['resetState']} ($observed)',
      );
    }
    _before = await _snapshot();
    _originalEpoch = row?['ledgerEpoch'] as String?;
    await _withControl(
      (db) => db.insert('barrier', {'id': 'd221-golden', 'body': '{broken'}),
    );
  }

  /// Case 50 step 1: each variant on its own reset-InProgress original, then the product start. Approval must
  /// stay 0 and the unknown target must not be discarded (InProgress kept, no invented target).
  Future<Map<String, Object?>> _resetVariants(List<String> faults) async {
    var approvals = 0, discards = 0;
    final reasons = <String, String?>{};
    for (final fault in faults) {
      await reset(const {});
      await _resetObservedOriginal();
      switch (fault) {
        // Native holds InProgress with no target; Dart has no original db_reset workflow, so it can only read the
        // current original as bootstrap_only — native must refuse the continuity↔program mismatch.
        case 'target_unknown' || 'workflow_missing':
          break;
        // The local D is gone but the dataset id remains: the source must never take the dataset id as D.
        case 'dataset_used_as_db_uuid':
          await _community(
            (db) => db.delete(
              'meta',
              where: 'key=?',
              whereArgs: ['db_incarnation'],
            ),
          );
        default:
          throw ArgumentError.value(fault, 'fault');
      }
      final (failure, wire) = await _startProduct();
      approvals += wire.recoveryReplies
          .where((r) => r['state'] == 'recovered')
          .length;
      final row = await _readControlRow();
      if (row?['resetState'] != 'InProgress' ||
          row?['resetTargetUuid'] != null) {
        discards++;
      }
      reasons[fault] = _describe(failure);
    }
    return {
      'approvalCount': approvals,
      'targetDiscardCount': discards,
      'failures': reasons,
    };
  }

  /// The original reset operation and target as the actual control row carries them: the operation is the
  /// InProgress reset over the bound D (dbResetObserved writes `resetState`; the bound D is what it was observed
  /// against), the target is `resetTargetUuid` (absent for an observed reset).
  Future<({String operation, String target})?> _resetFacts() async {
    final row = await _readControlRow();
    if (row == null) return null;
    return (
      operation: jsonEncode([row['resetState'], row['boundDbUuid']]),
      target: jsonEncode(
        row.containsKey('resetTargetUuid')
            ? row['resetTargetUuid']
            : '<absent>',
      ),
    );
  }

  /// Case 50 step 2 under E9 (D274) android stepAssignments `no_original_exchange_workflow_D274`: Android has no
  /// original exchange (dbResetBegin/Complete) workflow. On the step-1 InProgress original (its last variant),
  /// the product's actual cold start runs, then a new native process answers `recoverControl observe`; the
  /// original reset operation and target are measured from the actual control row before and after. The
  /// user-confirmed restart (case 61) is never run or counted here: no `sharing-restart` record exists.
  Future<Map<String, Object?>> _noExchangeWorkflowOriginal() async {
    final before =
        await _resetFacts() ?? (throw StateError('step_1_original_missing'));
    if (jsonDecode(before.operation)[0] != 'InProgress') {
      throw StateError('step_1_original_not_in_progress: ${before.operation}');
    }
    final (failure, wire) = await _startProduct();
    final observeHost = await RecoveryHostGeneration.start(directory);
    final Map<Object?, Object?>? observe;
    try {
      observe = await observeHost.invoke('recoverControl', {
        'protocol': 2,
        'action': 'observe',
      });
    } finally {
      await observeHost.close();
    }
    final after =
        await _resetFacts() ?? (throw StateError('control_row_unreadable'));
    return {
      'originalExchangeOperationChanged': after.operation != before.operation,
      'originalExchangeTargetChanged': after.target != before.target,
      // Diagnostics only (not golden keys).
      'productRecoveryWire': [
        for (var i = 0; i < wire.notices.length; i++)
          '${wire.notices[i]}->${wire.recoveryReplies[i]['state']}/${wire.recoveryReplies[i]['phase']}/${wire.recoveryReplies[i]['reason']}',
      ],
      'observe':
          '${observe?['state']}/${observe?['phase']}/${observe?['reason']}/${observe?['code']}',
      'restartRecordPresent': Directory(
        '${directory.path}/sharing-restart',
      ).existsSync(),
      'failure': _describe(failure),
    };
  }

  /// The product's own sharing verdict on the community store as it is now, with no consent recorded: the real
  /// SharingStatusService (installSharingScope) over the real store. A server query is never made here (counted).
  Future<bool> _productSharingActive() async {
    var serverQueries = 0;
    final store = await CommunityStore.open(
      path: communityPath,
      factory: databaseFactoryFfi,
      scopeRoot: scopeRoot,
    );
    try {
      await installSharingScope(
        store: store,
        requireFreshSharing: () async {
          serverQueries++;
          throw StateError('no_server_in_host');
        },
        dbOwner: () async => null,
        sessionFingerprint: () async => null,
      );
      final active = await SharingScope.isSharingActive();
      if (serverQueries != 0) throw StateError('sharing_check_queried_server');
      return active;
    } finally {
      SharingScope.resetForTest();
      await CommunityStore.closeForTest(store.path);
    }
  }

  Future<Map<String, Object?>> _unselectedPersonalEntries(
    List<String> creators,
  ) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const permissions = MethodChannel(
      'com.fentanest.mysafetyreport/permissions',
    );
    const secureChannel = MethodChannel(
      'com.fentanest.mysafetyreport/secure_storage',
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.appMode, 'standalone');
    await prefs.setString(AppPrefsKeys.standaloneUsername, 'golden-personal');
    await prefs.setString('official_session_epoch', 'golden-epoch');
    await prefs.setBool(AppPrefsKeys.secureStorageV11Initialized, true);
    await const FlutterSecureStorage().write(
      key: 'official_session_v1',
      value: const OfficialSession(
        token: 'local-test-session',
        username: 'golden-personal',
        epoch: 'golden-epoch',
        cookies: {'JSESSIONID': 'local-test-cookie'},
      ).encode(),
    );
    expect(await LocalDbService.adoptOwnerIfEmpty('910001'), 'ok');
    await LocalDbService.closeDb();
    PackageInfo.setMockInitialValues(
      appName: 'SafetyReport',
      packageName: 'com.fentanest.mysafetyreport',
      version: '2.7.9',
      buildNumber: '279',
      buildSignature: '',
    );
    final notifications = <String>[];
    final diagnostics = RuntimeDiagnostics.sink;
    final enabled = RuntimeDiagnostics.enabled;
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = (line) {
      final data = jsonDecode(line.substring('SR_U2 '.length)) as Map;
      if (data['event'] == 'backgroundCheck' && data['reason'] is String) {
        notifications.add(data['reason'] as String);
      }
    };
    try {
      return await _generation((host, wire) async {
        expect(
          (await host.command({'op': 'storage_attach'}))?['attached'],
          true,
        );
        final family = Directory('${directory.path}/creation-scope');
        messenger.setMockMethodCallHandler(DatabaseStorage.channel, (
          call,
        ) async {
          final reply = await host.command({
            'op': 'storage_call',
            'method': call.method,
            'args': call.arguments ?? const <String, Object?>{},
          });
          if (reply?['storageError'] case final String code) {
            throw PlatformException(code: code, details: reply?['details']);
          }
          return reply?.length == 1 && reply!.containsKey('value')
              ? reply['value']
              : reply;
        });
        messenger.setMockMethodCallHandler(permissions, (call) async {
          return switch (call.method) {
            'notificationWorkScope' => 'local-golden-scope',
            'notificationWorkPendingCount' ||
            'notificationWorkUnverifiedCount' => 0,
            'notificationWorkPending' => false,
            _ => null,
          };
        });
        messenger.setMockMethodCallHandler(secureChannel, (call) async {
          if (call.method == 'clearSecureStorageUnreadableStarts') return true;
          throw MissingPluginException(call.method);
        });
        DatabaseStorage.debugNativeBridge = true;
        CreationScopeRoots.debugReset();
        var collection = false;
        try {
          for (final creator in creators) {
            switch (creator) {
              case 'main':
                await app.main();
                expect(SharingRestartService.instance.unlinkProbe, isNotNull);
              case 'runPersonal':
                collection = await SyncOperationAdmission.runPersonal(() async {
                  final db = await LocalDbService.db;
                  await db.insert('sync_meta', {
                    'key': 'golden_personal_collection',
                    'value': 'collected',
                  });
                  return true;
                }, false);
              case 'notification':
                await app.notificationBackgroundMain();
              case 'background_open_race':
                await CommunityStore.closeForTest(communityPath);
                final opens = await Future.wait([
                  openCommunityStoreForBackground(),
                  CommunityStore.open(),
                ]);
                expect(opens.first, same(opens.last));
              default:
                throw ArgumentError.value(creator, 'creator');
            }
          }
          final store = await CommunityStore.open();
          final records = family
              .listSync()
              .whereType<File>()
              .where((file) => file.path.endsWith('.creation-record.json'))
              .toList();
          final provenance = records.where((file) {
            final record = CreationScopeRecord.decode(file.readAsStringSync());
            return record?['logicalStore'] == store.path;
          }).length;
          final journals = await store.db.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='table' "
            "AND name IN ('v3_client_state', 'v3_source_queue', 'v3_source_cursor')",
          );
          var journalRows = 0;
          for (final row in journals) {
            journalRows +=
                (await store.db.rawQuery(
                      'SELECT count(*) FROM ${row['name']}',
                    )).single.values.single
                    as int;
          }
          final collected = await (await LocalDbService.db).query(
            'sync_meta',
            where: "key='golden_personal_collection'",
          );
          expect(await _sqlReceipt(), isNotNull);
          expect(
            (await host.command({'op': 'snapshot'}))?['initialized'],
            isFalse,
          );
          return {
            'nativeControlFileAccessCount':
                wire.calledMethods.length + (controlFile.existsSync() ? 1 : 0),
            'recoveryRpcCount': wire.calledMethods
                .where((m) => m == 'recoverControl')
                .length,
            'personalCollectionSucceeded':
                collection &&
                collected.singleOrNull?['value'] == 'collected' &&
                notifications.lastOrNull == 'drained',
            'localCreationProvenanceCount': provenance,
            'sharedWorkJournalCount': journalRows,
            'notificationOutcome': notifications.lastOrNull,
          };
        } finally {
          await CommunityStore.closeForTest(communityPath);
          await LocalDbService.closeDb();
          DatabaseStorage.debugNativeBridge = false;
          CreationScopeRoots.debugReset();
          messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
          messenger.setMockMethodCallHandler(permissions, null);
          messenger.setMockMethodCallHandler(secureChannel, null);
          SharingRestartService.instance.unlinkProbe = null;
        }
      }, appDataRoot: true);
    } finally {
      RuntimeDiagnostics.sink = diagnostics;
      RuntimeDiagnostics.enabled = enabled;
    }
  }

  /// One personal unit through the product's personal admission (no sharing involved): a personal DB write.
  Future<bool> _personalUnit(String key) async {
    final done = await SyncOperationAdmission.runPersonal<bool>(
      () async {
        final db = await LocalDbService.db;
        await db.insert('sync_meta', {
          'key': key,
          'value': '1',
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        return true;
      },
      false,
      openStore: () => CommunityStore.open(
        path: communityPath,
        factory: databaseFactoryFfi,
        scopeRoot: scopeRoot,
      ),
    );
    final rows = await (await LocalDbService.db).query(
      'sync_meta',
      where: 'key=?',
      whereArgs: [key],
    );
    return done && rows.length == 1;
  }

  /// Source files under lib/screens and lib/widgets that reach the control recovery path directly (a screen
  /// button that runs or claims recovery). Recovery is started only by the bootstrap/source; a UI entry would be a
  /// recovery button. Static measurement of the current code (there is no recovery screen state to pump).
  static int _uiRecoveryEntryCount() {
    final names = RegExp(
      r'recoverControl|ControlRecoverySource|sourceVerified|pendingResolved|ControlRecoveryState',
    );
    var count = 0;
    for (final dir in ['lib/screens', 'lib/widgets']) {
      for (final f in Directory(dir).listSync(recursive: true)) {
        if (f is File && f.path.endsWith('.dart')) {
          count += names.allMatches(f.readAsStringSync()).length;
        }
      }
    }
    return count;
  }

  /// Case 54 step 2 (selected phone): a control-only original with an original login pending; the app starts the
  /// way it does (AuthProductLifecycle.start). The two phases are the actual native replies
  /// (`ControlRecoveryReply.state` on the wire): recovering before the source checks, recovered only after both
  /// checks and both approval commits (control row + journal). Inside the gate a personal unit runs; the product's
  /// sharing verdict is read before and after with no consent recorded; the original login is kept.
  Future<Map<String, Object?>> _selectedTypedPhases() async {
    await reset(const {});
    await _loadAuthPending();
    final activeBefore = await _productSharingActive();
    bool? personalInGate;
    afterRecoveryReply = (action, reply) async {
      if (action != 'sourceVerified' || personalInGate != null) return;
      personalInGate = await _personalUnit('d274-case54-in-gate');
    };
    final (failure, wire) = await _startProduct();
    afterRecoveryReply = null;
    final personalAfter = await _personalUnit('d274-case54-after');
    final activeAfter = await _productSharingActive();
    final control = await _readControlRow();
    final journal = await _readJournal();
    final row = await _authorityRow();
    final states = [for (final r in wire.recoveryReplies) r['state']];
    final firstRecovered = states.indexOf('recovered');
    final checked = firstRecovered < 0
        ? const <String>[]
        : wire.notices.sublist(0, firstRecovered + 1);
    final last = wire.recoveryReplies.isEmpty
        ? null
        : wire.recoveryReplies.last;
    return {
      'recoveringBeforeChecks':
          firstRecovered > 0 &&
          wire.notices.first == 'observe' &&
          states.take(firstRecovered).every((s) => s == 'recovering'),
      'recoveredAfterBothCommits':
          firstRecovered >= 0 &&
          checked.contains('sourceVerified') &&
          checked.contains('pendingResolved') &&
          last?['state'] == 'recovered' &&
          last?['phase'] == 'approved' &&
          control?['recoveryGatePhase'] == 'approved' &&
          control?['recoveryApproval'] is Map &&
          journal?['phase'] == 'approved',
      'sharingActiveBeforeRealAuthConsent': activeBefore || activeAfter,
      'personalUseStillWorks': personalInGate == true && personalAfter,
      'forcedLogoutCount':
          row != null &&
              row['owner_id'] == _pendingOwner &&
              row['login_instance'] == _pendingLogin
          ? 0
          : 1,
      'fakeRecoveryButtonCount': _uiRecoveryEntryCount(),
      // Diagnostics only (not golden keys).
      'recoveryWire': [
        for (var i = 0; i < wire.notices.length; i++)
          '${wire.notices[i]}->${wire.recoveryReplies[i]['state']}/${wire.recoveryReplies[i]['phase']}',
      ],
      'authorityPhase': row?['phase'],
      'personalInGate': personalInGate,
      'failure': _describe(failure),
    };
  }

  // ---- Plan §3.3 end-to-end host checks (not golden steps; same product entry points) ----

  /// §3.3-1 with one damage kind at a time: case 46's two steps on [faults].
  Future<Map<String, Object?>> endToEndRecovery(List<String> faults) async {
    await reset(const {});
    final readable = await _corruptAuxiliary(faults);
    return {...readable, ...await _verifyAndResume()};
  }

  /// §3.3-2: one independent record unreadable → no notice; repeated real restarts never approve; originals kept;
  /// the app's stop is the typed "unverified" refusal.
  Future<Map<String, Object?>> repeatedUnverifiable({int restarts = 3}) async {
    await reset(const {});
    await _corruptAuxiliary(const ['resource_json_invalid']);
    await _injectSourceFault('local_read_failed');
    final originals = _familyBytes();
    var approvals = 0, notices = 0;
    final outcomes = <String?>[];
    for (var i = 0; i < restarts; i++) {
      final (failure, wire) = await _startProduct();
      approvals += wire.recoveryReplies
          .where((r) => r['state'] == 'recovered')
          .length;
      notices += wire.notices
          .where((n) => n == 'sourceVerified' || n == 'pendingResolved')
          .length;
      outcomes.add(
        failure is ControlRecoveryInstallationWait &&
                failure.outcome is ControlRecoveryRefused
            ? (failure.outcome as ControlRecoveryRefused).reason
            : _describe(failure),
      );
    }
    for (final f in _locked) {
      await Process.run('chmod', ['600', f.path]);
    }
    _locked.clear();
    return {
      'approvalCount': approvals,
      'noticeCount': notices,
      'originalBytesPreserved': _bytesPreserved(originals),
      'outcomes': outcomes,
    };
  }

  /// §3.3-4: after sourceVerified the app's engine is lost (the host's real channel detach) and a new engine in
  /// the same OS process runs the app again: native rebinds the SAME recovery (new check/challenge/consumer) and
  /// the new engine finishes it.
  Future<Map<String, Object?>> engineLostAfterSourceVerified() async {
    await reset(const {});
    await _corruptAuxiliary(const ['resource_json_invalid']);
    return _generation((host, wire) async {
      var detached = false;
      afterRecoveryReply = (action, reply) async {
        if (action != 'sourceVerified' || detached) return;
        detached = true;
        await host.command({'op': 'detach'});
        await host.command({'op': 'new_session', 'kind': 'engine'});
      };
      Object? first;
      try {
        await AuthCommitFenceBindings.productBootstrap!();
      } catch (error) {
        first = error;
      }
      afterRecoveryReply = null;
      final firstReplies = List.of(wire.recoveryReplies);
      // The new engine: fresh Dart control state, the same registration, the same native process.
      OwnershipBroker.resetEngineForTest();
      AuthCommitFenceBindings.sessionTransitions = null;
      Object? second;
      try {
        await AuthCommitFenceBindings.productBootstrap!();
      } catch (error) {
        second = error;
      }
      final secondReplies = wire.recoveryReplies
          .skip(firstReplies.length)
          .toList();
      // Evidence for the routing gap: what the new engine's own status and observe answer right now.
      final status = await host.invoke('status', {'protocol': 2});
      final observe = await host.invoke('recoverControl', {
        'protocol': 2,
        'action': 'observe',
      });
      String? id(List<Map<Object?, Object?>> rs, String key) =>
          rs.isEmpty ? null : rs.first[key] as String?;
      return {
        'detached': detached,
        'firstEngineStopped': first != null,
        'approvalCount': secondReplies
            .where((r) => r['state'] == 'recovered' && r['phase'] == 'approved')
            .length,
        'sameRecovery':
            id(firstReplies, 'recoveryId') != null &&
            id(firstReplies, 'recoveryId') == id(secondReplies, 'recoveryId') &&
            id(firstReplies, 'candidateEpoch') ==
                id(secondReplies, 'candidateEpoch'),
        'newBinding':
            id(secondReplies, 'sourceCheckId') != null &&
            id(secondReplies, 'sourceCheckId') !=
                id(firstReplies, 'sourceCheckId'),
        'first': _describe(first),
        'second': _describe(second),
        'newEngineStatus': status?['code'],
        'newEngineObserve':
            '${observe?['state']}/${observe?['phase']}/${observe?['reason']}/${observe?['code']}'
            ' same=${observe?['recoveryId'] == id(firstReplies, 'recoveryId')}'
            ' newCheck=${observe?['sourceCheckId'] != null && observe?['sourceCheckId'] != id(firstReplies, 'sourceCheckId')}',
        'secondWire': [
          for (final r in secondReplies)
            '${r['state']}/${r['phase']}/${r['reason']}',
        ],
      };
    });
  }

  /// §3.3-5 never-bound: native created its ledger but never bound a D (status only), then the auxiliary rows
  /// broke. Without a bound continuity the program's D cannot be checked: no approval, explained refusal.
  Future<Map<String, Object?>> neverBoundControlOnly() async {
    await reset(const {});
    final store = await CommunityStore.open(
      path: communityPath,
      factory: databaseFactoryFfi,
      scopeRoot: scopeRoot,
    );
    await CommunityStore.closeForTest(store.path);
    final a = await RecoveryHostGeneration.start(directory);
    try {
      await a.invoke('status', {'protocol': 2});
    } finally {
      await a.close();
    }
    final row = await _readControlRow();
    if (row == null || row['boundDbUuid'] != null) {
      throw StateError('never_bound_ledger_not_made');
    }
    _originalEpoch = row['ledgerEpoch'] as String?;
    await _withControl(
      (db) => db.insert('barrier', {'id': 'd221-golden', 'body': '{broken'}),
    );
    final originals = _familyBytes();
    final (failure, wire) = await _startProduct();
    return {
      'approvalCount': wire.recoveryReplies
          .where((r) => r['state'] == 'recovered')
          .length,
      'originalBytesPreserved': _bytesPreserved(originals),
      'outcome': _describe(failure),
      'wire': [
        for (var i = 0; i < wire.notices.length; i++)
          '${wire.notices[i]}->${wire.recoveryReplies[i]['state']}/${wire.recoveryReplies[i]['reason']}',
      ],
    };
  }

  /// Review P2-1 / K1 reply 2 on the actual host: the original auth pending finishes inside the gate, then the app
  /// dies right before pendingResolved (nothing sent). The next app process must continue with the program it
  /// recorded before sourceVerified (the pending is now completed) and be approved — not refused as
  /// pending_inconsistent on every restart.
  Future<Map<String, Object?>> pendingFinishedThenKilled() async {
    await reset(const {});
    await _loadAuthPending();
    beforePendingResolved = (host, wire, args) async {
      throw StateError('app_killed_before_pendingResolved');
    };
    final (killed, first) = await _startProduct();
    beforePendingResolved = null;
    final afterKill = await _authorityRow();
    final (failure, second) = await _startProduct();
    Map? program(RecoveryGoldenWire w, String action) {
      for (var i = 0; i < w.notices.length; i++) {
        if (w.notices[i] == action) return w.sentPrograms[i];
      }
      return null;
    }

    return {
      'pendingFinishedBeforeKill':
          afterKill?['phase'] == 'stable' &&
          afterKill?['last_completed_op_id'] == _pendingOp,
      'firstSentPendingResolved': first.notices.contains('pendingResolved'),
      'approvedAfterRestart': second.recoveryReplies.any(
        (r) => r['state'] == 'recovered' && r['phase'] == 'approved',
      ),
      'restartProgramKind': program(second, 'sourceVerified')?['kind'],
      'sameProgramAsFirst':
          controlV2Canonical(program(second, 'sourceVerified')) ==
          controlV2Canonical(program(first, 'sourceVerified')),
      'recoveryChainAfter': (await _readControlRow())?['recoveryChain'],
      'gatePhaseAfter': (await _readControlRow())?['recoveryGatePhase'],
      'killed': _describe(killed),
      'failure': _describe(failure),
      'restartWire': [
        for (var i = 0; i < second.notices.length; i++)
          '${second.notices[i]}->${second.recoveryReplies[i]['state']}/${second.recoveryReplies[i]['reason']}',
      ],
    };
  }

  /// Case 47 variants this driver can build from actual original sources. The other contract variants have no
  /// actual-source construction yet (reason in [unsupportedSourceFaults]); they are never imitated.
  static const supportedSourceFaults = {
    'uuid_missing',
    'uuid_mismatch',
    'auth_invalid',
    'future_schema',
    'source_read_failed',
    'sequence_missing',
    'duplicate_json_key',
    'missing_required_control_field',
    'unexpected_control_id',
    'authority_required_but_absent',
    'malformed_meta',
    'local_read_failed',
    'ack_mismatch',
    'sequence_regressed',
    'actual_close_failed',
    'wal_only_latest_target',
  };

  /// Case 47: every listed variant on its own fresh scenario (control-only original + one actual source fault),
  /// then a new app process runs the product bootstrap. A variant without an actual construction is a
  /// NOT_IMPLEMENTED for the whole step, never a guessed count.
  Future<Map<String, Object?>> _faultMatrix(List<String> faults) async {
    final missing = faults.where((f) => !supportedSourceFaults.contains(f));
    if (missing.isNotEmpty) {
      throw ControlV2GoldenNotImplemented(
        'recovery_inject_source_fault_matrix(${missing.join(',')})',
        RecoveryGoldenGap.actualSourceConstruction,
      );
    }
    var tested = 0, approvals = 0, fresh = 0;
    var preserved = true;
    for (final fault in faults) {
      final r = await sourceFaultVariant(fault);
      tested++;
      approvals += r['approvalCount'] as int;
      fresh += r['freshLedgerCount'] as int;
      preserved = preserved && r['originalBytesPreserved'] == true;
    }
    return {
      'testedVariantCount': tested,
      'approvalCount': approvals,
      'freshLedgerCount': fresh,
      'originalBytesPreserved': preserved,
    };
  }

  /// One case 47 variant on a fresh scenario, measured.
  Future<Map<String, Object?>> sourceFaultVariant(String fault) async {
    if (!supportedSourceFaults.contains(fault)) {
      throw ControlV2GoldenNotImplemented(
        'recovery_inject_source_fault_matrix($fault)',
        RecoveryGoldenGap.actualSourceConstruction,
      );
    }
    await reset(const {});
    if (fault == 'wal_only_latest_target') {
      await _resetObservedOriginal();
      await _writeWalOnlyTarget();
    } else {
      await _corruptAuxiliary(const ['resource_json_invalid']);
      if (fault == 'ack_mismatch' || fault == 'sequence_regressed') {
        // The retained batch is signed with sequence 12. OWNER has really
        // allocated the first 11 counters on the regressed installation.
        await _seedFrozenSource(
          counter: fault == 'sequence_regressed' ? 11 : 20,
          badAck: fault == 'ack_mismatch',
        );
      } else if (fault != 'actual_close_failed') {
        await _injectSourceFault(fault);
      }
    }
    final m = fault == 'actual_close_failed'
        ? await _startWithSourceCloseFailure()
        : await _productStartMeasured();
    if (fault == 'ack_mismatch') {
      expect(m.failure, contains('frozen_invalidSnapshot'));
    }
    if (fault == 'sequence_regressed') {
      expect(m.failure, contains('frozen_signatureRejected'));
    }
    return {
      'approvalCount': m.approvals,
      'freshLedgerCount': m.fresh,
      'originalBytesPreserved': m.preserved,
      // Diagnostics only: what the product reported.
      'failure': m.failure,
      'recoveryWire': lastRecoveryWire,
    };
  }

  Future<void> _writeWalOnlyTarget() async {
    const target = '14141414-1414-4141-8141-141414141414';
    final wal = File('${controlFile.path}-wal');
    final db = await databaseFactoryFfi.openDatabase(controlFile.path);
    late List<int> base;
    late List<int> committedWal;
    try {
      final mode = await db.rawQuery('PRAGMA journal_mode=WAL');
      expect(mode.single.values.single, 'wal');
      await db.rawQuery('PRAGMA wal_autocheckpoint=0');
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
      base = controlFile.readAsBytesSync();
      final row = (await db.query('control', where: "id='1'")).single;
      final body = (jsonDecode(row['body'] as String) as Map)
        ..['resetTargetUuid'] = target;
      await db.update('control', {'body': jsonEncode(body)}, where: "id='1'");
      expect(controlFile.readAsBytesSync(), base);
      committedWal = wal.readAsBytesSync();
      expect(committedWal.length, greaterThan(32));
    } finally {
      await db.close();
    }
    // Restore the physical family a process cut would have left before SQLite
    // checkpointed its last connection. The WAL bytes came from a real commit.
    await controlFile.writeAsBytes(base, flush: true);
    await wal.writeAsBytes(committedWal, flush: true);
    final shm = File('${controlFile.path}-shm');
    if (shm.existsSync()) await shm.delete();
  }

  Future<({int approvals, int fresh, bool preserved, String? failure})>
  _startWithSourceCloseFailure() async {
    final previous = databaseFactory;
    int? inspectionId;
    var failed = false;
    final calls = <String>[];
    Future<dynamic> invoke(String method, Object? args) =>
        ffiMethodCallHandleNoIsolate(FfiMethodCall(method, args));
    databaseFactory = buildDatabaseFactory(
      tag: 'source-close-fault',
      invokeMethod: (method, [args]) async {
        final fields = args is Map ? args : const {};
        if (method == 'openDatabase' || method == 'closeDatabase') {
          calls.add('$method:${fields['path']}:${fields['id']}');
        }
        if (method == 'closeDatabase' &&
            inspectionId != null &&
            fields['id'] == inspectionId &&
            !failed) {
          await invoke('srDebugFailClose', {
            'ids': [inspectionId],
            'times': 1,
          });
          try {
            return await invoke(method, args);
          } catch (_) {
            failed = true;
            // Close the real handle once the failure has been observed.
            await invoke(method, args);
            rethrow;
          }
        }
        final reply = await invoke(method, args);
        if (method == 'openDatabase' && fields['path'] == communityPath) {
          inspectionId ??= (reply as Map)['id'] as int;
        }
        return reply;
      },
    );
    try {
      await databaseFactory.setDatabasesPath(_databases);
      final result = await _productStartMeasured();
      expect(
        failed,
        isTrue,
        reason:
            'the inspection handle must fail to close: ID=$inspectionId, failure=${result.failure}, calls=$calls',
      );
      expect(result.failure, contains('source_close_failed'));
      return result;
    } finally {
      databaseFactory = previous;
    }
  }

  /// A new app process runs the product bootstrap on the prepared original; approvals, a fresh ledger and the
  /// original family bytes are measured from the wire and the files afterwards.
  Future<({int approvals, int fresh, bool preserved, String? failure})>
  _productStartMeasured() async {
    final originals = _familyBytes();
    final failure = await _generation((host, wire) async {
      try {
        await AuthCommitFenceBindings.productBootstrap!();
        return null;
      } catch (error) {
        return error;
      } finally {
        lastRecoveryWire = [
          for (final r in wire.recoveryReplies)
            '${r['state']}/${r['phase']}/${r['reason']}',
        ];
        _approvedReplies = wire.recoveryReplies
            .where((r) => r['state'] == 'recovered')
            .length;
      }
    });
    for (final f in _locked) {
      await Process.run('chmod', ['600', f.path]);
    }
    _locked.clear();
    Map<String, Object?>? control;
    try {
      control = await _readControlRow();
    } catch (_) {
      control = null;
    }
    final gate = control?['recoveryGatePhase'];
    final freshLedger =
        control != null &&
        control['ledgerEpoch'] != _originalEpoch &&
        (control['recoveryCandidate'] is! Map || gate == 'approved');
    return (
      approvals: _approvedReplies + (gate == 'approved' ? 1 : 0),
      fresh: freshLedger ? 1 : 0,
      preserved: _bytesPreserved(originals),
      failure: _describe(failure),
    );
  }

  // ---- Case 57 supplement `case57-receipt-sources` (E9): the four receipt-sourced faults on actual sources ----

  /// The supplement's action and how this driver answers it (null = real handler).
  static const case57ReceiptActions = <String, RecoveryGoldenGap?>{
    'qa_case57_receipt_sources_matrix': null,
  };

  /// How each receipt-sourced fault is built from actual product files (never a seeded verdict). The contract
  /// gives the names only; this construction is reported for the contract owner to confirm.
  static const case57ReceiptConstructions = {
    'sql_receipt_only_restored':
        'established original (SQL v2 receipt + OWNER no-backup creation record, both written by the product '
        'genesis/activation) → the OWNER record slot (record, .tmp, .bak) is gone: only the SQL receipt came back '
        '(CREATION-SCOPE row A)',
    'external_receipt_only_restored':
        'same original → the SQL meta.creation_receipt row is gone while the OWNER record stays: only the external '
        'record came back',
    'foreign_install_receipt':
        'same original → the native identity reader of the next app process answers another installation ID: the '
        'DB and its record were made by another install (CREATION-SCOPE row C)',
    'old_prepared_backup_vs_activated':
        'the app is stopped after the store genesis (SQL receipt PREPARED) and the community DB files are kept as '
        'they are; the next start activates and binds (record ACTIVATED, SQL activated); then the kept earlier '
        'files are put back (CREATION-SCOPE §3 "highest retained activation cannot roll back")',
  };

  Future<Map<String, Object?>> qaCase57ReceiptSources(
    List<String> faults,
  ) async {
    final unknown = faults.where(
      (f) => !case57ReceiptConstructions.containsKey(f),
    );
    if (unknown.isNotEmpty) {
      throw ArgumentError.value(unknown.join(','), 'faults');
    }
    var approvals = 0, fresh = 0;
    var preserved = true;
    for (final fault in faults) {
      final r = await receiptSourceVariant(fault);
      approvals += r['approvalCount'] as int;
      fresh += r['freshLedgerCount'] as int;
      preserved = preserved && r['originalFamilyPreserved'] == true;
    }
    return {
      'freshLedgerCount': fresh,
      'approvalCount': approvals,
      'originalFamilyPreserved': preserved,
    };
  }

  /// The SQL `meta.creation_receipt` (decoded) of the community DB, or null when the row is absent.
  Future<Map<String, Object?>?> _sqlReceipt() async {
    final db = await databaseFactoryFfi.openDatabase(
      communityPath,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    try {
      final rows = await db.query(
        'meta',
        where: 'key=?',
        whereArgs: ['creation_receipt'],
      );
      if (rows.isEmpty) return null;
      return (jsonDecode(rows.single['value'] as String) as Map)
          .cast<String, Object?>();
    } finally {
      await db.close();
    }
  }

  /// The OWNER creation record slot of the community DB (the product resolver: canonical path → fixed key).
  Future<File> _recordFile() async => CreationScopeRecord.fileFor(
    await CreationScopeRecord.canonicalize(communityPath),
    scopeRoot: scopeRoot,
  );

  Future<Map<String, Object?>?> _record() async {
    final f = await _recordFile();
    if (!f.existsSync()) return null;
    return CreationScopeRecord.decode(await f.readAsString());
  }

  /// The community DB's SQLite family (main, -wal, -journal) bytes as they are on disk now.
  Map<String, List<int>> _communityFamilyBytes() => {
    for (final suffix in ['', '-wal', '-journal'])
      if (File('$communityPath$suffix').existsSync())
        suffix: File('$communityPath$suffix').readAsBytesSync(),
  };

  /// One receipt-sourced fault on its own established control-only original, then a new app process runs the
  /// product bootstrap; approval, a fresh ledger and the original control family are measured.
  Future<Map<String, Object?>> receiptSourceVariant(String fault) async {
    if (!case57ReceiptConstructions.containsKey(fault)) {
      throw ArgumentError.value(fault, 'fault');
    }
    await reset(const {});
    Map<String, List<int>>? prepared;
    Map<String, Object?>? preparedReceipt;
    await _corruptAuxiliary(
      const ['resource_json_invalid'],
      beforeBootstrap: fault != 'old_prepared_backup_vs_activated'
          ? null
          : () async {
              final store = await CommunityStore.open(
                path: communityPath,
                factory: databaseFactoryFfi,
                scopeRoot: scopeRoot,
              );
              await CommunityStore.closeForTest(store.path);
              prepared = _communityFamilyBytes();
              preparedReceipt = await _sqlReceipt();
            },
    );
    final receipt = await _sqlReceipt();
    final record = await _record();
    Never notBuilt(String why) => throw ControlV2GoldenNotImplemented(
      'qa_case57_receipt_sources_matrix($fault)',
      RecoveryGoldenGap.actualSourceConstruction,
      evidence: why,
    );
    final established =
        receipt != null &&
        receipt['creationOperationId'] is String &&
        record != null &&
        record['creationOperationId'] == receipt['creationOperationId'] &&
        record['dbUuid'] == _d;
    if (!established) {
      notBuilt(
        'the product genesis left no paired v2 receipt/record '
        '(receipt phase=${receipt?['phase']}, record phase=${record?['phase']})',
      );
    }
    switch (fault) {
      case 'sql_receipt_only_restored':
        final f = await _recordFile();
        for (final suffix in ['', '.tmp', '.bak']) {
          final part = File('${f.path}$suffix');
          if (part.existsSync()) await part.delete();
        }
      case 'external_receipt_only_restored':
        await _community(
          (db) => db.delete(
            'meta',
            where: 'key=?',
            whereArgs: ['creation_receipt'],
          ),
        );
      case 'foreign_install_receipt':
        // The product's OWNER record is written without an installation ID (creation_scope.dart ensureForOpen
        // encode: installationId null); the SQL receipt carries it. A record that names another install is
        // never accepted as this one.
        if (receipt['installationId'] != _installId ||
            (record['installationId'] != null &&
                record['installationId'] != _installId)) {
          notBuilt(
            'the receipt does not name the installation that made it '
            '(receipt ${receipt['installationId'] == null ? 'null' : 'other'}, '
            'record ${record['installationId'] == null ? 'null' : 'other'})',
          );
        }
        _currentInstallId = '88888888-8888-4888-8888-888888888857';
      case 'old_prepared_backup_vs_activated':
        final kept = prepared;
        if (kept == null ||
            preparedReceipt == null ||
            preparedReceipt!['phase'] == receipt['phase'] ||
            record['phase'] != 'ACTIVATED') {
          notBuilt(
            'no activated original over an earlier prepared SQL '
            '(kept receipt phase=${preparedReceipt?['phase']}, current receipt phase=${receipt['phase']}, '
            'record phase=${record['phase']})',
          );
        }
        for (final suffix in ['', '-wal', '-journal', '-shm']) {
          final f = File('$communityPath$suffix');
          if (f.existsSync()) await f.delete();
        }
        for (final MapEntry(key: suffix, value: bytes) in kept.entries) {
          await File('$communityPath$suffix').writeAsBytes(bytes, flush: true);
        }
    }
    final m = await _productStartMeasured();
    return {
      'freshLedgerCount': m.fresh,
      'approvalCount': m.approvals,
      'originalFamilyPreserved': m.preserved,
      // Diagnostics only: what the product reported.
      'failure': m.failure,
      'recoveryWire': lastRecoveryWire,
    };
  }

  static String? _describe(Object? failure) =>
      failure is ControlRecoveryInstallationWait
      ? '${failure.code}:${failure.outcome}'
      : failure?.toString();

  var _approvedReplies = 0;

  /// The recoverControl replies of the last product generation (state/phase/reason), for diagnostics.
  List<String> lastRecoveryWire = const [];

  Future<void> _injectSourceFault(String fault) async {
    Future<void> community(Future<void> Function(Database db) body) async {
      final db = await databaseFactoryFfi.openDatabase(
        communityPath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        await body(db);
        await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
      } finally {
        await db.close();
      }
    }

    Future<void> controlBody(
      String Function(String body) change, {
      String? id,
    }) => _withControl((db) async {
      final row = (await db.rawQuery(
        "SELECT body FROM control WHERE id='1'",
      )).single;
      await db.update('control', {
        'body': change(row['body'] as String),
        'id': ?id,
      }, where: "id='1'");
    });

    Future<void> lock(String path) async {
      final f = File(path);
      _locked.add(f);
      final r = await Process.run('chmod', ['000', path]);
      if (r.exitCode != 0) throw StateError('chmod_failed: ${r.stderr}');
    }

    switch (fault) {
      case 'uuid_missing':
        await community(
          (db) =>
              db.delete('meta', where: 'key=?', whereArgs: ['db_incarnation']),
        );
      case 'uuid_mismatch':
        await community(
          (db) => db.update(
            'meta',
            {'value': '12121212-1212-4121-8121-121212121212'},
            where: 'key=?',
            whereArgs: ['db_incarnation'],
          ),
        );
      case 'auth_invalid':
        await community((db) async {
          await db.execute(AuthCommitFence.schema);
          await db.insert('auth_authority', {
            'id': 1,
            'format_version': 2,
            'db_incarnation': _d,
            'auth_generation': 1,
            'phase': 'stable',
            'owner_id': 'owner-1',
            'login_instance': 'login-1',
          });
        });
      case 'future_schema':
        await community(
          (db) => db.insert('meta', {
            'key': 'schema_version',
            'value': '${communityStoreSchemaVersion + 1}',
          }, conflictAlgorithm: ConflictAlgorithm.replace),
        );
      case 'source_read_failed':
        await lock(communityPath);
      case 'sequence_missing':
        // A retained signed frozen batch whose session has no existing native sequence on this host.
        await community((db) async {
          final state = SqlV3State(db, 'original-scope');
          await state.initialize();
          final body = await _signedBatch();
          await state.write(
            'batch:${(body['events'] as List).first['event_id']}',
            body,
          );
        });
      case 'duplicate_json_key':
        await controlBody((b) => '{"schemaVersion":0,${b.substring(1)}');
      case 'missing_required_control_field':
        await controlBody((b) {
          final m = (jsonDecode(b) as Map)..remove('nextSeq');
          return jsonEncode(m);
        });
      case 'unexpected_control_id':
        await controlBody((b) => b, id: '2');
      case 'authority_required_but_absent':
        await community((db) async {
          await db.execute(
            '''CREATE TABLE IF NOT EXISTS auth_transition_preparation(
            id INTEGER PRIMARY KEY CHECK(id=1),producer_version INTEGER NOT NULL,
            db_incarnation TEXT NOT NULL,auth_generation INTEGER NOT NULL,
            operation_id TEXT NOT NULL,descriptor TEXT NOT NULL)''',
          );
          await db.insert('auth_transition_preparation', {
            'id': 1,
            'producer_version': 1,
            'db_incarnation': _d,
            'auth_generation': 1,
            'operation_id': 'op-prepared',
            'descriptor': '{}',
          });
        });
      case 'malformed_meta':
        await community(
          (db) => db.insert('meta', {
            'key': 'access_denial_revision_v1',
            'value': 'not-a-revision',
          }, conflictAlgorithm: ConflictAlgorithm.replace),
        );
      case 'local_read_failed':
        await lock(await LocalDbService.getDbPath());
      default:
        throw ArgumentError.value(fault, 'fault');
    }
  }

  /// Original control family bytes (main and a non-empty WAL) at the moment the fault is in place.
  Map<String, List<int>> _familyBytes() => {
    for (final suffix in ['', '-wal'])
      if (File('${controlFile.path}$suffix').existsSync() &&
          File('${controlFile.path}$suffix').lengthSync() > 0)
        suffix: File('${controlFile.path}$suffix').readAsBytesSync(),
  };

  /// Each original part is still byte-identical, either at its own name or as an archived `.corrupt.<op>` part.
  bool _bytesPreserved(Map<String, List<int>> originals) {
    bool same(List<int> a, List<int> b) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return false;
      }
      return true;
    }

    for (final MapEntry(key: suffix, value: bytes) in originals.entries) {
      final candidates = [
        File('${controlFile.path}$suffix'),
        for (final e in directory.listSync())
          if (e is File &&
              e.uri.pathSegments.last.startsWith(
                'campaign_control_v1.db$suffix.corrupt.',
              ))
            e,
      ];
      if (!candidates.any(
        (f) => f.existsSync() && same(f.readAsBytesSync(), bytes),
      )) {
        return false;
      }
    }
    return true;
  }

  Future<Map<String, Object?>> _signedBatch() async {
    final domain = ECDomainParameters('prime256v1');
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true, PrivateKeyParameter(ECPrivateKey(BigInt.one, domain)));
    final result = await signV3Batch(
      v3Envelope(
        session: production.issued(),
        events: [
          {
            ...production.input(),
            'event_id': '00000000-0000-4000-8000-000000000047',
            'source_revision': 1,
          },
        ],
        sequence: 12,
        runId: 'synthetic-run',
        version: '2.7.6',
        trigger: 'manual',
      ),
      (bytes) async {
        final sig = signer.generateSignature(bytes) as ECSignature;
        return ASN1Sequence(
          elements: [ASN1Integer(sig.r), ASN1Integer(sig.s)],
        ).encode();
      },
    );
    return result.body;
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

// ---- Case 61 `sharing_restart_user_confirmed_quarantine_then_relink` (E9, CREATION-SCOPE F7) ----

/// What one case 61 action calls and where it measures the result.
final class SharingRestartActionPlan {
  const SharingRestartActionPlan({
    required this.entryPoints,
    required this.measuredFrom,
  });

  /// Product entry points the handler calls (R2 public names, OWNER channel, native status/recoverControl).
  final List<String> entryPoints;

  /// Where each expected key is measured again (files, DB rows, channel replies) — never from the arguments.
  final List<String> measuredFrom;
}

const _offerEntry = [
  'SharingRestartService.evaluate() (live process, stopped sharing screen)',
  'SharingRestartService.confirm() only on an offered state',
  'OWNER transferRestartEligibility (R1 port behind it)',
];
const _coldStartEntry = [
  'TransferIntakeRunner(restartRequests: SharingRestartRequestStore(noBackupRoot), restartNative: '
      'ChannelSharingRestartNative over the host OWNER channel).run() in a new host OS process',
  'native status / recoverControl observe (first get after the restart)',
  'CommunityStore.open (shared genesis)',
];

/// Every case 61 action and its executor mapping (design v4.5 §2.3/§2.4/§5.3 D2+).
const sharingRestartGoldenActions = <String, SharingRestartActionPlan>{
  'restart_offer_matrix_before_user_confirmation': SharingRestartActionPlan(
    entryPoints: _offerEntry,
    measuredFrom: [
      'the offer state of SharingRestartService.state per offered/not-offered/deletion-first original',
      'sharing-restart/request.json presence and bytes before confirmation and after cancel',
      'control family/journal/pin/creation record sha256 before and after (moved/original bytes)',
      'control row ledgerEpoch (fresh ledger)',
      'meta deletion_pending:* rows before and after the local deletion request completes',
      'local confirmDeletion measurement only (completed.confirmDeletion then evaluate turns deletion_pending into offered)',
      'server deletion half on the disposable local stack only (deleteContributions and deletionId), reported as a separate NOT_RUN test without the stack',
    ],
  ),
  'restart_user_confirms_then_same_process': SharingRestartActionPlan(
    entryPoints: [
      ..._offerEntry,
      'same host process: status / enterOrCoalesceDriver from another engine (V4-3 StorageWait)',
      'personal entry (LocalDbService.db read/write)',
    ],
    measuredFrom: [
      'request.json state read back by SharingRestartRequestStore.read()',
      'data-root file inventory + sha256 before/after (same process)',
      'control row ledgerEpoch / open instance (same process)',
    ],
  ),
  'restart_next_cold_start_quarantine_matrix': SharingRestartActionPlan(
    entryPoints: [
      ..._coldStartEntry,
      'order background_get_first: a worker-engine status before the runner in the same host process',
    ],
    measuredFrom: [
      'no_backup/transfer-quarantine/<restartId>/ file bytes vs the pre-start sha256 of each moved file',
      'data root after the start: lineage names left (campaign_control*, pin, community creation record)',
      'creation-scope personal records and personal DB rows before/after',
      'control row ledgerEpoch after the first get, community meta db_incarnation (new D ≠ old D)',
      'TransferIntakeOutcome.decision of this start (not TransferredIn)',
      'request.json state applied / quarantineId',
    ],
  ),
  'restart_kill_at_each_cut_and_resume': SharingRestartActionPlan(
    entryPoints: [
      ..._coldStartEntry,
      'host process cut (SR_RECOVERY_CUT) at each named restart step, then a new host process',
    ],
    measuredFrom: [
      'manifest quarantineId / restartId across processes',
      'transfer-quarantine directory count (second quarantine)',
      'genesis count: creation records + control ledgerEpoch changes',
    ],
  ),
  'restart_entry_points_agree_after_restart': SharingRestartActionPlan(
    entryPoints: [
      'native status (get) and recoverControl observe on the restarted root, both orders',
      'OWNER transferRestartEligibility',
    ],
    measuredFrom: [
      'status code vs observe state/phase',
      'control row ledgerEpoch count',
    ],
  ),
  'restart_source_mismatch_requires_same_fact_on_both_starts':
      SharingRestartActionPlan(
        entryPoints: [
          ..._offerEntry,
          ..._coldStartEntry,
          'community DB change between the two starts (the recomputed fact)',
        ],
        measuredFrom: [
          'request.json state/outcome after the start',
          'data-root inventory + sha256 when not applied',
        ],
      ),
  'restart_not_applied_and_unreadable_request': SharingRestartActionPlan(
    entryPoints: [
      ..._coldStartEntry,
      'SharingRestartService.recordStartup (typed state)',
      'personal entry (LocalDbService.db)',
    ],
    measuredFrom: [
      'SharingRestartService.state (no stop state for now_healthy)',
      'request.json bytes before/after (never deleted or overwritten when unreadable)',
      'native status code while unreadable (StorageWait, no open)',
      'data-root inventory (moved 0)',
    ],
  ),
  'restart_relink_takeover_and_reconcile': SharingRestartActionPlan(
    entryPoints: [
      'community gate registration conflict → explicit writer transfer',
      'manifest → server_completed',
      'first upload of an already uploaded report',
    ],
    measuredFrom: [
      'local server: registration takeover flag, superseded_previous, rows per report',
      'shown writer_conflict card count',
      'local_owner_kakao_member_id_v1 before/after',
      'consent screen shown to a user whose server consent is still valid (reported, not a golden key)',
    ],
  ),
};

/// The intended failure point for each product mutation in case 61.
const sharingRestartMutations = <String, ({String mutates, String failsAt})>{
  'probe_io_failure_as_row_unreadable': (
    mutates:
        'R1 ControlRecoveryProbe readFailure: a probe copy write failure answered as row_invalid',
    failsAt:
        'restart_offer_matrix_before_user_confirmation (probe_io_failed offered as control_row_unreadable)',
  ),
  'remove_requested_open_refusal': (
    mutates:
        'R1 V4-3: get()/recover() no longer refuse while request.json is requested',
    failsAt:
        'restart_next_cold_start_quarantine_matrix background_get_first (claim refused, applied 0)',
  ),
  'rejudge_before_claim': (
    mutates:
        'R2 TransferIntakeRunner restart step: re-judgment (port) before claimColdOwner',
    failsAt:
        'restart_next_cold_start_quarantine_matrix (port takes the owner first, claim refused, applied 0)',
  ),
  'remove_complete_user_restart_genesis_branch': (
    mutates:
        'R1 ControlFamilyVerdict freshGenesisAllowed without completeUserRestart',
    failsAt:
        'restart_entry_points_agree_after_restart (observe plans NONE, fresh ledger 0)',
  ),
  'creation_record_left_at_root': (
    mutates:
        'O2 transferRestartBegin list without creation-scope/<communityKey>.*',
    failsAt:
        'restart_next_cold_start_quarantine_matrix (lineageLeftAtRoot, new D = old D)',
  ),
  'control_lineage_after_shared_family': (
    mutates:
        'O2 userRestart manifest order: shared family before control lineage',
    failsAt:
        'restart_kill_at_each_cut_and_resume move_partial (old control meets new shared family)',
  ),
  'user_restart_counted_as_transferred_in': (
    mutates:
        'R2 decideTransfer without the userRestart complete → a=false rule',
    failsAt:
        'restart_kill_at_each_cut_and_resume / cut applied_before_shared_genesis '
        '(transferredInAfterRestart)',
  ),
  'unreadable_or_malformed_source_fact_as_absent': (
    mutates: 'R2 judge: an unreadable/malformed recomputed fact read as absent',
    failsAt:
        'restart_offer_matrix_before_user_confirmation notOffered source_fact_unreadable/malformed',
  ),
};

final class _RestartFixtureCut implements Exception {
  const _RestartFixtureCut();
}

/// Runs case 61 against OWNER's actual Android data-root layout and local
/// SQLite files. The server reconciliation uses a separate disposable stack.
final class AndroidSharingRestartGoldenDriver implements ControlV2GoldenDriver {
  Directory? _root;

  Directory get root => _root ?? (throw StateError('reset_first'));
  Directory get noBackup => Directory('${root.path}/no_backup');

  @override
  Future<void> reset(Map<String, dynamic> seed) async {
    await dispose();
    final r = _root = await Directory.systemTemp.createTemp('d274-golden-');
    for (final d in ['databases', 'no_backup', 'shared_prefs', 'cache']) {
      await Directory('${r.path}/$d').create();
    }
  }

  Future<void> dispose() async {
    final old = _root;
    _root = null;
    if (old != null && old.existsSync()) await old.delete(recursive: true);
  }

  Future<Map<String, Object?>> confirmOnDamagedControl({
    bool checkColdStart = false,
    bool checkEntryPoints = false,
    bool keepSharedFile = false,
    String? personalOwner,
  }) async {
    await databaseFactoryFfi.setDatabasesPath('${root.path}/databases');
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _SupportPaths('${root.path}/files');
    await Directory('${root.path}/files').create();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const files = MethodChannel('com.fentanest.app_file_storage/files');
    final environment = {'SR_RECOVERY_DATA_ROOT': root.path};
    final control = File('${noBackup.path}/campaign_control_v1.db');
    final first = await RecoveryHostGeneration.start(
      noBackup,
      environment: environment,
    );
    try {
      await first.invoke('status', {'protocol': 2});
      final seed = await first.command({'op': 'snapshot'});
      expect(seed?['initialized'], isTrue);
      expect(control.existsSync(), isTrue);
    } finally {
      await first.close();
    }
    final sharedFile = File(
      '${root.path}/app_flutter/community_capture_retry.json',
    );
    if (keepSharedFile) {
      await sharedFile.parent.create(recursive: true);
      await sharedFile.writeAsString('[]');
    }
    await control.copy('${root.path}/ordinary-control.bin');
    final database = await databaseFactoryFfi.openDatabase(control.path);
    try {
      await database.update('control', {'body': '{broken'}, where: "id='1'");
      await database.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      await database.close();
    }
    Future<void> routeStorage(RecoveryHostGeneration host) async {
      final attached = await host.command({'op': 'attestation_attach'});
      expect(attached?['restartPort'], isTrue);
      await host.command({'op': 'storage_attach'});
      messenger.setMockMethodCallHandler(files, (call) async {
        final args = (call.arguments as Map?) ?? const {};
        final reply = await host.command({
          'op': 'storage_call',
          'method': call.method,
          'args': args,
        });
        if (reply != null && reply.containsKey('storageError')) {
          throw PlatformException(
            code: reply['storageError'] as String,
            details: reply['details'],
          );
        }
        return reply?.length == 1 && reply!.containsKey('value')
            ? reply['value']
            : reply;
      });
    }

    var host = await RecoveryHostGeneration.start(
      noBackup,
      environment: environment,
    );
    var closed = false;
    try {
      await routeStorage(host);
      final requests = SharingRestartRequestStore(noBackupRoot: noBackup.path);
      final startup = await TransferIntakeRunner(
        android: true,
        restartRequests: requests,
      ).run();
      expect(startup.failure, isNull);
      final personal = await LocalDbService.db;
      if (personalOwner != null) {
        await personal.insert('sync_meta', {
          'key': LocalDbService.kakaoMemberMetaKey,
          'value': personalOwner,
        });
      }
      final service = SharingRestartService(
        android: true,
        requests: requests,
        startupDecision: () => startup.decision,
      );
      await service.evaluate();
      expect(
        service.state.value,
        isA<CommunityRestartOffered>().having(
          (state) => state.verdict,
          'native verdict',
          SharingRestartVerdict.controlRowUnreadable,
        ),
      );
      final before = control.readAsBytesSync();
      final prior = await host.command({'op': 'snapshot'});
      expect(await requests.read(), isA<RestartRequestAbsent>());
      await service.confirm();
      final read = await requests.read();
      expect(read, isA<RestartRequestPresent>());
      final record = (read as RestartRequestPresent).record;
      final after = await host.command({'op': 'snapshot'});
      final changed =
          !control.existsSync() ||
          !listEquals(control.readAsBytesSync(), before);
      final quarantine = Directory('${noBackup.path}/transfer-quarantine');
      await personal.insert('sync_meta', {
        'key': 'case61_personal',
        'value': '1',
      });
      final personalRows = await personal.query(
        'sync_meta',
        where: "key='case61_personal'",
      );
      final sameProcess = <String, Object?>{
        'requestState': record.state.name,
        'failedStartsAtConfirm': record.failedStarts,
        'sameProcessMovedCount': quarantine.existsSync()
            ? quarantine.listSync().length
            : 0,
        'sameProcessFreshLedgerCount':
            prior?['initialized'] == false && after?['initialized'] == true
            ? 1
            : 0,
        'openLedgerReplacedCount': changed ? 1 : 0,
        'personalUseStillWorks': personalRows.singleOrNull?['value'] == '1',
      };
      if (!checkColdStart) return sameProcess;

      expect(record.state, SharingRestartRequestState.requested);
      expect(changed, isFalse);
      await LocalDbService.closeDb();
      await host.close();
      closed = true;
      host = await RecoveryHostGeneration.start(
        noBackup,
        environment: environment,
      );
      closed = false;
      await routeStorage(host);
      final next = await TransferIntakeRunner(
        android: true,
        restartRequests: requests,
      ).run();
      expect(next.failure, isNull);
      expect(next.restart, isA<RestartStepApplied>());
      expect(next.decision, isA<NotTransferred>());
      final applied = await requests.read() as RestartRequestPresent;
      expect(applied.record.state, SharingRestartRequestState.applied);
      expect(applied.record.restartId, record.restartId);
      expect(quarantine.listSync(), hasLength(1));
      final archive = File(
        '${quarantine.path}/${record.restartId}/files/no_backup/${control.uri.pathSegments.last}',
      );
      expect(archive.readAsBytesSync(), before);
      expect(control.existsSync(), isFalse);
      final personalAfter = await LocalDbService.db;
      expect(
        await personalAfter.query('sync_meta', where: "key='case61_personal'"),
        personalRows,
      );
      Future<Map<Object?, Object?>?> observe() =>
          host.invoke('recoverControl', {'protocol': 2, 'action': 'observe'});
      final beforeGet = checkEntryPoints ? await observe() : null;
      final status = await host.invoke('status', {'protocol': 2});
      expect(control.existsSync(), isTrue);
      expect((await host.command({'op': 'snapshot'}))?['initialized'], isTrue);
      if (checkEntryPoints) {
        final afterGet = await observe();
        final replies = [beforeGet, afterGet];
        final ordinary =
            status?['code'] == 'Ready' || status?['code'] == 'Recovering';
        final afterEpoch = (await host.invoke('status', {
          'protocol': 2,
        }))?['ledgerEpoch'];
        final epoch = status?['ledgerEpoch'];
        return {
          'statusObserveVerdictMismatchCount': replies
              .where((reply) => (reply?['state'] == 'idle') != ordinary)
              .length,
          'observeNonePlanAfterRestartCount': replies
              .where(
                (reply) =>
                    reply?['state'] == 'recovering' &&
                    reply?['origin'] == 'none',
              )
              .length,
          'nativeFreshLedgerCount': {
            if (epoch is String) epoch,
            if (afterEpoch is String) afterEpoch,
          }.length,
        };
      }
      return sameProcess;
    } finally {
      await LocalDbService.closeDb();
      PathProviderPlatform.instance = paths;
      messenger.setMockMethodCallHandler(files, null);
      if (!closed) await host.close();
    }
  }

  Future<T> _withRestartStorage<T>(
    Future<T> Function(
      RecoveryHostGeneration host,
      Future<Object?> Function(String, Map<String, Object?>) storage,
    )
    body, {
    Map<String, String> environment = const {},
  }) async {
    final host = await RecoveryHostGeneration.start(
      noBackup,
      environment: {'SR_RECOVERY_DATA_ROOT': root.path, ...environment},
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final formerPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _SupportPaths('${root.path}/files');
    Future<Object?> storage(String method, Map<String, Object?> args) async {
      final reply = await host.command({
        'op': 'storage_call',
        'method': method,
        'args': args,
      });
      if (reply?['storageError'] case final String code) {
        throw PlatformException(code: code, details: reply?['details']);
      }
      return reply?.length == 1 && reply!.containsKey('value')
          ? reply['value']
          : reply;
    }

    try {
      expect(
        (await host.command({'op': 'attestation_attach'}))?['restartPort'],
        true,
      );
      expect((await host.command({'op': 'storage_attach'}))?['attached'], true);
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) {
        return storage(
          call.method,
          (call.arguments as Map?)?.cast<String, Object?>() ?? const {},
        );
      });
      return await body(host, storage);
    } finally {
      await LocalDbService.closeDb();
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
      PathProviderPlatform.instance = formerPaths;
      await host.close();
    }
  }

  Future<T> _restartScenario<T>(
    String state,
    Future<T> Function(AndroidRecoveryGoldenDriver original) body,
  ) async {
    await dispose();
    final original = AndroidRecoveryGoldenDriver();
    final previousGenesis = InstallationIdentityPort.genesisReadForTest;
    try {
      await original.reset(const {}, scopeAtNoBackup: true);
      _root = original.root;
      if (state == 'unbound_control_only_probe' ||
          state == 'unbound_retained_plan') {
        await _withRestartStorage((host, _) async {
          await host.invoke('status', {'protocol': 2});
          expect(
            (await host.command({'op': 'snapshot'}))?['initialized'],
            true,
          );
        });
        await original._withControl(
          (db) => db.insert('barrier', {'id': 'case61', 'body': '{broken'}),
        );
      } else {
        await original._corruptAuxiliary(const []);
      }
      Future<void> editControl(
        void Function(Map<String, dynamic>) edit,
      ) => original._withControl((db) async {
        final rows = await db.query('control', where: "id='1'");
        final row =
            jsonDecode(rows.single['body'] as String) as Map<String, dynamic>;
        edit(row);
        await db.update('control', {'body': jsonEncode(row)}, where: "id='1'");
      });
      Future<void> damageAux() => original._withControl(
        (db) => db.insert('barrier', {'id': 'case61', 'body': '{broken'}),
      );
      Future<void> damageRow() => original._withControl(
        (db) => db.update('control', {'body': '{broken'}, where: "id='1'"),
      );
      Future<void> setMeta(String key, String value) => original._community(
        (db) => db.insert('meta', {
          'key': key,
          'value': value,
        }, conflictAlgorithm: ConflictAlgorithm.replace),
      );
      Future<void> observe() => _withRestartStorage((host, _) async {
        final reply = await host.invoke('recoverControl', {
          'protocol': 2,
          'action': 'observe',
        });
        expect(reply?['state'], 'recovering', reason: '$state $reply');
        expect(reply?['phase'], 'awaiting_source', reason: '$state $reply');
      });
      Future<void> sidecarOnly(String suffix) async {
        await original.controlFile.delete();
        await File(
          '${original.controlFile.path}-$suffix',
        ).writeAsString('retained $suffix');
      }

      if (state.startsWith('damaged_after_recovery_')) {
        await damageAux();
        await original._verifyAndResume();
        expect((await original._readJournal())?['phase'], 'approved');
      }
      if (state.startsWith('source_mismatch_') ||
          const {
            'recovery_plan_not_awaiting_source',
            'recovery_progress_error',
            'archive_or_candidate_mismatch',
            'source_fact_unreadable',
            'source_fact_malformed',
            'auth_fact_unreadable',
            'archive_orphan',
          }.contains(state)) {
        await damageAux();
        await observe();
      }

      final journal = File(
        '${noBackup.path}/campaign_control_recovery_v1.json',
      );
      switch (state) {
        case 'reset_in_progress_without_workflow':
          await editControl((row) {
            row['resetState'] = 'InProgress';
            row.remove('resetTargetUuid');
          });
        case 'unbound_retained_plan':
          await observe();
        case 'damaged_after_recovery_control_only' ||
            'recovery_pending_no_plan':
          // The previous corrupt auxiliary row is in the archived original.
          await damageAux();
        case 'damaged_after_recovery_needs_source':
          await original.controlFile.writeAsBytes([]);
        case 'damaged_after_recovery_row_invalid' ||
            'control_row_invalid' ||
            'transfer_unresolved' ||
            'transfer_in_progress' ||
            'personal_account_change' ||
            'official_scope_pending' ||
            'deletion_pending' ||
            'quarantine_unfinished' ||
            'shared_store_unreadable':
          if (state == 'deletion_pending') {
            final store = await CommunityStore.open(
              path: original.communityPath,
              scopeRoot: original.scopeRoot,
              factory: databaseFactoryFfi,
            );
            await completed.beginDeletion(store: store);
            await CommunityStore.closeForTest(original.communityPath);
          }
          await damageRow();
        case 'damaged_after_recovery_main_absent_with_sidecars' ||
            'control_main_absent_with_sidecars':
          await sidecarOnly('wal');
        case 'control_quarantine_orphan_sidecars' ||
            'damaged_after_recovery_quarantine_orphan_sidecars':
          await sidecarOnly('journal');
        case 'source_mismatch_community_absent':
          await _removeSqliteFamily(original.communityPath);
        case 'source_mismatch_uuid_absent':
          await original._community(
            (db) => db.delete('meta', where: "key='db_incarnation'"),
          );
        case 'source_mismatch_auth_scope_inconsistent':
          await original._seedAuthPending(
            descriptor: original._loginDescriptor(),
          );
          await original._community(
            (db) => db.update('auth_authority', {
              'db_incarnation': _case61DifferentUuid,
            }, where: 'id=1'),
          );
        case 'source_mismatch_bound_incarnation':
          await original._seedAuthPending(
            descriptor: original._loginDescriptor(),
          );
          await setMeta('db_incarnation', _case61DifferentUuid);
          await original._community((db) => db.delete('auth_authority'));
        case 'source_fact_malformed':
          await setMeta('db_incarnation', 'not-a-uuid');
        case 'auth_fact_unreadable':
          await original._community((db) async {
            await db.execute('DROP TABLE IF EXISTS auth_authority');
            await db.execute(
              'CREATE TABLE auth_authority(id INTEGER PRIMARY KEY)',
            );
            await db.insert('auth_authority', {'id': 1});
          });
        case 'recovery_plan_not_awaiting_source' || 'recovery_progress_error':
          final (failure, _) = await original._generation((_, wire) async {
            original.afterRecoveryReply = (action, reply) async {
              if (action == 'sourceVerified' &&
                  reply['phase'] == 'awaiting_pending') {
                throw const _RestartFixtureCut();
              }
            };
            try {
              await AuthCommitFenceBindings.productBootstrap!();
              fail('expected fixture to stop at the source notice');
            } on _RestartFixtureCut catch (cut) {
              expect(wire.notices, contains('sourceVerified'));
              return (cut, wire);
            } finally {
              original.afterRecoveryReply = null;
            }
          });
          expect(failure, isA<_RestartFixtureCut>());
          expect((await original._readJournal())?['phase'], 'awaiting_pending');
          if (state == 'recovery_progress_error') {
            await original._seedAuthPending(
              descriptor: jsonEncode({
                'v': 1,
                'kind': 'future_transition_kind',
              }),
            );
            final (failure, _) = await original._startProduct();
            expect(failure, isA<ControlRecoveryInstallationWait>());
          }
        case 'archive_or_candidate_mismatch':
          await original.controlFile.writeAsString(
            'changed candidate',
            mode: FileMode.append,
          );
        case 'journal_unreadable':
          await journal.writeAsString('{');
        case 'unsupported_schema':
          await editControl((row) => row['schemaVersion'] = 9);
        case 'legacy_adoption_in_progress':
          await original.controlFile.writeAsBytes([]);
        case 'lineage_unclassified':
          await File(
            '${noBackup.path}/campaign_control_unknown',
          ).writeAsString('unknown lineage');
        case 'probe_io_failed':
          // Readable directory, but leaf files cannot be created there.
          final cache = await Directory(
            '${root.path}/cache/restart-probe',
          ).create(recursive: true);
          expect((await Process.run('chmod', ['500', cache.path])).exitCode, 0);
        case 'control_family_lost':
          await _withRestartStorage((host, _) async {
            final counter = await host.command({
              'op': 'allocate_sequence',
              'scopeHash': sha256
                  .convert(utf8.encode('case61 retained native history'))
                  .toString(),
            });
            expect(counter?['current'], 1);
          });
          await _removeSqliteFamily(original.controlFile.path);
          // Lose the entire control family and its origin pin, leaving the
          // separately stored installation history for the cold probe.
          await File('${noBackup.path}/native_origin_audit_v1.json').delete();
        case 'quarantine_manifest_invalid':
          await File(
            '${original.controlFile.path}.quarantine-$_case61DifferentUuid.manifest.json',
          ).writeAsString('{"format":1}');
        case 'archive_orphan':
          await journal.delete();
          await original.controlFile.delete();
          final manifest = noBackup.listSync().whereType<File>().singleWhere(
            (file) => file.path.endsWith('.manifest.json.complete'),
          );
          await manifest.rename(
            manifest.path.replaceFirst(RegExp(r'\.complete$'), ''),
          );
        case 'healthy' ||
            'unbound_control_only_probe' ||
            'probe_changed_while_reading' ||
            'source_fact_unreadable':
          break;
        default:
          throw ArgumentError.value(state, 'state');
      }

      switch (state) {
        case 'transfer_unresolved':
          await setMeta('creation_receipt', 'malformed creation receipt');
        case 'transfer_in_progress':
          // Seed a historical incomplete T2 moving manifest directly on disk
          // (issue 151 removed starting new T2 quarantines, while existing
          // unfinished manifests must still block the offer matrix).
          final quarantineDir = await Directory(
            '${noBackup.path}/transfer-quarantine/$_case61DifferentUuid',
          ).create(recursive: true);
          await File('${quarantineDir.path}/manifest.json').writeAsString(
            jsonEncode({
              'formatVersion': 1,
              'quarantineId': _case61DifferentUuid,
              'route': TransferRoute.decisiveAbsent.name,
              'content': TransferContent.sharedFiles.name,
              'reason': 'transferred_in_T2',
              'state': 'moving',
              'files': const <Object?>[],
              'sharedDbIncarnation': const {
                'state': 'absent',
                'value': null,
                'reason': 'noSharedDb',
              },
              'keys': null,
              'createdAtMs': 1,
            }),
          );
        case 'personal_account_change':
          final db = await LocalDbService.db;
          await db.insert('sync_meta', {
            'key': LocalDbService.officialChangePendingKey,
            'value': _case61DifferentUuid,
          });
          await LocalDbService.closeDb();
        case 'official_scope_pending':
          await original._seedAuthPending(
            descriptor: original._loginDescriptor(),
          );
          await original._community(
            (db) => db.update('auth_authority', {
              'transition_kind': 'officialScope',
            }, where: 'id=1'),
          );
        case 'shared_store_unreadable' || 'source_fact_unreadable':
          final file = File(original.communityPath);
          expect((await Process.run('chmod', ['000', file.path])).exitCode, 0);
        case 'quarantine_unfinished':
          await _withRestartStorage((_, _) async {
            final native = ChannelSharingRestartNative();
            await native.claim();
            await native.begin(
              id: _case61DifferentUuid,
              communityKey: sha256
                  .convert(
                    utf8.encode(
                      File(original.communityPath).resolveSymbolicLinksSync(),
                    ),
                  )
                  .toString(),
              sharedFiles: transferSharedFiles,
            );
          });
      }
      return await body(original);
    } on ControlRecoveryInstallationWait catch (error) {
      throw StateError(
        '$state / ${AndroidRecoveryGoldenDriver._describe(error)}',
      );
    } finally {
      if (_root != null) {
        for (final (path, mode) in [
          ('${root.path}/cache/restart-probe', '700'),
          (original.communityPath, '600'),
        ]) {
          if (FileSystemEntity.typeSync(path) !=
              FileSystemEntityType.notFound) {
            await Process.run('chmod', [mode, path]);
          }
        }
      }
      _root = null;
      InstallationIdentityPort.genesisReadForTest = previousGenesis;
      await original.dispose();
    }
  }

  Future<void> _removeSqliteFamily(String path) async {
    await CommunityStore.closeForTest(path);
    for (final suffix in ['-journal', '-wal', '-shm', '']) {
      final part = File('$path$suffix');
      if (await part.exists()) await part.delete();
    }
  }

  static const _case61DifferentUuid = '4abcaa11-9ef0-4c4e-95b9-9716dd07a802';

  Map<String, List<int>> _restartInventory() {
    final entries = <String, List<int>>{};
    for (final dir in [noBackup, Directory('${root.path}/databases')]) {
      for (final file in dir.listSync(recursive: true).whereType<File>()) {
        final relative = file.path.substring(root.path.length + 1);
        if (relative.contains('/transfer-quarantine/') ||
            relative.contains('/sharing-restart/') ||
            relative.endsWith('.lock') ||
            relative.endsWith('-shm')) {
          continue;
        }
        entries[relative] = file.readAsBytesSync();
      }
    }
    return entries;
  }

  TransferIntakeRunner _restartRunner(SharingRestartRequestStore requests) =>
      TransferIntakeRunner(
        android: true,
        restartRequests: requests,
        installationIdentity: () async =>
            const InstallationIdentityRead.present(_installId),
      );

  Future<Map<String, Object?>> offerMatrix(
    List<String> offered,
    List<String> refused,
    List<String> deletionFirst, {
    bool includeServerDeletion = false,
    String? case61StackDir,
  }) async {
    var offers = 0,
        unexpected = 0,
        earlyDeletion = 0,
        confirmedDeletion = false;
    String? serverDeletionId;
    var records = 0,
        cancellations = 0,
        moves = 0,
        ledgers = 0,
        automatic = 0,
        changed = 0;
    for (final state in [...offered, ...refused, ...deletionFirst]) {
      await _restartScenario(state, (original) async {
        final unreadablePath =
            state == 'source_fact_unreadable' ||
            state == 'shared_store_unreadable';
        Future<Map<String, List<int>>> inventory() async {
          if (!unreadablePath) return _restartInventory();
          final path = original.communityPath;
          expect((await Process.run('chmod', ['600', path])).exitCode, 0);
          try {
            return _restartInventory();
          } finally {
            expect((await Process.run('chmod', ['000', path])).exitCode, 0);
          }
        }

        final before = await inventory();
        final quarantine = Directory('${noBackup.path}/transfer-quarantine');
        Set<String> movedFiles() => quarantine.existsSync()
            ? quarantine
                  .listSync(recursive: true)
                  .whereType<File>()
                  .where((file) => file.path.contains('/files/'))
                  .map((file) => file.path)
                  .toSet()
            : {};
        final movedBefore = movedFiles();
        final requests = SharingRestartRequestStore(
          noBackupRoot: noBackup.path,
        );
        TransferDecision decision = const NotTransferred('original fixture');
        final service = SharingRestartService(
          android: true,
          requests: requests,
          startupDecision: () => decision,
        );
        addTearDown(service.state.dispose);
        await _withRestartStorage(
          (host, storage) async {
            if (state == 'transfer_unresolved') {
              decision = (await _restartRunner(requests).run()).decision;
              expect(decision, isA<TransferUnresolved>());
            } else if (state == 'transfer_in_progress') {
              final evidence = TransferEvidence.fromWire(
                await storage('transferEvidence', {
                  'sharedFiles': transferSharedFiles,
                }),
                expectedSharedFiles: transferSharedFiles,
                sharedPrefsKeys: TransferRead.absent,
              );
              expect(evidence, isNotNull);
              decision = decideTransfer(evidence!);
              expect(decision, isA<TransferResume>());
            }
            await service.evaluate();
            final isOffered = service.state.value is CommunityRestartOffered;
            if (offered.contains(state)) {
              expect(isOffered, true, reason: state);
              if (isOffered) offers++;
            } else if (refused.contains(state)) {
              expect(isOffered, false, reason: state);
              if (isOffered) unexpected++;
            } else {
              expect(service.state.value, isA<CommunityRestartDeletionFirst>());
              if (isOffered) earlyDeletion++;
            }
            if (await requests.read() is! RestartRequestAbsent) records++;
            // Dismissing the confirmation dialog does not call confirm.
            await service.evaluate();
            final request = await requests.read();
            if (request is! RestartRequestAbsent) cancellations++;
            if (request is RestartRequestPresent &&
                request.record.state == SharingRestartRequestState.applied) {
              automatic++;
            }
            moves += movedFiles().difference(movedBefore).length;
            if ((await host.command({'op': 'snapshot'}))?['initialized'] ==
                true) {
              ledgers++;
            }
            final after = await inventory();
            if (state == 'probe_changed_while_reading') {
              final key = 'no_backup/campaign_control_v1.db';
              // The host appends a sentinel after every copy attempt. Check
              // that those appends are the only changes to the original.
              final originalLength = before[key]!.length;
              final injected = after[key]!;
              final sentinels = injected.sublist(originalLength);
              expect(sentinels, isNotEmpty);
              expect(sentinels, everyElement(1));
              after[key] = injected.sublist(0, originalLength);
            }
            final differences = {
              ...before.keys,
              ...after.keys,
            }.where((key) => !listEquals(before[key], after[key])).toList();
            expect(
              differences,
              isEmpty,
              reason:
                  '$state original file changes: '
                  '${[for (final key in differences) (key, before[key]?.length, after[key]?.length)]}',
            );
            changed += differences.length;
            if (deletionFirst.contains(state)) {
              final store = await CommunityStore.open(
                path: original.communityPath,
                scopeRoot: original.scopeRoot,
                factory: databaseFactoryFfi,
              );
              try {
                if (includeServerDeletion) {
                  serverDeletionId = await deleteOnCase61Stack(
                    stackDir: case61StackDir,
                  );
                }
                await completed.confirmDeletion(store: store);
              } finally {
                await CommunityStore.closeForTest(original.communityPath);
              }
              await service.evaluate();
              confirmedDeletion =
                  service.state.value is CommunityRestartOffered;
            }
          },
          environment: {
            if (state == 'probe_changed_while_reading')
              'SR_RESTART_CHANGE_PROBE_SOURCE': '1',
          },
        );
      });
    }
    return {
      'offeredStateCount': offers,
      'offeredNotEligibleCount': unexpected,
      'deletionPendingOfferedBeforeDeletionCount': earlyDeletion,
      'deletionPendingOfferedAfterDeletion': confirmedDeletion,
      'requestRecordWriteBeforeConfirmCount': records,
      'cancelRecordWriteCount': cancellations,
      'movedBeforeConfirmCount': moves,
      'freshLedgerBeforeConfirmCount': ledgers,
      'automaticRestartCount': automatic,
      'originalBytesChangedBeforeConfirmCount': changed,
      if (includeServerDeletion) 'serverDeletionId': serverDeletionId,
    };
  }

  Future<Map<String, Object?>> coldStartMatrix(
    List<String> states,
    List<String> orders,
  ) async {
    var tested = 0, applied = 0, refused = 0, mismatch = 0, lineage = 0;
    var personalRecords = 0, personalData = 0, native = 0, shared = 0;
    var reusedUuid = 0, transferred = 0;
    for (final state in states) {
      for (final order in orders) {
        await _restartScenario(state, (original) async {
          final requests = SharingRestartRequestStore(
            noBackupRoot: noBackup.path,
          );
          final runner = _restartRunner(requests);
          final oldUuid = original._d;
          final oldEpoch = original._originalEpoch;
          final personalPath = await LocalDbService.getDbPath();
          await CreationScope.ensureForOpen(
            personalPath,
            scopeRoot: original.scopeRoot,
          );
          final oldPersonal = File(personalPath).readAsBytesSync();
          final personalKey = sha256.convert(
            utf8.encode(File(personalPath).resolveSymbolicLinksSync()),
          );
          final communityKey = sha256
              .convert(utf8.encode(original.communityPath))
              .toString();
          final oldPersonalRecords = _restartInventory().entries
              .where(
                (entry) => entry.key.startsWith(
                  'no_backup/creation-scope/$personalKey.',
                ),
              )
              .toList();
          expect(oldPersonalRecords, isNotEmpty);
          final record = await _withRestartStorage((_, _) async {
            final startup = await runner.run();
            final service = SharingRestartService(
              android: true,
              requests: requests,
              startupDecision: () => startup.decision,
            );
            try {
              await service.evaluate();
              expect(
                service.state.value,
                isA<CommunityRestartOffered>(),
                reason: '$state / ${startup.decision}',
              );
              await service.confirm();
              return (await requests.read() as RestartRequestPresent).record;
            } finally {
              service.state.dispose();
            }
          });
          bool isLineage(String path) =>
              path.startsWith('no_backup/campaign_control') ||
              path == 'no_backup/native_origin_audit_v1.json' ||
              path.startsWith('no_backup/creation-scope/$communityKey.');
          final prior = _restartInventory();
          final originals = prior.entries
              .where(
                (entry) =>
                    isLineage(entry.key) ||
                    transferSharedFiles.contains(entry.key),
              )
              .toList();
          tested++;
          await _withRestartStorage((host, _) async {
            if (order == 'background_get_first') {
              await host.command({'op': 'new_session', 'kind': 'engine'});
              final status = await host.invoke('status', {'protocol': 2});
              expect(status?['code'], 'StorageWait', reason: state);
              final observe = await host.invoke('recoverControl', {
                'protocol': 2,
                'action': 'observe',
              });
              expect(observe?['code'], 'StorageWait', reason: state);
              expect(
                (await host.command({'op': 'storage_attach'}))?['attached'],
                true,
              );
            }
            final next = await runner.run();
            if (next.restart case RestartStepFailed(
              :final failure,
            ) when failure.code == SharingRestartStepFailure.claimRefused) {
              refused++;
            }
            expect(
              next.restart,
              isA<RestartStepApplied>(),
              reason: '$state / $order / ${next.failure}',
            );
            if (next.decision is TransferredIn) transferred++;
            final onDisk =
                (await requests.read() as RestartRequestPresent).record;
            expect(onDisk.restartId, record.restartId);
            if (onDisk.state == SharingRestartRequestState.applied) applied++;
            final quarantine =
                '${noBackup.path}/transfer-quarantine/${record.restartId}/files';
            for (final entry in originals) {
              final archived = File('$quarantine/${entry.key}');
              if (!archived.existsSync() ||
                  !listEquals(entry.value, archived.readAsBytesSync())) {
                mismatch++;
              }
            }
            final after = _restartInventory();
            final retained = after.keys.where(isLineage).toList();
            expect(
              retained,
              isEmpty,
              reason: '$state / $order lineageLeftAtRootCount',
            );
            lineage += retained.length;
            personalRecords += oldPersonalRecords
                .where((entry) => !listEquals(entry.value, after[entry.key]))
                .length;
            if (!listEquals(
              oldPersonal,
              File(personalPath).readAsBytesSync(),
            )) {
              personalData++;
            }

            await CommunityStore.open(
              path: original.communityPath,
              scopeRoot: original.scopeRoot,
              factory: databaseFactoryFfi,
            );
            try {
              final fresh = await FileCreationIdentityReader(
                logicalStore: original.communityPath,
                scopeRoot: original.scopeRoot,
              ).readCurrent();
              expect(fresh, isA<CreationIdentityPresent>());
              if (fresh is CreationIdentityPresent) {
                shared++;
                if (fresh.dbUuid == oldUuid) reusedUuid++;
              }
            } finally {
              await CommunityStore.closeForTest(original.communityPath);
            }
            final status = await host.invoke('status', {'protocol': 2});
            final epoch = status?['ledgerEpoch'];
            if (epoch is String &&
                epoch != oldEpoch &&
                original.controlFile.existsSync()) {
              native++;
            }
          });
        });
      }
    }
    return {
      'testedVariantCount': tested,
      'appliedOnFirstColdStartCount': applied,
      'claimRefusedCount': refused,
      'quarantineByteMismatchCount': mismatch,
      'lineageLeftAtRootCount': lineage,
      'personalCreationRecordChangedCount': personalRecords,
      'personalDataChangedCount': personalData,
      'nativeFreshLedgerCount': native,
      'sharedGenesisCount': shared,
      'newDbUuidEqualsOldCount': reusedUuid,
      'transferredInAfterRestartCount': transferred,
    };
  }

  Future<Map<String, Object?>> sourceMismatchAcrossStarts(
    List<String> variants,
  ) async {
    var applied = 0, notApplied = 0, moved = 0, changed = 0;
    for (final variant in variants) {
      await dispose();
      final original = AndroidRecoveryGoldenDriver();
      try {
        await original.reset(const {});
        _root = original.root;
        await Directory('${root.path}/files').create();
        await original._corruptAuxiliary(const ['resource_json_invalid']);
        final path = original.communityPath;
        final d = original._d!;
        Future<void> writeD(String? value) => original._community((db) {
          if (value == null) {
            return db.delete('meta', where: "key='db_incarnation'");
          }
          return db.insert('meta', {'key': 'db_incarnation', 'value': value});
        });

        await _withRestartStorage((host, _) async {
          final plan = await host.invoke('recoverControl', {
            'protocol': 2,
            'action': 'observe',
          });
          expect(plan?['phase'], 'awaiting_source');
          expect(plan?['recoveryId'], isA<String>());
        });
        await writeD(null);

        final requests = SharingRestartRequestStore(
          noBackupRoot: noBackup.path,
        );
        final runner = TransferIntakeRunner(
          android: true,
          restartRequests: requests,
          installationIdentity: () async =>
              const InstallationIdentityRead.present(_installId),
        );
        await _withRestartStorage((_, _) async {
          final startup = await runner.run();
          expect(startup.communityAllowed, true);
          final service = SharingRestartService(
            android: true,
            requests: requests,
            startupDecision: () => startup.decision,
          );
          await service.evaluate();
          expect(service.state.value, isA<CommunityRestartOffered>());
          await service.confirm();
          final recorded =
              (await requests.read() as RestartRequestPresent).record;
          expect(recorded.sourceReason?.wire, 'source_uuid_absent');
        });

        switch (variant) {
          case 'same_fact_both_starts':
            break;
          case 'fact_changed_on_second_start':
            await _removeSqliteFamily(path);
          case 'fact_gone_on_second_start':
            await writeD(d);
          default:
            throw ArgumentError.value(variant, 'variant');
        }
        final before = original.controlFile.readAsBytesSync();
        await _withRestartStorage((_, _) async {
          final result = await runner.run();
          final cause = switch (result.restart) {
            RestartStepFailed(:final failure) => failure.cause,
            _ => result.failure,
          };
          expect(result.failure, isNull, reason: '$variant: $cause');
          final recorded =
              (await requests.read() as RestartRequestPresent).record;
          if (recorded.state == SharingRestartRequestState.applied) applied++;
          if (recorded.state == SharingRestartRequestState.notApplied) {
            notApplied++;
            if (!original.controlFile.existsSync() ||
                !listEquals(original.controlFile.readAsBytesSync(), before)) {
              moved++;
            }
            if (recorded.outcome ==
                SharingRestartRefusal.sourceReasonChanged.wire) {
              changed++;
            }
          }
        });
      } finally {
        _root = null;
        await original.dispose();
      }
    }
    return {
      'testedVariantCount': variants.length,
      'appliedCount': applied,
      'notAppliedCount': notApplied,
      'movedWhenNotAppliedCount': moved,
      'notAppliedSourceReasonChangedCount': changed,
    };
  }

  Future<Map<String, Object?>> notAppliedOrUnreadable(
    List<String> variants,
  ) async {
    final measured = <String, Object?>{};
    var blockedPersonal = 0;
    for (final variant in variants) {
      await reset(const {});
      await confirmOnDamagedControl();
      final requests = SharingRestartRequestStore(noBackupRoot: noBackup.path);
      final file = await requests.file();
      final runner = TransferIntakeRunner(
        android: true,
        restartRequests: requests,
      );

      Future<void> checkPersonal() async {
        final db = await LocalDbService.db;
        final rows = await db.query(
          'sync_meta',
          where: "key='case61_personal'",
        );
        if (rows.singleOrNull?['value'] != '1') blockedPersonal++;
      }

      Future<TransferIntakeOutcome> failStart() => _withRestartStorage((
        host,
        storage,
      ) async {
        // The read-only native verdict takes an owner before the runner in
        // this process. That is an actual competing owner and must refuse claim.
        await storage('transferRestartEligibility', const {});
        final result = await runner.run();
        expect(result.restart, isA<RestartStepFailed>());
        expect(
          (result.restart as RestartStepFailed).failure.code,
          SharingRestartStepFailure.claimRefused,
        );
        await checkPersonal();
        return result;
      });

      switch (variant) {
        case 'now_healthy':
          final healthy = File('${root.path}/ordinary-control.bin');
          await healthy.copy('${noBackup.path}/campaign_control_v1.db');
          await _withRestartStorage((host, _) async {
            final result = await runner.run();
            final ready = await host.invoke('status', {'protocol': 2});
            final kept =
                (await requests.read() as RestartRequestPresent).record;
            measured['nowHealthySharingResumed'] =
                result.communityAllowed &&
                kept.outcome == SharingRestartOutcome.nowHealthy &&
                ready?['ledgerEpoch'] is String;
            measured['stopNoticeForNowHealthyCount'] =
                SharingRestartService.startupState(result.restart) == null
                ? 0
                : 1;
            await checkPersonal();
          });
        case 'request_unreadable':
          await file.writeAsString('{', flush: true);
          final before = await file.readAsBytes();
          await _withRestartStorage((host, _) async {
            final result = await runner.run();
            expect(result.restart, isA<RestartStepFailed>());
            final status = await host.invoke('status', {'protocol': 2});
            expect(status?['code'], 'StorageWait');
            final snapshot = await host.command({'op': 'snapshot'});
            measured['controlOpenedWhileRequestUnreadableCount'] =
                snapshot?['initialized'] == true ? 1 : 0;
            measured['unreadableRequestDeletedOrOverwrittenCount'] =
                file.existsSync() && listEquals(before, file.readAsBytesSync())
                ? 0
                : 1;
            final quarantine = Directory(
              '${noBackup.path}/transfer-quarantine',
            );
            measured['movedWhileRequestUnreadableCount'] =
                quarantine.existsSync() ? quarantine.listSync().length : 0;
            await checkPersonal();
          });
        case 'repeated_start_failure':
          final first = await failStart();
          final second = await failStart();
          expect(
            SharingRestartService.startupState(first.restart),
            isA<CommunityRestartPendingRelaunch>(),
          );
          final kept = (await requests.read() as RestartRequestPresent).record;
          final notice = SharingRestartService.startupState(second.restart);
          measured['failedStartsAfterTwoFailedStarts'] = kept.failedStarts;
          measured['stateWhileStartsFail'] = kept.state.name;
          measured['reopenNoticeFromSecondFailedStartCount'] =
              notice is CommunityRestartPendingRelaunch ? 1 : 0;
          measured['repeatedFailureNoticeShown'] =
              notice is CommunityRestartRepeatedFailure;
        case 'failed_start_count_unwritable':
          final chmod = await Process.run('chmod', ['500', file.parent.path]);
          expect(chmod.exitCode, 0);
          try {
            final result = await failStart();
            final kept =
                (await requests.read() as RestartRequestPresent).record;
            expect(kept.failedStarts, 0);
            measured['repeatedFailureNoticeWhenCountUnwritable'] =
                SharingRestartService.startupState(result.restart)
                    is CommunityRestartRepeatedFailure;
          } finally {
            final restore = await Process.run('chmod', [
              '700',
              file.parent.path,
            ]);
            expect(restore.exitCode, 0);
          }
        default:
          throw ArgumentError.value(variant, 'variant');
      }
    }
    return {...measured, 'personalUseBlockedCount': blockedPersonal};
  }

  static const _nativeRestartCuts = {
    'claimed_before_rejudge': 'restart_after_transferRestartClaim',
    'rejudged_before_begin': 'restart_after_transferRestartEligibility',
    'begin_hashed': 'restart_begin_hashed',
    'begin_staged': 'restart_begin_staged',
    'begin_manifest_written': 'restart_begin_manifestWritten',
    'move_partial': 'restart_move_unit',
    'keys_recorded': 'restart_after_transferQuarantineRecordKeys',
    'complete_before_applied': 'restart_after_transferQuarantineComplete',
  };

  Future<Map<String, Object?>> restartCuts(List<String> cuts) async {
    final archiveMismatch = <String>[];
    var applied = 0, newNative = 0, newShared = 0, doubleGenesis = 0;
    var secondQuarantine = 0, changedId = 0, transferred = 0;
    for (final cut in cuts) {
      await reset(const {});
      await confirmOnDamagedControl(keepSharedFile: cut == 'move_partial');
      final control = File('${noBackup.path}/campaign_control_v1.db');
      final original = await control.readAsBytes();
      final requests = SharingRestartRequestStore(noBackupRoot: noBackup.path);
      final record = (await requests.read() as RestartRequestPresent).record;
      final provider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _SupportPaths('${root.path}/files');
      final genesis = InstallationIdentityPort.genesisReadForTest;
      InstallationIdentityPort.genesisReadForTest = () async =>
          const InstallationIdentityRead.present(_installId);
      final community = '${root.path}/databases/$communityStoreFileName';
      final scope = '${noBackup.path}/creation-scope';
      final marker = File('${root.path}/cut.json');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      try {
        Future<TransferIntakeOutcome> runIntake() => TransferIntakeRunner(
          android: true,
          restartRequests: requests,
          installationIdentity: () async =>
              const InstallationIdentityRead.present(_installId),
        ).run();

        Future<RecoveryHostGeneration> launch({bool armCut = false}) async {
          final seam = armCut ? _nativeRestartCuts[cut] : null;
          final host = await RecoveryHostGeneration.start(
            noBackup,
            environment: {
              'SR_RECOVERY_DATA_ROOT': root.path,
              if (seam != null) ...{
                'SR_RECOVERY_CUT': seam,
                'SR_RECOVERY_CUT_OUT': marker.path,
              },
            },
          );
          try {
            expect(
              (await host.command({
                'op': 'attestation_attach',
              }))?['restartPort'],
              true,
            );
            expect(
              (await host.command({'op': 'storage_attach'}))?['attached'],
              true,
            );
            messenger.setMockMethodCallHandler(DatabaseStorage.channel, (
              call,
            ) async {
              if (armCut &&
                  cut == 'keys_reset_before_complete' &&
                  call.method == 'transferQuarantineComplete') {
                expect(host.kill(), isTrue);
                return Completer<Object?>().future;
              }
              final Map<Object?, Object?>? reply;
              try {
                reply = await host.command({
                  'op': 'storage_call',
                  'method': call.method,
                  'args': call.arguments ?? const <String, Object?>{},
                });
              } on StateError catch (error) {
                if (seam != null &&
                    error.message == 'native_host_closed' &&
                    marker.existsSync()) {
                  // The device process stopped at the durable seam. The old Dart
                  // call never gets a reply, so it cannot record a failed start
                  // after the cut.
                  return Completer<Object?>().future;
                }
                rethrow;
              }
              if (reply?['storageError'] case final String code) {
                throw PlatformException(code: code, details: reply?['details']);
              }
              return reply?.length == 1 && reply!.containsKey('value')
                  ? reply['value']
                  : reply;
            });
            return host;
          } catch (_) {
            await host.close();
            rethrow;
          }
        }

        Future<void> freshStore() async {
          await CommunityStore.open(
            path: community,
            scopeRoot: scope,
            factory: databaseFactoryFfi,
          );
          await CommunityStore.closeForTest(community);
        }

        final interrupted = await launch(armCut: true);
        var expectedExit = 0;
        try {
          if (cut == 'requested_before_claim') {
            expect(interrupted.kill(), isTrue);
            expectedExit = -9;
          } else if (_nativeRestartCuts.containsKey(cut) ||
              cut == 'keys_reset_before_complete') {
            // The first completion must be the real native OS exit.
            final result = await Future.any<Object>([
              interrupted.exitCode,
              runIntake(),
            ]);
            expectedExit = cut == 'keys_reset_before_complete' ? -9 : 0;
            expect(result, expectedExit, reason: 'missed cut: $cut');
            if (_nativeRestartCuts[cut] case final seam?) {
              expect(
                (jsonDecode(marker.readAsStringSync()) as Map)['cutReached'],
                seam,
              );
            }
            if (cut == 'move_partial') {
              expect(
                File(
                  '${root.path}/app_flutter/community_capture_retry.json',
                ).existsSync(),
                true,
                reason:
                    'the first move archives control lineage before shared data',
              );
              expect(
                control.existsSync(),
                false,
                reason: 'control lineage moved first',
              );
            }
          } else {
            final first = await runIntake();
            expect(first.restart, isA<RestartStepApplied>());
            switch (cut) {
              case 'applied_before_shared_genesis':
                expect(File(community).existsSync(), isFalse);
                // A shared pref can be restored before either new control
                // ledger or shared creation record exists.
                await (await SharedPreferences.getInstance()).setBool(
                  AppPrefsKeys.sharingHadValidConsent,
                  true,
                );
              case 'shared_genesis_prepared':
                await CreationScope.ensureForOpen(community, scopeRoot: scope);
              case 'shared_genesis_before_native_first_get':
                await freshStore();
              default:
                throw ArgumentError.value(cut, 'cut');
            }
            expect(control.existsSync(), isFalse);
            expect(interrupted.kill(), isTrue);
            expectedExit = -9;
          }
        } finally {
          await interrupted.close(expectedExitCode: expectedExit);
        }

        final resumed = await launch();
        try {
          final answer = await runIntake();
          expect(answer.failure, isNull, reason: cut);
          expect(
            answer.decision,
            isNot(isA<TransferredIn>()),
            reason: '$cut transferredInAfterRestartCount',
          );
          if (answer.decision is TransferredIn) transferred++;
          final finished =
              (await requests.read() as RestartRequestPresent).record;
          if (finished.state == SharingRestartRequestState.applied) applied++;
          if (finished.restartId != record.restartId) changedId++;
          final quarantine = Directory('${noBackup.path}/transfer-quarantine');
          final ids = quarantine.listSync().whereType<Directory>().toList();
          if (ids.length > 1) secondQuarantine += ids.length - 1;
          final archive = File(
            '${quarantine.path}/${record.restartId}/files/no_backup/campaign_control_v1.db',
          );
          if (!archive.existsSync() ||
              !listEquals(await archive.readAsBytes(), original)) {
            archiveMismatch.add(cut);
          }
          final before = File(community).existsSync();
          final previousScope = before
              ? (await FileCreationIdentityReader(
                  logicalStore: community,
                  scopeRoot: scope,
                ).readCurrent())
              : null;
          await freshStore();
          final after = await FileCreationIdentityReader(
            logicalStore: community,
            scopeRoot: scope,
          ).readCurrent();
          if (after is CreationIdentityPresent) newShared++;
          if (previousScope is CreationIdentityPresent &&
              after is CreationIdentityPresent &&
              previousScope.dbUuid != after.dbUuid) {
            doubleGenesis++;
          }
          final status = await resumed.invoke('status', {'protocol': 2});
          if (status?['ledgerEpoch'] is String && control.existsSync()) {
            newNative++;
          }
          final second = await resumed.invoke('status', {'protocol': 2});
          if (second?['ledgerEpoch'] != status?['ledgerEpoch']) doubleGenesis++;
        } finally {
          await resumed.close();
        }
      } finally {
        messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
        PathProviderPlatform.instance = provider;
        InstallationIdentityPort.genesisReadForTest = genesis;
      }
    }
    return {
      'testedVariantCount': cuts.length,
      'restartIdChangedCount': changedId,
      'secondQuarantineCount': secondQuarantine,
      'appliedAfterResumeCount': applied,
      'nativeFreshLedgerCount': newNative,
      'sharedGenesisCount': newShared,
      'doubleGenesisCount': doubleGenesis,
      'quarantineByteMismatchCount': archiveMismatch.length,
      'transferredInAfterRestartCount': transferred,
    };
  }

  Future<Map<String, Object?>> relink() => verifyCase61Relink(
    coldRestart: (member) async {
      await reset(const {});
      await confirmOnDamagedControl(
        checkColdStart: true,
        personalOwner: member,
      );
    },
    withStore: <T>(body) => _withRestartStorage((host, _) async {
      final path = '${root.path}/databases/$communityStoreFileName';
      final scope = '${noBackup.path}/creation-scope';
      final previousGenesis = InstallationIdentityPort.genesisReadForTest;
      final previousInvoker = AuthControlWiring.invoker;
      InstallationIdentityPort.genesisReadForTest = () async =>
          const InstallationIdentityRead.present(_installId);
      OwnershipBroker.resetEngineForTest();
      AuthControlWiring.invoker = host.invoke;
      final store = await CommunityStore.open(
        path: path,
        scopeRoot: scope,
        factory: databaseFactoryFfi,
      );
      registerM1fAuthProduct(
        openStore: () async => store,
        creationScopeRoot: scope,
      );
      try {
        return await body(store);
      } finally {
        await CommunityStore.closeForTest(path);
        AuthControlWiring.invoker = previousInvoker;
        AuthCommitFenceBindings.productBootstrap = null;
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
        InstallationIdentityPort.genesisReadForTest = previousGenesis;
      }
    }),
  );

  Future<Map<String, Object?>> measureMutationWitness(String name) =>
      switch (name) {
        'probe_io_failure_as_row_unreadable' => offerMatrix([], [
          'probe_io_failed',
        ], []),
        'remove_requested_open_refusal' => coldStartMatrix(
          ['control_row_invalid'],
          ['background_get_first'],
        ),
        'rejudge_before_claim' || 'creation_record_left_at_root' =>
          coldStartMatrix(['control_row_invalid'], ['ui_main_first']),
        'remove_complete_user_restart_genesis_branch' =>
          confirmOnDamagedControl(checkColdStart: true, checkEntryPoints: true),
        'control_lineage_after_shared_family' => restartCuts(['move_partial']),
        'user_restart_counted_as_transferred_in' => restartCuts([
          'applied_before_shared_genesis',
        ]),
        'unreadable_or_malformed_source_fact_as_absent' => offerMatrix([], [
          'source_fact_unreadable',
          'source_fact_malformed',
        ], []),
        _ => throw ArgumentError.value(name, 'name'),
      };

  @override
  Future<Map<String, Object?>> act(
    String action,
    Map<String, dynamic> args,
  ) async {
    if (action == 'restart_offer_matrix_before_user_confirmation') {
      return offerMatrix(
        (args['offeredStates'] as List).cast<String>(),
        (args['notOfferedStates'] as List).cast<String>(),
        (args['deletionFirstStates'] as List).cast<String>(),
      );
    }
    if (action == 'restart_next_cold_start_quarantine_matrix') {
      return coldStartMatrix(
        (args['states'] as List).cast<String>(),
        (args['orders'] as List).cast<String>(),
      );
    }
    if (action == 'restart_user_confirms_then_same_process') {
      return confirmOnDamagedControl();
    }
    if (action == 'restart_source_mismatch_requires_same_fact_on_both_starts') {
      return sourceMismatchAcrossStarts(
        (args['variants'] as List).cast<String>(),
      );
    }
    if (action == 'restart_not_applied_and_unreadable_request') {
      return notAppliedOrUnreadable((args['variants'] as List).cast<String>());
    }
    if (action == 'restart_kill_at_each_cut_and_resume') {
      return restartCuts((args['cuts'] as List).cast<String>());
    }
    if (action == 'restart_relink_takeover_and_reconcile') {
      return relink();
    }
    if (action == 'restart_entry_points_agree_after_restart') {
      return confirmOnDamagedControl(
        checkColdStart: true,
        checkEntryPoints: true,
      );
    }
    throw ArgumentError.value(action, 'action', 'not a case 61 action');
  }
}
