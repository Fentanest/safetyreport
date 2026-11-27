// D221 D2 skeleton (RECOVERY-PLAN v2 §3.2): the android `dart_native` golden driver for the control-only recovery
// cases 46–56. Every action is answered by the actual recovery host processes and real SQLite files; the golden
// `expect` values never enter this driver (ControlV2GoldenDriver contract). An action without a real handler
// throws [ControlV2GoldenNotImplemented] with the reason it cannot run yet — it is never answered with a guessed
// value, and the golden runner counts it as a failure (NOT_IMPLEMENTED), never as PASS.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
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
import 'package:safetyreport/community/auth/recovery/control_recovery_source.dart';
import 'package:safetyreport/community/auth/recovery/recovery_source_io_scope.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:pointycastle/asn1.dart';
import 'package:pointycastle/export.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

  /// The required fixture states and observations have no executable case 61 driver yet.
  restartGoldenScenarios,

  /// The relink step needs the local server stack (takeover registration, superseded_previous, manifest →
  /// server_completed). Without it the step is NOT_RUN by contract (case 61 evidenceBoundary).
  localServerStack,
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
  RecoveryGoldenGap.restartGoldenScenarios:
      'case 61 fixture construction and measurements over the OWNER host (including process cuts)',
  RecoveryGoldenGap.localServerStack:
      'local server stack (takeover registration, central deletion, manifest → server_completed)',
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
  'recovery_run_unselected_personal_entrypoints':
      RecoveryGoldenGap.flowTypedStates,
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
  Directory get directory => Directory('${root.path}/native');
  File get controlFile => File('${directory.path}/campaign_control_v1.db');
  String get _databases => '${root.path}/databases';
  String get communityPath => '$_databases/$communityStoreFileName';
  String get scopeRoot => '${root.path}/creation-scope';

  @override
  Future<void> reset(Map<String, dynamic> seed) async {
    await dispose();
    final r = _root = await Directory.systemTemp.createTemp('d221-golden-');
    final previousGenesis = InstallationIdentityPort.genesisReadForTest;
    addTearDown(
      () => InstallationIdentityPort.genesisReadForTest = previousGenesis,
    );
    InstallationIdentityPort.genesisReadForTest = () async =>
        InstallationIdentityRead.present(_currentInstallId);
    _currentInstallId = _installId;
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
  }) async {
    final host = await RecoveryHostGeneration.start(
      directory,
      environment: cut == null
          ? null
          : {
              'SR_RECOVERY_CUT': cut,
              'SR_RECOVERY_CUT_OUT': '${root.path}/cut-$cut.json',
            },
    );
    final wire = RecoveryGoldenWire();
    OwnershipBroker.resetEngineForTest();
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthControlWiring.invoker = (method, args) async {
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
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      await db.close();
    }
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

  /// Case 56 step 2 variants on their own scenarios. `lease_lost` needs the app's storage bridge to hold the
  /// controlRecoverySource lease against the actual native, which the host Dart cannot route.
  static const unsupportedSourceChanges = {
    'lease_lost':
        'the host Dart does not route DatabaseStorage through the host storage plugin, so the source cannot hold '
        'a real controlRecoverySource lease to lose (lease covered by O1 ControlRecoverySourceLeaseTest, K1b '
        'RecoverySourceGateRebindTest, recovery_source_io_scope_test)',
  };

  Future<Map<String, Object?>> _sourceChangeMatrix(List<String> faults) async {
    final missing = faults.where(unsupportedSourceChanges.containsKey);
    if (missing.isNotEmpty) {
      throw ControlV2GoldenNotImplemented(
        'recovery_change_source_or_drop_lease_before_approval(${missing.join(',')})',
        RecoveryGoldenGap.actualSourceConstruction,
      );
    }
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
    if (unsupportedSourceChanges.containsKey(fault)) {
      throw ControlV2GoldenNotImplemented(
        'recovery_change_source_or_drop_lease_before_approval($fault)',
        RecoveryGoldenGap.actualSourceConstruction,
      );
    }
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
  };
  static const unsupportedSourceFaults = {
    'ack_mismatch':
        'no actual retained ACK/reference shape is fixed that the UPLOAD frozen validator rejects while the rest '
        'of the snapshot stays coherent',
    'sequence_regressed':
        'the host has no real producer that leaves the existing attestation sequence below the retained frozen '
        'max (writing a sequence file by hand would be native seed injection)',
    'actual_close_failed':
        'no way to make the real SQLite close of the inspection fail on an actual file',
    'wal_only_latest_target':
        'no actual producer that leaves the latest committed target only in an un-checkpointed WAL of the '
        'control family from a test process',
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
    await _corruptAuxiliary(const ['resource_json_invalid']);
    await _injectSourceFault(fault);
    final m = await _productStartMeasured();
    return {
      'approvalCount': m.approvals,
      'freshLedgerCount': m.fresh,
      'originalBytesPreserved': m.preserved,
      // Diagnostics only: what the product reported.
      'failure': m.failure,
      'recoveryWire': lastRecoveryWire,
    };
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

/// What one case 61 action will call and measure once the pieces it [waitsFor] are in the tree. Until then the
/// driver throws [ControlV2GoldenNotImplemented] for the action — it never answers with a guessed or seeded count.
final class SharingRestartActionPlan {
  const SharingRestartActionPlan({
    required this.entryPoints,
    required this.measuredFrom,
    required this.waitsFor,
  });

  /// Product entry points the handler calls (R2 public names, OWNER channel, native status/recoverControl).
  final List<String> entryPoints;

  /// Where each expected key is measured again (files, DB rows, channel replies) — never from the arguments.
  final List<String> measuredFrom;

  /// Missing pieces, the first is the primary one.
  final List<RecoveryGoldenGap> waitsFor;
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
      'meta deletion_pending:* rows before and after the deletion request completes',
    ],
    waitsFor: [
      RecoveryGoldenGap.restartGoldenScenarios,
      // deletionFirstStates: the pending deletion ends only through the central deletion request
      // (server_completed.dart beginDeletion → server → confirmDeletion), so "offered after deletion" needs it.
      RecoveryGoldenGap.localServerStack,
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
    waitsFor: [],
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
    waitsFor: [RecoveryGoldenGap.restartGoldenScenarios],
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
    waitsFor: [RecoveryGoldenGap.restartGoldenScenarios],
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
    waitsFor: [RecoveryGoldenGap.restartGoldenScenarios],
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
        waitsFor: [RecoveryGoldenGap.restartGoldenScenarios],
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
    waitsFor: [RecoveryGoldenGap.restartGoldenScenarios],
  ),
  'restart_relink_takeover_and_reconcile': SharingRestartActionPlan(
    entryPoints: [
      'community gate login + claimForThisDevice → _registerFresh(takeover)',
      'manifest → server_completed',
      'first upload of an already uploaded report',
    ],
    measuredFrom: [
      'local server: registration takeover flag, superseded_previous, rows per report',
      'shown writer_conflict card count',
      'local_owner_kakao_member_id_v1 before/after',
      'consent screen shown to a user whose server consent is still valid (reported, not a golden key)',
    ],
    waitsFor: [
      RecoveryGoldenGap.localServerStack,
      RecoveryGoldenGap.restartGoldenScenarios,
    ],
  ),
};

/// The contract's case 61 mutations: what each removes and which missing piece its kill check waits for. A kill
/// check runs the named step on the mutated product and must FAIL there.
/// Every case 61 kill check runs a restart step on the actual host: R1's claim/port and the host data-root layout
/// are needed by all of them (the mutated code itself is R1, O2 or R2 as [mutates] names).
const _restartStepGaps = [RecoveryGoldenGap.restartGoldenScenarios];

const sharingRestartMutations = <String, ({String mutates, String failsAt, List<RecoveryGoldenGap> waitsFor})>{
  'probe_io_failure_as_row_unreadable': (
    mutates:
        'R1 ControlRecoveryProbe readFailure: a probe copy write failure answered as row_invalid',
    failsAt:
        'restart_offer_matrix_before_user_confirmation (probe_io_failed offered as control_row_unreadable)',
    waitsFor: _restartStepGaps,
  ),
  'remove_requested_open_refusal': (
    mutates:
        'R1 V4-3: get()/recover() no longer refuse while request.json is requested',
    failsAt:
        'restart_next_cold_start_quarantine_matrix background_get_first (claim refused, applied 0)',
    waitsFor: _restartStepGaps,
  ),
  'rejudge_before_claim': (
    mutates:
        'R2 TransferIntakeRunner restart step: re-judgment (port) before claimColdOwner',
    failsAt:
        'restart_next_cold_start_quarantine_matrix (port takes the owner first, claim refused, applied 0)',
    waitsFor: _restartStepGaps,
  ),
  'remove_complete_user_restart_genesis_branch': (
    mutates:
        'R1 ControlFamilyVerdict freshGenesisAllowed without completeUserRestart',
    failsAt:
        'restart_entry_points_agree_after_restart (observe plans NONE, fresh ledger 0)',
    waitsFor: _restartStepGaps,
  ),
  'creation_record_left_at_root': (
    mutates:
        'O2 transferRestartBegin list without creation-scope/<communityKey>.*',
    failsAt:
        'restart_next_cold_start_quarantine_matrix (lineageLeftAtRoot, new D = old D)',
    waitsFor: _restartStepGaps,
  ),
  'control_lineage_after_shared_family': (
    mutates:
        'O2 userRestart manifest order: shared family before control lineage',
    failsAt:
        'restart_kill_at_each_cut_and_resume move_partial (old control meets new shared family)',
    waitsFor: _restartStepGaps,
  ),
  'user_restart_counted_as_transferred_in': (
    mutates:
        'R2 decideTransfer without the userRestart complete → a=false rule',
    failsAt:
        'restart_next_cold_start_quarantine_matrix / cut shared_genesis_before_native_first_get '
        '(transferredInAfterRestart)',
    waitsFor: _restartStepGaps,
  ),
  'unreadable_or_malformed_source_fact_as_absent': (
    mutates: 'R2 judge: an unreadable/malformed recomputed fact read as absent',
    failsAt:
        'restart_offer_matrix_before_user_confirmation notOffered source_fact_unreadable/malformed',
    waitsFor: _restartStepGaps,
  ),
};

/// Case 61 driver skeleton. The scenario root has the Android data-root shape (`databases/`, `no_backup/`,
/// `shared_prefs/`, `cache/`) the userRestart manifest paths are relative to. Every action asks the actual host
/// for the OWNER restart channel first and throws [ControlV2GoldenNotImplemented] with what it answered; no
/// action is answered with a count until its handler runs on the pieces it waits for.
final class AndroidSharingRestartGoldenDriver implements ControlV2GoldenDriver {
  Directory? _root;
  String? _probe;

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
    _probe = null;
    if (old != null && old.existsSync()) await old.delete(recursive: true);
  }

  /// What the actual host's OWNER channel answers for the restart judgment method (the first call of every case
  /// 61 handler). Measured once per scenario on a real host process with the real app_file_storage plugin.
  Future<String> probeRestartChannel() async {
    final cached = _probe;
    if (cached != null) return cached;
    final host = await RecoveryHostGeneration.start(
      noBackup,
      environment: {'SR_RECOVERY_DATA_ROOT': root.path},
    );
    try {
      await host.command({'op': 'attestation_attach'});
      await host.command({'op': 'storage_attach'});
      final reply = await host.command({
        'op': 'storage_call',
        'method': 'transferRestartEligibility',
        'args': <String, Object?>{},
      });
      // The evidence the restart start's T2 reads, parsed by the product's strict parser.
      final evidence = await host.command({
        'op': 'storage_call',
        'method': 'transferEvidence',
        'args': {'sharedFiles': transferSharedFiles},
      });
      final parsed = TransferEvidence.fromWire(
        evidence,
        expectedSharedFiles: transferSharedFiles,
        sharedPrefsKeys: TransferRead.absent,
      );
      final rows = evidence?['communityRows'];
      return _probe =
          'transferRestartEligibility -> ${jsonEncode(reply)}; '
          'transferEvidence keys ${(evidence?.keys.toList() ?? [])..sort((a, b) => '$a'.compareTo('$b'))}'
          '${rows is Map ? ' communityRows keys ${rows.keys.toList()}' : ''}'
          ' -> TransferEvidence.fromWire ${parsed == null ? 'REJECTED' : 'accepted'}';
    } finally {
      await host.close();
    }
  }

  Future<Map<String, Object?>> confirmOnDamagedControl({
    bool checkColdStart = false,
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
      await host.invoke('status', {'protocol': 2});
      expect(control.existsSync(), isTrue);
      expect((await host.command({'op': 'snapshot'}))?['initialized'], isTrue);
      return sameProcess;
    } finally {
      await LocalDbService.closeDb();
      PathProviderPlatform.instance = paths;
      messenger.setMockMethodCallHandler(files, null);
      if (!closed) await host.close();
    }
  }

  @override
  Future<Map<String, Object?>> act(
    String action,
    Map<String, dynamic> args,
  ) async {
    if (action == 'restart_user_confirms_then_same_process') {
      return confirmOnDamagedControl();
    }
    final plan =
        sharingRestartGoldenActions[action] ??
        (throw ArgumentError.value(action, 'action', 'not a case 61 action'));
    throw ControlV2GoldenNotImplemented(
      action,
      plan.waitsFor.first,
      alsoWaitsFor: plan.waitsFor.skip(1).toList(),
      evidence: await probeRestartChannel(),
    );
  }
}
