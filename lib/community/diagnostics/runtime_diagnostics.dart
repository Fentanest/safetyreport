import 'control_capacity_snapshot.dart';

// U2 observation only. No authority, persistence, retry or platform call.
import 'dart:async';
import 'dart:collection' show ListQueue;

import '../../services/app_platform_capabilities.dart';

import 'dart:convert';
import 'dart:io' show FileSystemException, HttpException, SocketException, pid;
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:sqflite/sqflite.dart' show DatabaseException;

import '../../services/file_storage.dart' show DatabaseStorageBusy;
import '../creation_scope_record.dart'
    show CreationScopeException, CreationScopeFailure;
import '../attestation/handshake.dart' show AttestationExchangeFailure;
import '../v3/client.dart' show V3Failure;
import '../auth/auth_commit_fence.dart'
    show AuthFenceWait, AuthFreshSharingRequired, AuthStorageWait;
import '../campaign/control/control_channel.dart' show ControlError;
import '../campaign/control/control_v2_transport.dart'
    show ControlV2NativeError, ControlV2Wait;

/// Bit positions are the F6 diagnostic wire contract. Append only by revising
/// that contract and the closed serializer together.
enum TransferFailure {
  controlFamily,
  sequence,
  workDb,
  ownerCreation,
  ledger,
  cRow,
  sharedFiles,
  sharedPrefs,
  unsafePath,
  changedFamily,
  fenceAcquire,
  evidenceCall,
  wireShape,
  manifestRead,
  quarantineAction,
  fenceRelease;

  int get bit => 1 << index;
}

enum RuntimeDiagEvent {
  authTransition,
  authPreparation,
  authInstall,
  authRecovery,
  nativeState,
  bootstrap,
  unit,
  owner,
  channel,
  backgroundCheck,
  shareStart,
  uploadStall,
  uploadStep,
  uploadJoin,
  uploadRun,
  reconfirmation,
  rebuildDetail,
  admission,
  participation,
  admissionTicket,
}

/// Who refused an independent admission and what the holder was doing.
/// Closed names only: the lease owner's pid/uuid/text never enters a record.
enum AdmissionRefusalSource {
  /// The caller's own zone already owns the admission (collector re-entry).
  sameZoneOwner,

  /// Another owner of this same process (collector, rebuild, job control...).
  activeOwner,

  /// The shared SQLite `personal_sync` lease is live in this or another process.
  personalSyncLease,

  /// The shared SQLite `personal_sync` lease was live when an S4 independent
  /// write entered its exclusive transaction (after pre-check passed).
  personalSyncLeaseInTx,

  /// Another SQL request of the same writer is already in flight.
  concurrentSql,

  /// The refusal reason could not be determined from an existing value.
  unknown,
}

/// What the refusing owner was doing, from the owner's existing flags.
enum AdmissionWorkEntry {
  /// `runPersonal` collector (personal-only collection).
  collection,

  /// Shared collection/transfer/reload family (`run`, not personal-only).
  sharedWork,

  /// `runAccountChange` owner/reconnect guard.
  accountChange,

  /// The holder does not record a work entry (for example a DB lease row).
  unknown,
}

/// Lifecycle of one collector SQL participation permit.
enum ParticipationStage { issued, handed, consumed, ended, discarded }

/// Why `SyncOperationAdmission.issueSqlParticipation` returned no permit.
enum ParticipationIssueRefusal {
  noOwner,
  replacedOwner,
  endedOwner,
  sealedOwner,
  notCollector,
  storeUnavailable,
}

/// Why a permit that was issued or handed never reached a SQL attempt.
enum ParticipationEndReason {
  ownerEnded,
  stopped,
  replaced,
  gateDenied,
  notStarted,
}

/// Which shared V3 admission lease an [RuntimeDiagEvent.admissionTicket] record
/// belongs to. Closed names only: no lease owner text ever enters a record.
enum AdmissionLeaseKind {
  personalSync('personal_sync'),
  upload('upload');

  const AdmissionLeaseKind(this.code);
  final String code;
}

/// Which work holder took an admission ticket. Closed names only.
enum AdmissionHolderKind {
  collector,
  sharedWork,
  accountChange,
  shortIndependent,
  uploader,
}

/// One stage in an admission ticket's life. A ticket is opened by [takeover]
/// (only when an existing dead/expired row was replaced) and [acquired], then
/// closed by [released] or [expired]; [handed] and [refused] are observations
/// that never open a second active ticket.
enum AdmissionTicketStage {
  acquired,
  handed,
  released,
  expired,
  takeover,
  refused,
}

/// Closed reason for an admission ticket stage. Never free text.
enum AdmissionTicketReason {
  normal,
  exception,
  cancelled,
  deadOwner,
  expiredRow,
  renewLost,
  busyActiveOwner,
  busySameZone,
  busyLease,
  busyLeaseInTx,
  communityBlocked,
  ownershipBlocked,
  sealed,
}

enum SharingStatusCheck { startSharingWork, notificationWork, serverCheck }

enum LegacyRecoveryHistoryInput {
  leaseName,
  leaseValue,
  authRefreshLease,
  challengeQueue,
  statusTimestamp,
  authGeneration,
  migrationTable,
  communityMeta,
  communityTable,
  secureInventory,
  ownerUnverified,
}

enum ReconfirmationStage {
  confirmLocal,
  confirmOfficial,
  confirmKakao,
  confirmStatus,
  confirmExchange,
  confirmEvidence,
  confirmSeal,
  confirmCommit,
  confirmContinue,
  continuePreparation,
  continueSharing,
  refreshScope,
  refreshStatus,
  refreshWriter,
  refreshAccess,
  maintenanceFiles,
  maintenancePrefs,
  maintenanceSecure,
  maintenanceObligations,
  maintenanceNative,
  maintenanceBinding,
  maintenanceOrigin,
  maintenanceAccess,
  maintenanceCurrentAccess,
  maintenanceOfficial,
  maintenanceStatus,
}

enum ReconfirmationReason {
  storageBusy('storage_busy'),
  holdBusy('hold_busy'),
  authFence('auth_fence'),
  statusUnavailable('status_unavailable'),
  sealError('seal_error'),
  continueWait('continue_wait'),
  account('account'),
  pending('pending'),
  changed('changed'),
  live('changed_live'),
  files('changed_files'),
  external('changed_external'),
  login('changed_login'),
  sql('changed_sql'),
  scope('changed_scope'),
  freshness('changed_freshness'),
  device('device'),
  consent('consent'),
  evidence('evidence'),
  prefs('evidence_prefs'),
  secure('evidence_secure'),
  authConfig('evidence_auth_config'),
  session('evidence_session'),
  connection('evidence_connection'),
  meta('evidence_meta'),
  approval('evidence_approval'),
  authority('evidence_authority'),
  fence('evidence_fence'),
  denial('evidence_denial'),
  context('evidence_context'),
  binding('evidence_binding'),
  history('evidence_history'),
  originalBytes('evidence_original_bytes'),
  format('evidence_format'),
  creationRecord('evidence_creation_record'),
  creationReceipt('evidence_creation_receipt'),
  recoveryHistory('evidence_recovery_history'),
  retainedReceipt('evidence_retained_receipt'),
  journal('evidence_journal'),
  maintenanceMatch('maintenance_match'),
  maintenanceMismatch('maintenance_mismatch'),
  maintenanceUnreadable('maintenance_unreadable'),
  wait('wait');

  const ReconfirmationReason(this.code);
  final String code;
}

enum ReconfirmationAccessMismatch {
  queueScope('queue_scope'),
  connectionInactive('connection_inactive'),
  outboxScope('outbox_scope'),
  stateCache('state_cache'),
  accessProof('access_proof'),
  progressRecord('progress_record');

  const ReconfirmationAccessMismatch(this.code);
  final String code;
}

/// Which closed condition inside the maintenance queue judgement refused the
/// approval. It is only a diagnosis: the judgement itself stays in
/// `post_bind_reapproval.dart` and no row values, ids or counts enter a record.
enum ReconfirmationQueueReason {
  /// The fence or live context lacked a required tuple field.
  contextInvalid('queue_context_invalid'),

  /// An outbox row has no source journal to attribute it to.
  orphan('queue_orphan'),

  /// A row the current writer can still send (live state, clear block) belongs
  /// to another writer tuple (P1).
  sendableForeign('queue_sendable_foreign'),

  /// An unsent outbox row is not explained by this installation's lineage (P2).
  outboxUnattributed('queue_outbox_unattributed'),

  /// An outbox row names a local dataset that is not in `dataset_history`.
  retiredUnknown('queue_retired_unknown'),

  /// A pending v3 queue item is outside the scopes and witnesses the judgement
  /// can explain.
  v3Unexplained('queue_v3_unexplained');

  const ReconfirmationQueueReason(this.code);
  final String code;
}

enum RuntimeDiagStage {
  start,
  tBegin,
  effectStart,
  effectDone,
  sessionVerified,
  receiptCommitted,
  finishCommitted,
  observed,
  result,
  entered,
  bodyStart,
  bodyResult,
  skipped,
  ended,
  cleanupPending,
  call,
  reply,
  error,
}

enum RuntimeDiagFailureStage {
  unitBody,
  unitChildJoin,
  unitFinalize,
  unitCleanup,
  upload,
  uploadPreflight,
}

enum GateRefreshCheckpoint {
  personal,
  session,
  sharingSelection,
  token,
  localEvidence,
  status,
  policy,
  consent,
  owner,
  writer,
  context,
  accessEvidence,
  state,
}

enum UploadStallPhase {
  sharingActive,
  jobRecovery,
  manifest,
  preflight,
  v3Admission,
  v3Execution,
  sqlParticipation,
  nativeEntry,
  nextDue,
}

enum UploadStep {
  controllerBuild,
  controllerRecovery,
  controllerManifest,
  controllerUpload,
  controllerNextDue,
  uploaderLease,
  uploaderRun,
  uploaderRelease,
  sharingCheck,
  authorityCurrent,
  authoritySql,
  attestationSequence,
  attestationSign,
  permit,
  freshness,
  networkAllowed,
  inactive,
  readTracking,
  validateSuperseded,
  readAck,
  readBatch,
  readRenewal,
  signingPin,
  ownershipRenewal,
  session,
  sequence,
  runId,
  sign,
  installBatch,
  classifyBatch,
  recordAttempt,
  ingestAttempt,
  request,
  saveAck,
  rememberAck,
  quarantine,
  finalizeAck,
  resetUnsubmitted,
  holdOwnership,
  saveRenewal,
  recordLocalFailure,
  settle,
  recoverBinding,
  repairReceipts,
  pollReceipts,
  probeHeldReceipt,
  loadSettlement,
  receiptWork,
  acknowledgeSettlements,
  panelPreferences,
  panelBuildUploader,
  panelOpenStore,
  panelContext,
  panelUploadLane,
  panelRun,
  panelControl,
  panelAccount,
  panelBacklog,
  panelLastStorage,
  panelUnread,
  panelLegacy,
  panelBackfill,
  workerAuthority,
}

/// Where the live upload lease's owner lives. Closed names only: the owner's
/// pid/uuid/text never enters a record.
enum UploadLeaseScope {
  sameProcess('same_process'),
  otherProcess('other_process'),
  unknown('unknown');

  const UploadLeaseScope(this.code);
  final String code;
}

/// What asked the app-isolate pump to run. Closed names only.
enum UploadWakeSource {
  timer('timer'),
  workManager('work_manager'),
  resume('resume'),
  manual('manual'),
  collection('collection'),
  startup('startup'),
  other('other');

  const UploadWakeSource(this.code);
  final String code;
}

enum UploadJoin { controller, uploader }

enum UploadRunOutcome { succeeded, waiting, rejected, exception, interrupted }

/// Observation of one attempt. Correlate the isolate-local sequence with the
/// existing pid and source fields when reading logs from multiple isolates.
class UploadProgress {
  UploadProgress({DateTime Function()? now}) : _now = now ?? DateTime.now;

  static int _nextRun = 0;
  final int uploadRun = ++_nextRun;
  final DateTime Function() _now;
  final _pending = <(Object, UploadStep)>[];
  UploadStep? _lastCompleted;
  ({Object error, StackTrace stack, UploadStep step, Object? parent})?
  _stepFailure;
  UploadStallPhase? _stallPhase;
  UploadRunOutcome? _outcome;
  String? _reason;
  String? _failedStep;
  late DateTime _lastProgressAt;
  bool _started = false;
  bool _ended = false;

  UploadStep? get _pendingStep => _pending.isEmpty ? null : _pending.last.$2;

  void _advance() {
    try {
      _lastProgressAt = _now().toUtc();
    } catch (_) {
      // A clock injected for the caller must not break observation or work.
      _lastProgressAt = DateTime.now().toUtc();
    }
  }

  void _finish(UploadRunOutcome outcome, String reason, {String? failedStep}) {
    // An actual interruption takes precedence over anything the unwinding
    // work returns. Preserve the first exception if cleanup also fails.
    if (_ended ||
        _outcome == UploadRunOutcome.interrupted ||
        (_outcome == UploadRunOutcome.exception &&
            outcome != UploadRunOutcome.interrupted)) {
      return;
    }
    _outcome = outcome;
    _reason = reason;
    _failedStep = outcome == UploadRunOutcome.succeeded
        ? null
        : failedStep ??
              _stallPhase?.name ??
              _pendingStep?.name ??
              _lastCompleted?.name ??
              UploadStallPhase.preflight.name;
  }
}

enum RuntimeDiagChannel { campaignControl, communityWork, campaignControlV2 }

/// A closed vocabulary and hashed references keep untrusted native responses,
/// exception messages, credentials and file paths out of release logcat.
/// `SR_U2 ` is the payload tag (Android stdout's system tag remains `flutter`).
/// Use `logcat ... | grep -F 'SR_U2 '`; no debug/release feature gate is applied.
class RuntimeDiagnostics {
  static const tag = 'SR_U2';
  static final _reconfirmationCodes = {
    for (final reason in ReconfirmationReason.values) reason.code,
  };
  static final _reconfirmationPhases = {
    for (final phase in ReconfirmationStage.values) phase.name,
  };
  static final _reconfirmationQueueReasons = {
    for (final reason in ReconfirmationQueueReason.values) reason.code,
  };

  static void reconfirmation(
    ReconfirmationStage phase,
    ReconfirmationReason reason, {
    ReconfirmationAccessMismatch? accessMismatch,
    ReconfirmationQueueReason? queueReason,
  }) => emit(
    RuntimeDiagEvent.reconfirmation,
    RuntimeDiagStage.result,
    phase: phase.name,
    code: reason.code,
    reconfirmationAccessMismatch: accessMismatch,
    reconfirmationQueueReason: queueReason,
  );
  static bool enabled = true;

  /// Optional synchronous observer for tests. Never awaited; failures are inert.
  static void Function(String line)? sink;
  static int _sequence = 0;
  static int _calls = 0;
  static final String _source = _ref(Isolate.current.hashCode.toString());

  static const _units = {'U-M2', 'U-N', 'U-R', 'U-C.recv', 'U-C.local', 'U-G'};

  /// D124 caller tags: which code path opened a driver/unit. `slice` = the campaign slice runner,
  /// `auth_business` = an app business operation entering through [M1fAuthBusinessUnits] (named U-C.local /
  /// U-M2 as well). Without them both paths log the same unit names (U2 S20: ~143 U-C.local/min, unattributable).
  static const _callers = {'slice', 'auth_business', 'worker', 'other'};
  static const _triggers = {
    'foreground',
    'resume',
    'periodic',
    'wake',
    'worker',
    'catchup',
    'legacy_scan',
    'legacy_select',
    'install',
    'auth_entry',
    'other',
  };
  static const _zoneKey = #sr_u2_caller;
  static final Map<String, int> _runs = {};
  static final _failureRunKey = Object();
  static int _failureRuns = 0;

  /// Process-local ordering, independent of uploaded or native identifiers.
  static int failureRun() =>
      (Zone.current[_failureRunKey] as int?) ?? ++_failureRuns;

  static Future<T> uploadFailureScope<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_failureRunKey: ++_failureRuns});

  /// Runs [body] with the caller/trigger tag (and a per-process run number for a NEW caller scope). Nested
  /// scopes inherit what they do not set; a nested scope that sets no [caller] keeps the outer run number.
  /// Observation only: nothing here changes control flow.
  static Future<T> scope<T>(
    Future<T> Function() body, {
    String? caller,
    String? trigger,
  }) {
    final outer = Zone.current[_zoneKey] as Map<String, Object>?;
    final next = <String, Object>{
      'caller': caller ?? (outer?['caller'] as String?) ?? 'other',
      'trigger': trigger ?? (outer?['trigger'] as String?) ?? 'other',
      'run': caller != null
          ? (_runs[caller] = (_runs[caller] ?? 0) + 1)
          : (outer?['run'] as int? ?? 0),
    };
    return runZoned(
      body,
      zoneValues: {_zoneKey: next, _failureRunKey: failureRun()},
    );
  }

  static const _methods = {
    'recoverControl',
    'status',
    'processIncarnation',
    'issueIntentTicket',
    'laneSnapshot',
    'stageRequest',
    'executeRequest',
    'resolveRequest',
    'consumeApplied',
    'consumeRequest',
    'ackRequest',
    'cancelUnaccepted',
    'ackApplied',
    'finishOwnedScope',
    'completionProgress',
    'bootstrapActualEnd',
    'beginBootstrap',
    'bootstrapDbVerified',
    'enterOrCoalesceDriver',
    'reserveUnit',
    'enterUnit',
    'heartbeat',
    'revoke',
    'end',
    'beginWrite',
    'enterWrite',
    'abandonWrite',
    'actualTxnEnd',
    'acquireStop',
    'renewStop',
    'releaseStop',
    'drain',
    'beginProtected',
    'enterProtected',
    'closeProtected',
    'dbResetBegin',
    'dbResetComplete',
    'dbResetObserved',
    'finishDriverWithoutPlan',
    'ready',
    'finish',
  };
  // Only observed, fixed native wait codes are expected installation delays.
  // Unknown AuthFenceWait codes must remain errors and keep their hashed refs.
  static const _nativeInstallWaits = {
    'native_Coalesced',
    'native_StorageWait',
    'native_Unavailable',
  };

  // D221 control-only recovery (auth_control_adapters.dart ControlRecoveryInstallationWait): a recovery that is
  // legitimately not finished yet (the original obligation or native still waits) is an expected delay. A
  // refused/unverifiable original (`control_recovery_unverified`) stays an error: it does not resolve by itself,
  // happens once per app start (each start re-validates), and needs a bug report or the D274 path.
  static const _recoveryInstallWaits = {'control_recovery_waiting'};

  // A confirmed "sharing not selected" is the user's own state, not a wiring
  // defect: installation waits for the choice without making it an error.
  // `sharing_status_unavailable` is different — only the foreground start's
  // explicit initial-bind scope treats it as a wait (the lifecycle checks it).
  static const _sharingInstallWaits = {'sharing_not_allowed'};

  static bool isExpectedInstallWait(String code) =>
      _nativeInstallWaits.contains(code) ||
      _recoveryInstallWaits.contains(code) ||
      _sharingInstallWaits.contains(code) ||
      (isIosApp && code == 'native_Unsupported');

  static const _codes = {
    'consent_reset_resume_failed',
    'consent_reset_database_changed',
    'supplement_recapture',
    'recapture_skipped_rebuild_blocked',
    ..._nativeInstallWaits,
    // D290 카카오 끊김 확인(게이트). 값이 아니라 닫힌 결과 이름만 남긴다.
    'kakao_unlink_token',
    'kakao_unlink_connection',
    'kakao_unlink_apply',
    'unlinked',
    'notUnlinked',
    'cannotAsk',
    'badRequest',
    'noAnswer',
    'cloudWait',
    'retryWait',
    'egressRefused',
    'internalError',
    'applied',
    'auth_login_in_progress',
    'auth_session_changed',
    'AuthTransitionRequired',
    ..._recoveryInstallWaits,
    'Ready',
    'Recovering',
    'Reserved',
    'Running',
    'Granted',
    'InUse',
    'Closed',
    'Ended',
    'Fenced',
    'Revoking',
    'Stopped',
    'Busy',
    'BootstrapRequired',
    'AlreadyEntered',
    'Coalesced',
    'Drained',
    'DrainedFenced',
    'Timeout',
    'NotHeld',
    'Lost',
    'RetryPlan',
    'Published',
    'Applied',
    'ScheduleWait',
    'Suspended',
    'RejectedObsolete',
    'AlreadyClaimed',
    'AlreadyFinished',
    'Held',
    'Released',
    'InProgress',
    'Invalid',
    'Unsupported',
    'UnsupportedProcess',
    'Unavailable',
    'Fault',
    'StorageWait',
    'Stale',
    'Foreign',
    'InvalidTransition',
    'CapacityWait',
    'ProtocolUnknown',
    'Observer',
    'EnterLost',
    'none',
    'unavailable',
    'pending',
    'completed',
    'alreadyCompleted',
    'cancelled',
    'unknown',
    'installed',
    'already_installed',
    'install_join',
    'transition_provider_unavailable',
    'store_unavailable',
    // 공용 저장소·보류 작업·원문 보충·개인 저장 표시의 실패(원인 수리 검수 3회차 P3).
    'community_db_open_failed',
    // 공용 저장소 열기의 typed 실패(OWNER 원 생성 기록·F6 전송 격리 대기) — CommunityAssembly.openFailureCode.
    'community_transfer_quarantine_pending',
    // D274 §2.3·§2.4 보탬 ①: 공유 새로 시작 단계가 끝나지 못함(확인 기록 판독 실패·claim 거절·그 밖).
    'sharing_restart_request_unreadable',
    'sharing_restart_claim_refused',
    'sharing_restart_step_failed',
    // 공유 새로 시작 확인 기록 쓰기 실패(살아 있는 프로세스, 확인되지 않음).
    'sharing_restart_request_write_failed',
    'sharing_restart_setup_read_failed',
    'sharing_restart_setup_transfer_unreadable',
    'sharing_restart_setup_source_unreadable',
    'sharing_restart_setup_obligations_unreadable',
    'community_creation_root_unavailable',
    'community_creation_parent_missing',
    'community_creation_record_unreadable',
    'community_creation_record_malformed',
    'community_creation_record_foreign',
    'community_creation_write_failed',
    'community_creation_installation_unavailable',
    // 첫 실행 빈 DB 복원 후보 판정의 닫힌 사유(값·토큰·경로 없음).
    'restore_nonce_not_configured',
    'restore_nonce_demo',
    'restore_nonce_pending_import',
    'restore_nonce_shared_history',
    'restore_nonce_owner_present',
    'restore_nonce_reports_present',
    'restore_nonce_meta_blocked',
    'restore_nonce_request_failed',
    // 서버 복원 실패 기록(사용자 값·경로·원문 예외 없음).
    'restore_staging_cleanup_failed',
    'restore_unexpected_error',
    'restore_storage_busy',
    'restore_post_commit_failed',
    // 직접 카카오 주인 확인의 앱 설정 오류(네이티브 앱 키 없음) — reportOwnerFailure.
    'local_owner_not_configured',
    'owner_change_official_refresh',
    'owner_change_official_login_required',
    'owner_change_official_refresh_failed',
    'owner_change_official_scope_changed',
    'owner_change_official_generation_changed',
    'owner_change_official_snapshot_changed',
    'owner_change_personal_scope_changed',
    'owner_change_personal_file_changed',
    'owner_change_community_file_changed',
    'owner_change_community_scope_changed',
    'owner_change_direct_member_changed',
    'owner_change_verification_revision_changed',
    'owner_change_accepted_scope_changed',
    'owner_change_sharing_scope_changed',
    'owner_change_screen_lost',
    'owner_change_screen_scope_changed',
    'owner_change_attempt_used',
    'owner_change_candidate_stale',
    'owner_change_admission_scope_changed',
    'owner_change_recovery_checkpoint_changed',
    'owner_change_recovery_confirmation_required',
    // CREATION-SCOPE §4 첫 bind 거절 사유(D253 정렬: ActivationFirstBind·reader·port·activateThenFirstBind 공통).
    'creation_absent',
    'creation_unreadable',
    'creation_malformed',
    'creation_foreign',
    'creation_receipt_absent',
    'creation_receipt_malformed',
    'creation_receipt_legacy',
    'creation_binding_mismatch',
    'creation_db_mismatch',
    // 백그라운드 워커의 원 생성 판독(R1 ExistingVerified 포함) 결과.
    'creation_present',
    'creation_receipt_v2_without_record',
    'creation_file_identity_mismatch',
    'creation_file_identity_unavailable',
    // 워커 권한 준비 단계의 닫힌 phase 이름(값이 아니라 단계 이름만).
    'worker_creation',
    'creation_not_published',
    'creation_operation_changed',
    'creation_lock_busy',
    'creation_lock_changed',
    'creation_released',
    'activation_binding_changed',
    'activation_order_unknown',
    'activation_unconfirmed',
    'sql_activation_unconfirmed',
    'native_already_bound',
    'native_bound_other_db',
    // CREATION-SCOPE §5 legacy adoption gateway 거절 사유(D265, legacyAdoptionRefusalReason).
    'legacy_transferred',
    'legacy_transfer_unresolved',
    'legacy_transfer_not_transferred',
    'legacy_transfer_resume',
    'neverBound',
    'bound',
    'ledger_not_read',
    'unreadable',
    'legacy_quarantine_in_progress',
    'legacy_trace_present',
    'legacy_read_unreadable',
    'legacy_read_malformed',
    'legacy_adoption_input_malformed',
    'legacy_input_native',
    'legacy_input_owner',
    'legacy_input_quarantine',
    'legacy_native_intake_unavailable',
    'legacy_recovery_out_of_phase',
    // D221 control-only recovery routing and refusals (closed set; the detailed refusal reason stays in the
    // typed outcome, never a free value here).
    'legacy_recovery_control_only',
    'recovery_origin_unsupported',
    'control_recovery_unverified',
    'recovery_read_only',
    'recovery_pending_changed',
    'legacy_transfer_intake_failed',
    'legacy_transfer_intake_unavailable',
    'deferred_start_failed',
    'raw_backfill_retry_failed',
    'raw_backfill_wake_schedule_failed',
    'backfill_hold_display_failed',
    'personal_save_mark_failed',
    'rebuild_detail_retry_limit',
    'upload_pause_unreadable',
    'upload_pause_malformed',
    'community_recovery_gate_store_present',
    'community_recovery_failed',
    'cancel_background_jobs_failed',
    'cancel_background_jobs_fenced',
    'sharing_startup',
    'sharing_recovery_blocked',
    'sharing_status_unknown',
    'startSharingWork',
    'notificationWork',
    'serverCheck',
    'sharing_status_fresh_check',
    'sharing_status_auth_storage',
    'sharing_status_auth_fence',
    'sharing_status_storage_busy',
    'sharing_status_file',
    'legacy_recovery_history_malformed',
    'share_start_gate_decision',
    'share_start_writer_proof',
    'share_start_session',
    'share_start_proof',
    'share_start_consent',
    'share_start_gate',
    'share_start_scope',
    'share_start_job',
    'share_start_unexpected',
    'share_start_consent_missing',
    'share_start_scope_missing',
    'share_start_session_unusable',
    'share_start_owner_mismatch',
    'share_start_login_instance_missing',
    'share_start_binding_changed',
    'share_job_not_started',
    'sharing_not_allowed',
    'sharing_status_unavailable',
    'sharing_scope_changed',
    'sharing_job_admission_busy',
    'sharing_job_admission_unavailable',
    'sharing_job_lock_order',
    'config_invalid',
    'cloud_unavailable',
    'kakao_required',
    'kakao_reauth_required',
    'session_unreadable',
    'verification_required',
    'status_stale',
    'local_check_failed',
    'local_db_unavailable',
    'consent_record_pending',
    'sharing_unselected',
    'consent_required',
    'server_consent_required',
    'revoke_pending',
    'suspended',
    'official_account_mismatch',
    'official_account_taken',
    'official_account_required',
    'official_account_change_required',
    'db_owner_mismatch',
    'client_account_mismatch',
    'writer_conflict',
    'writer_superseded',
    'connection_superseded',
    'connection_suspended',
    'reconnect_preparation_failed',
    'reconnect_failed',
    'activation_failed',
    'update_required',
    'needs_foreground',
    'policy_missing',
    'policy_mismatch',
    'auth_transition_cancelled',
    'control_cleanup_pending',
    'bootstrap_cleanup_pending',
    'db_replaced',
    'db_unverified',
    'auth_session_mismatch',
    'preparation_unverified',
    'auth_transition_pending',
    'transition_pending',
    'transition_admission_busy',
    'transition_protection_unavailable',
    // Closed `AuthFenceWait.code` values raised by the transition, session
    // latch and reconfirmation guards. Kept here so a real fence wait is not
    // masked as `other` in the diagnostic record.
    'reconfirmation_changed',
    'reconfirmation_status_changed',
    'reconfirmation_native_not_ready',
    'transition_ownership_lost',
    'transition_admission_required',
    'stale_transition_base',
    'stale_transition',
    'stale_recovery',
    'auth_bootstrap_conflict',
    'auth_bootstrap_required',
    'auth_target_invalid',
    'login_instance_reused',
    'operation_invalid',
    'operation_reused',
    'pending_descriptor_unknown',
    'preparation_declined',
    'scope_transition_identity_changed',
    'session_latch_busy',
    'session_latch_unsupported_platform',
    'native_cleanup_pending',
    'bootstrap_unavailable',
    'bootstrap_observed',
    'bootstrap_no_grant',
    'bootstrap_failed',
    'BootstrapReady',
    'db_local_verified',
    'progress',
    'yieldProgress',
    'noProgress',
    'waitExternal',
    'blocked',
    'gate_closed',
    'backoff',
    'bound_unknown',
    'skipped',
    'stable',
    'transitioning',
    'logged_out',
    'reauth_required',
    'login',
    'logout',
    'reauth',
    'officialScope',
    'modeClear',
    'bootstrapLogout',
    'unit',
    'driver',
    'write',
    'protected',
    'bootstrap',
    'claimed',
    'legacy',
    'executed',
    'deferred',
    'failed',
    'yield',
    'stopped',
    'failure',
    // DbOptimize 사용자 노출 note의 닫힌 어휘(화면에는 쉬운 말만, 종류는 여기로).
    // 바꾸면 test/services/db_optimize_user_text_test.dart의 매핑 표도 함께 고친다.
    'local_reparse_record_failed',
    'community_store_unavailable',
    'personal_saved_sharing_mark_pending',
    'lease_busy',
    'fetch_failed',
    'fetch_failed_retryable',
    'missing_result',
    'timeout',
    'no_report',
    'row_changed',
    'parse_failed',
    'incomplete',
    'end_unconfirmed',
    'close_unconfirmed',
    'abandon_unconfirmed',
    'unused_end_unconfirmed',
    'unused_close_unconfirmed',
  };

  // AuthControlBootstrap returns a fixed outcome or a closed refusal reason.
  // Only the installation/recovery events can serialize it with this prefix.
  static final _authStartupCodes = {
    ..._codes,
    for (final reason in const {
      'bootstrap_no_grant',
      'bootstrap_observed',
      'bootstrap_failed',
      'Recovering',
      'Busy',
      'Stale',
      'StorageWait',
      'InvalidTransition',
      'legacy_transferred',
      'legacy_transfer_unresolved',
      'legacy_quarantine_in_progress',
      'legacy_trace_present',
      'legacy_read_unreadable',
      'legacy_read_malformed',
      'legacy_native_intake_unavailable',
      'legacy_recovery_out_of_phase',
      'legacy_recovery_control_only',
      'creation_absent',
      'creation_unreadable',
      'creation_malformed',
      'creation_foreign',
      'creation_binding_mismatch',
      'creation_db_mismatch',
      'creation_not_published',
      'creation_operation_changed',
      'creation_lock_busy',
      'creation_lock_changed',
      'creation_released',
      'activation_binding_changed',
      'activation_order_unknown',
      'activation_unconfirmed',
      'sql_activation_unconfirmed',
      'native_already_bound',
      'native_bound_other_db',
    })
      'bootstrap_$reason',
  };

  static const _bootstrapPhases = {
    ..._codes,
    'preparing',
    'waitingForWorker',
    'changedFamily',
    'ready',
    'nativeValidControlRow',
    'creatorReceipt',
    'activationTrace',
    'currentGenerationTrace',
    'canonicalUuid',
    'personalAccountChangePhase',
    'personalAccountChangePending',
    'sharedJournal',
    'sharedReceipt',
    'sharedContext',
    'sharedAuthAuthority',
    'sharedAccessEvidence',
    'exchangeHistory',
    'recoveryHistory',
    'leaseName',
    'leaseValue',
    'authRefreshLease',
    'challengeQueue',
    'statusTimestamp',
    'authGeneration',
    'migrationTable',
    'communityMeta',
    'communityTable',
    'secureInventory',
    'ownerUnverified',
  };

  static void sharingStatusFailure(Object error, SharingStatusCheck check) {
    final target = switch (error) {
      AuthFreshSharingRequired() => 'sharing_status_fresh_check',
      AuthStorageWait() => 'sharing_status_auth_storage',
      AuthFenceWait() => 'sharing_status_auth_fence',
      DatabaseStorageBusy() => 'sharing_status_storage_busy',
      FileSystemException() => 'sharing_status_file',
      _ => null,
    };
    emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      code: 'sharing_status_unknown',
      phase: check.name,
      target: target,
      error: error,
    );
  }

  static void legacyRecoveryHistoryMalformed(
    LegacyRecoveryHistoryInput input,
  ) => emit(
    RuntimeDiagEvent.bootstrap,
    RuntimeDiagStage.error,
    code: 'legacy_recovery_history_malformed',
    target: 'legacy_input_owner',
    phase: input.name,
  );

  /// Codes shared by the setup notice and its sanitized diagnostic.
  static String? knownShareStartCode(String? code) =>
      _codes.contains(code) ? code : null;

  static const _stallCodes = {
    ..._codes,
    'unexpected',
    'internal',
    'client_mode',
    'needs_auth',
    'needs_consent',
    'busy_other_run',
    // The app-isolate pump was started without the assembled sharing service.
    // This is a wiring defect, not the expected "not assembled yet" wait (the
    // pump is installed only after the service exists).
    'upload_sharing_unbound',
    'deletion_cleanup_pending',
    'gate_not_fresh',
    'gate_retry_scheduled',
    'upload_due_read_failed',
    'ownership_blocked',
    'ownership_control_changed',
    'ownership_control_invalid',
    'ownership_snapshot_pending',
    'ownership_refresh_pending',
    'ownership_snapshot_expired',
    'access_denial_changed',
    'work_generation_changed',
    'scope_changed',
    'db_incarnation_unavailable',
    'write_context_required',
    'original_operation_changed',
    'legacy_admission_unavailable',
    'writer_epoch_missing',
    'fresh_status_required',
    'upload_trigger_invalid',
    'context_mismatch',
    'capability_unavailable',
    'normal_admission_busy',
    'normal_admission_unavailable',
    'native_execution_unavailable',
    'native_Recovering',
    'native_BootstrapRequired',
    'auth_authority_unavailable',
    'driver_StorageWait',
    'driver_Busy',
    'driver_Stopped',
    'driver_Coalesced',
    'unit_StorageWait',
    'unit_Busy',
    'unit_Stopped',
    'root_broker_unavailable',
    'sync_participation_ended',
    'sync_participation_scope_changed',
    'manifest_busy_upload_lease',
    'manifest_no_context',
    'manifest_no_token',
    'manifest_paused',
    'manifest_auth',
    'manifest_consent_required',
    'manifest_writer_required',
    'manifest_rate_limited',
    'manifest_server_error',
    'manifest_network',
    'manifest_invalid_response',
    // A failed retry-write is a storage wait, not an attestation exchange.
    // Keeping it in the stall vocabulary stops it from being logged as
    // `unexpected`/`attestation_exchange`.
    'storage_wait',
    'normal_writer_closed',
    'cloud_cooldown',
  };

  /// Closed outputs of [_uploadError]/[_error], plus every allowlisted code.
  ///
  /// Used only for the `original`/`cause` detail fields on an upload stall
  /// record. It is never used to widen `_codes`, so the setup-notice vocabulary
  /// (`knownShareStartCode`) stays unchanged.
  static final _uploadDetailCodes = <String>{
    ..._stallCodes,
    'timeout',
    'socket',
    'http',
    'sqlite_busy',
    'auth_fence_wait',
    'v3_failure',
    'attestation_exchange',
    'sqlite',
    'platform',
    'missing_plugin',
    'state',
    'argument',
    'format',
    'other',
    for (final code in CreationScopeFailure.values)
      'creation_scope_${code.name}',
  };
  static final _stallPhases = UploadStallPhase.values
      .map((p) => p.name)
      .toSet();
  static final _stallClock = Stopwatch()..start();
  static final _lastStall = <(UploadStallPhase, String), int>{};
  static const _uploadLogIntervalMs = 30000;
  static final _uploadStepPhases = UploadStep.values.map((p) => p.name).toSet();
  static final _lastUploadStep = <UploadStep, int>{};
  static final _lastUploadJoin = <UploadJoin, int>{};
  static final _uploadProgressKey = Object();
  static int _uploadStepCall = 0;

  static UploadProgress? get currentUploadProgress {
    final progress = Zone.current[_uploadProgressKey] as UploadProgress?;
    return progress?._ended == true ? null : progress;
  }

  static Future<T> withUploadProgress<T>(
    UploadProgress progress,
    Future<T> Function() action,
  ) => runZoned(action, zoneValues: {_uploadProgressKey: progress});

  static const _uploadTriggers = {
    'realtime',
    'recovery',
    'manual',
    'midnight',
    'reshare',
    'rebuild',
  };
  static const _uploadResultOutcomes = {
    'sent': UploadRunOutcome.succeeded,
    'no_pending': UploadRunOutcome.succeeded,
    'server_superseded': UploadRunOutcome.succeeded,
    'cooldown': UploadRunOutcome.waiting,
    'busy_other_run': UploadRunOutcome.waiting,
    'more_pending': UploadRunOutcome.waiting,
    'partial': UploadRunOutcome.waiting,
    'not_due': UploadRunOutcome.waiting,
    'ownership_unconfirmed': UploadRunOutcome.waiting,
    'gate_retry_scheduled': UploadRunOutcome.waiting,
    'needs_auth': UploadRunOutcome.rejected,
    'needs_consent': UploadRunOutcome.rejected,
    'blocked_gate': UploadRunOutcome.rejected,
    'writer_superseded': UploadRunOutcome.rejected,
    'ownership_blocked': UploadRunOutcome.rejected,
    'failed': UploadRunOutcome.rejected,
  };

  static Future<T> traceUploadRun<T>(
    UploadProgress progress,
    String trigger,
    Future<T> Function() action,
  ) => withUploadProgress(progress, () async {
    progress._advance();
    progress._started = true;
    _uploadRunEvent(progress, trigger, RuntimeDiagStage.start);
    try {
      return await action();
    } catch (error, stack) {
      uploadRunException(error, stack);
      rethrow;
    } finally {
      uploadRunEnded(progress, trigger);
    }
  });

  static void uploadRunResult(
    String result, {
    String? errorCode,
    bool retrySharingGate = false,
    UploadStallPhase? phase,
  }) {
    final progress = currentUploadProgress;
    if (progress == null) return;
    final outcome = result == 'blocked_gate' && retrySharingGate
        ? UploadRunOutcome.waiting
        : _uploadResultOutcomes[result] ?? UploadRunOutcome.rejected;
    final reason = outcome == UploadRunOutcome.succeeded
        ? result
        : errorCode ?? result;
    progress._finish(
      outcome,
      _uploadResultOutcomes.containsKey(reason) || _stallCodes.contains(reason)
          ? reason
          : 'other',
      failedStep: phase?.name,
    );
  }

  static void uploadRunException(
    Object error,
    StackTrace stack, {
    UploadStallPhase? phase,
  }) {
    final progress = currentUploadProgress;
    if (progress == null) return;
    final failure = progress._stepFailure;
    final propagated =
        identical(failure?.error, error) &&
        identical(failure?.stack, stack) &&
        identical(failure?.parent, progress._pending.lastOrNull?.$1);
    progress._finish(
      UploadRunOutcome.exception,
      _uploadError(error),
      failedStep: propagated ? failure!.step.name : phase?.name,
    );
  }

  static void uploadRunInterrupted(
    UploadProgress progress, {
    bool rewired = false,
  }) {
    progress._finish(
      UploadRunOutcome.interrupted,
      rewired ? 'rewired' : 'stopped',
      failedStep: progress._pendingStep?.name,
    );
  }

  static void uploadRunEnded(UploadProgress progress, String trigger) {
    if (progress._ended) return;
    if (progress._outcome == null) {
      progress._finish(UploadRunOutcome.exception, 'other');
    }
    progress._ended = true;
    _uploadRunEvent(progress, trigger, RuntimeDiagStage.ended);
  }

  static void _uploadRunEvent(
    UploadProgress progress,
    String trigger,
    RuntimeDiagStage stage,
  ) {
    if (!enabled) return;
    try {
      _write({
        'v': 1,
        'pid': pid,
        'source': _source,
        'seq': ++_sequence,
        'event': RuntimeDiagEvent.uploadRun.name,
        'stage': stage.name,
        'upload_run': progress.uploadRun,
        'trigger': _uploadTriggers.contains(trigger) ? trigger : 'other',
        'last_progress_at': progress._lastProgressAt.toIso8601String(),
        if (stage == RuntimeDiagStage.ended) ...{
          'outcome': progress._outcome!.name,
          'reason': progress._reason!,
          'failed_step': ?progress._failedStep,
          'last_completed': ?progress._lastCompleted?.name,
        },
      });
    } catch (_) {
      // A diagnostic sink cannot change an upload's result.
    }
  }

  static void uploadJoined(UploadJoin join, UploadProgress progress) {
    if (!enabled || !progress._started || progress._ended) return;
    final now = _stallClock.elapsedMilliseconds;
    final last = _lastUploadJoin[join];
    if (last != null && now - last < _uploadLogIntervalMs) return;
    _lastUploadJoin[join] = now;
    emit(
      RuntimeDiagEvent.uploadJoin,
      RuntimeDiagStage.observed,
      join: join,
      joinedUploadRun: progress.uploadRun,
      pendingUploadStep: progress._pendingStep,
      lastCompletedUploadStep: progress._lastCompleted,
    );
  }

  /// A sampled start always has a matching result or error. If a suppressed
  /// call is still pending at the end of the window, emit its start then.
  /// The timer only observes the wait and never finishes the operation.
  static Future<T> uploadStep<T>(
    UploadStep phase,
    Future<T> Function() action,
  ) async {
    final progress = currentUploadProgress;
    if (!enabled && progress == null) return action();
    final parent = progress?._pending.lastOrNull?.$1;
    final marker = Object();
    if (progress != null) {
      progress._pending.add((marker, phase));
      progress._advance();
    }
    Timer? sample;
    int? call;
    void start() {
      final now = _stallClock.elapsedMilliseconds;
      final last = _lastUploadStep[phase];
      final remaining = last == null ? 0 : _uploadLogIntervalMs - (now - last);
      if (remaining > 0) {
        sample = Timer(Duration(milliseconds: remaining), start);
        return;
      }
      _lastUploadStep[phase] = now;
      call = ++_uploadStepCall;
      emit(
        RuntimeDiagEvent.uploadStep,
        RuntimeDiagStage.start,
        phase: phase.name,
        call: call,
      );
    }

    if (enabled) start();
    var stage = RuntimeDiagStage.error;
    try {
      final result = await action();
      stage = RuntimeDiagStage.result;
      return result;
    } catch (error, stack) {
      if (progress != null) {
        final nested = progress._stepFailure;
        // Preserve the innermost phase only when its error reaches its parent.
        // A later sibling can throw the same const exception at another phase.
        final propagated =
            identical(nested?.error, error) &&
            identical(nested?.stack, stack) &&
            identical(nested?.parent, marker);
        progress._stepFailure = (
          error: error,
          stack: stack,
          step: propagated ? nested!.step : phase,
          parent: parent,
        );
      }
      rethrow;
    } finally {
      sample?.cancel();
      if (progress != null) {
        progress._pending.removeWhere((step) => identical(step.$1, marker));
        progress._advance();
        if (stage == RuntimeDiagStage.result) progress._lastCompleted = phase;
      }
      if (call != null) {
        emit(RuntimeDiagEvent.uploadStep, stage, phase: phase.name, call: call);
      }
    }
  }

  @visibleForTesting
  static void resetUploadStallsForTest() {
    _lastStall.clear();
    _lastUploadStep.clear();
    _lastUploadJoin.clear();
  }

  static String? _closedErrorCode(Object? error) {
    final code = switch (error) {
      AuthFenceWait(:final code) => code,
      ControlError(:final code) => code,
      ControlV2NativeError(:final code) => code,
      ControlV2Wait(:final reason) => reason,
      AttestationExchangeFailure(:final code) => code,
      StateError(message: final String message)
          when message == 'sync_participation_ended' ||
              message == 'sync_participation_scope_changed' =>
        message,
      _ => null,
    };
    return _stallCodes.contains(code) ? code : null;
  }

  /// Observe one reason per phase at the upload controller's 30s back-off floor.
  /// Repeated wake requests must not turn a stalled upload into a logcat loop.
  static void uploadStall(
    UploadStallPhase phase, {
    String? code,
    Object? error,
    String? originalCode,
    String? causeCode,
    String? manifestLeaseStage,
    int? manifestPagesRead,
    AdmissionRefusalSource? refusal,
    AdmissionWorkEntry? holderEntry,
    bool? holderShortSql,
    bool? holderDead,
    int? leaseRemainingMs,
    UploadLeaseScope? leaseScope,
    UploadWakeSource? wakeSource,
    int? freezeGapMs,
  }) {
    currentUploadProgress?._stallPhase = phase;
    if (!enabled) return;
    final reason = _stallCodes.contains(code)
        ? code!
        : _closedErrorCode(error) ?? (error == null ? 'blocked' : 'unexpected');
    final stage =
        const {'acquire', 'renew', 'commit'}.contains(manifestLeaseStage)
        ? manifestLeaseStage
        : null;
    final key = (phase, stage == null ? reason : '$reason/$stage');
    final now = _stallClock.elapsedMilliseconds;
    final last = _lastStall[key];
    if (last != null && now - last < _uploadLogIntervalMs) return;
    _lastStall[key] = now;
    emit(
      RuntimeDiagEvent.uploadStall,
      RuntimeDiagStage.error,
      phase: phase.name,
      code: reason,
      error: error,
      originalCode: originalCode,
      causeCode: causeCode,
      manifestLeaseStage: stage,
      manifestPagesRead: manifestPagesRead,
      refusal: refusal,
      holderEntry: holderEntry,
      holderShortSql: holderShortSql,
      holderDead: holderDead,
      leaseRemainingMs: leaseRemainingMs,
      leaseScope: leaseScope,
      wakeSource: wakeSource,
      freezeGapMs: freezeGapMs,
    );
  }

  /// An expected upload gate wait: the sharing service is assembled but the
  /// user has not selected sharing, so the readiness check refuses without a
  /// server read. Observation only ([RuntimeDiagStage.observed]); the caller
  /// must not reserve a retry timer for it. A real denial or an exception keeps
  /// [uploadStall]'s error record.
  static void uploadGateWait(
    UploadStallPhase phase, {
    required String code,
    UploadWakeSource? wakeSource,
    int? freezeGapMs,
  }) {
    currentUploadProgress?._stallPhase = phase;
    if (!enabled) return;
    final reason = _stallCodes.contains(code) ? code : 'blocked';
    final key = (phase, reason);
    final now = _stallClock.elapsedMilliseconds;
    final last = _lastStall[key];
    if (last != null && now - last < _uploadLogIntervalMs) return;
    _lastStall[key] = now;
    emit(
      RuntimeDiagEvent.uploadStall,
      RuntimeDiagStage.observed,
      phase: phase.name,
      code: reason,
      wakeSource: wakeSource,
      freezeGapMs: freezeGapMs,
    );
  }

  /// A same-family admission refusal outside an upload attempt (owner change).
  /// [code] stays in the existing closed vocabulary.
  static void admission(
    AdmissionRefusalSource refusal, {
    AdmissionWorkEntry holderEntry = AdmissionWorkEntry.unknown,
    bool? holderShortSql,
    bool? holderDead,
    String code = 'normal_admission_busy',
  }) => emit(
    RuntimeDiagEvent.admission,
    RuntimeDiagStage.error,
    code: code,
    refusal: refusal,
    holderEntry: holderEntry,
    holderShortSql: holderShortSql,
    holderDead: holderDead,
  );

  /// One collector participation permit event. [permit] is a short
  /// process-local sequence, never an owner/lease identifier. Each stage is
  /// recorded once per permit.
  static final Map<ParticipationStage, Set<int>> _participationSeen = {
    for (final stage in ParticipationStage.values) stage: <int>{},
  };

  static void participation(
    ParticipationStage stage, {
    int? permit,
    bool? granted,
    ParticipationIssueRefusal? refusal,
    ParticipationEndReason? reason,
  }) {
    if (!enabled) return;
    if (permit != null) {
      final seen = _participationSeen[stage]!;
      if (!seen.add(permit)) return;
      if (seen.length > 1024) seen.remove(seen.first);
    }
    try {
      final record = <String, Object>{
        'v': 1,
        'pid': pid,
        'source': _source,
        'seq': ++_sequence,
        'event': RuntimeDiagEvent.participation.name,
        'stage': stage.name,
        if (permit != null && permit >= 0) 'permit': permit,
        'granted': ?granted,
        if (refusal != null) 'refusal': refusal.name,
        if (reason != null) 'reason': reason.name,
      };
      _write(record);
    } catch (_) {
      // A diagnostic sink cannot change a permit's lifetime.
    }
  }

  @visibleForTesting
  static void resetParticipationForTest() {
    for (final seen in _participationSeen.values) {
      seen.clear();
    }
  }

  /// Monotonic process-local ticket number for [admissionTicket]. It joins the
  /// acquisition of one admission lease with its `released`/`expired` record.
  /// It is never an owner, lease, account or request identifier.
  static int _admissionTicketSequence = 0;

  static int nextAdmissionTicket() => ++_admissionTicketSequence;

  @visibleForTesting
  static void resetAdmissionTicketsForTest() => _admissionTicketSequence = 0;

  /// One admission ticket lifecycle record (issue 100). Closed enums only: the
  /// lease owner, pid/uuid, account and any free text never enter the record.
  /// A sink failure is isolated from the acquisition/release control flow.
  static void admissionTicket(
    AdmissionTicketStage stage, {
    required AdmissionLeaseKind leaseKind,
    required AdmissionHolderKind holderKind,
    int? ticket,
    AdmissionTicketReason reason = AdmissionTicketReason.normal,
  }) {
    if (!enabled) return;
    try {
      final record = <String, Object>{
        'v': 1,
        'pid': pid,
        'source': _source,
        'seq': ++_sequence,
        'event': RuntimeDiagEvent.admissionTicket.name,
        'stage': stage.name,
        'lease_kind': leaseKind.name,
        'holder_kind': holderKind.name,
        if (ticket != null && ticket >= 0) 'ticket': ticket,
        'reason': reason.name,
      };
      _write(record);
    } catch (_) {
      // A diagnostic sink cannot change an admission ticket's lifetime.
    }
  }

  static final _typeName = RegExp(r'^[A-Za-z_][A-Za-z_0-9]{0,95}$');

  static String _ref(String value) =>
      'h:${sha256.convert(utf8.encode(value)).toString().substring(0, 16)}';

  static String _error(Object error) => switch (error) {
    DatabaseStorageBusy() => 'sqlite_busy',
    FileSystemException() => 'io',
    TimeoutException() => 'timeout',
    DatabaseException() => 'sqlite',
    PlatformException() => 'platform',
    MissingPluginException() => 'missing_plugin',
    StateError() => 'state',
    ArgumentError() => 'argument',
    FormatException() => 'format',
    // OWNER typed 실패는 코드까지 남긴다(자체 enum이라 안전, 외부 입력 아님).
    CreationScopeException(:final code) => 'creation_scope_${code.name}',
    _ => 'other',
  };

  static const _restoreFailureCodes = {
    'restore_staging_cleanup_failed',
    'restore_unexpected_error',
    'restore_storage_busy',
    'restore_post_commit_failed',
  };

  static const _restoreFailurePhases = {
    'fresh',
    'fillMissing',
    'overwrite',
    'overwrite_commit',
    'overwrite_discard',
    'staging_cleanup',
    'post_commit_owner',
    'post_commit_count',
    'post_commit_refresh',
  };

  static const _platformCodes = {
    'FILE_STORAGE',
    'PICKER',
    'IO',
    'SECURITY',
    'UNAVAILABLE',
    'BUSY',
  };

  static const _platformMethods = {
    'dbValidateFile',
    'dbDrain',
    'dbExchange',
    'dbConnect',
    'dbRelease',
    'dbResolve',
    'dbCheckExclusiveOpen',
    'dbCheck',
    'dbWrite',
    'dbBorrow',
    'dbTag',
    'dbIdentity',
    'dbPublishNoReplace',
    'dbNoBackupRoot',
    'dbEnsureDatabaseParent',
    'removePrivate',
    'movePrivate',
  };

  /// 서버 복원 경로가 예기치 않게 멈췄거나 스테이징 정리에 실패했을 때 남기는
  /// 닫힌 기록. 경로·예외 문구·사용자 자료는 절대 넣지 않는다.
  static void restoreFailure({
    required String code,
    required String phase,
    required Object error,
  }) {
    if (!enabled) return;
    try {
      final record = <String, Object>{
        'v': 1,
        'pid': pid,
        'source': _source,
        'seq': ++_sequence,
        'event': RuntimeDiagEvent.channel.name,
        'stage': RuntimeDiagStage.error.name,
        'code': _restoreFailureCodes.contains(code) ? code : 'other',
        'phase': _restoreFailurePhases.contains(phase) ? phase : 'other',
        'error': error is DatabaseStorageBusy ? 'storage_busy' : _error(error),
      };
      if (error is PlatformException) {
        final rawCode = error.code;
        if (_platformCodes.contains(rawCode)) {
          record['platform_code'] = rawCode;
        } else {
          record['platform_code'] = 'other';
          record['platform_code_ref'] = _ref(rawCode);
        }
        final details = error.details;
        final method = details is Map ? details['method'] : null;
        if (method is String) {
          if (_platformMethods.contains(method)) {
            record['platform_method'] = method;
          } else {
            record['platform_method'] = 'other';
            record['platform_method_ref'] = _ref(method);
          }
        }
      }
      _write(record);
    } catch (_) {
      // 진단은 호출자의 결과·예외를 바꾸지 않는다.
    }
  }

  static String _uploadError(Object error) => switch (error) {
    TimeoutException() => 'timeout',
    SocketException() => 'socket',
    HttpException() => 'http',
    DatabaseStorageBusy() => 'sqlite_busy',
    AuthFenceWait(:final code) when code == 'busy_other_run' => code,
    AuthFenceWait() => 'auth_fence_wait',
    // V3Failure extends AttestationExchangeFailure for retry semantics, but it
    // is not a Play Integrity exchange failure. Classify it before the base so
    // a storage/queue failure is never reported as `attestation_exchange`.
    V3Failure(:final code) when _stallCodes.contains(code) => code,
    V3Failure() => 'v3_failure',
    AttestationExchangeFailure(:final code) when _stallCodes.contains(code) =>
      code,
    AttestationExchangeFailure() => 'attestation_exchange',
    _ => _error(error),
  };

  /// Closed, sanitized reason for an upload failure.
  ///
  /// A code already in the stall vocabulary is preserved; otherwise the same
  /// closed classifier used for run summaries applies. Dynamic strings never
  /// enter the record.
  static String uploadErrorCode(Object error) =>
      _closedErrorCode(error) ?? _uploadError(error);

  /// All dynamic strings are either exact allowlist members or SHA-256 refs.
  /// No map/payload or error.toString() can enter the emitted record.
  static void emit(
    RuntimeDiagEvent event,
    RuntimeDiagStage stage, {
    String? code,
    String? target,
    String? phase,
    String? unit,
    String? operation,
    String? db,
    String? handle,
    String? parent,
    String? request,
    String? ledger,
    String? process,
    String? engine,
    int? generation,
    int? call,
    RuntimeDiagChannel? channel,
    String? method,
    bool? grant,
    bool? replayed,
    int? participants,
    int? permits,
    int? barriers,
    ControlCapacitySnapshot? capacity,
    int? failureMask,
    Object? error,
    String? originalCode,
    String? causeCode,
    ReconfirmationAccessMismatch? reconfirmationAccessMismatch,
    ReconfirmationQueueReason? reconfirmationQueueReason,
    String? manifestLeaseStage,
    int? manifestPagesRead,
    UploadJoin? join,
    int? joinedUploadRun,
    UploadStep? pendingUploadStep,
    UploadStep? lastCompletedUploadStep,
    AdmissionRefusalSource? refusal,
    AdmissionWorkEntry? holderEntry,
    bool? holderShortSql,
    bool? holderDead,
    int? leaseRemainingMs,
    UploadLeaseScope? leaseScope,
    UploadWakeSource? wakeSource,
    int? freezeGapMs,
  }) {
    if (failureMask != null &&
        (event != RuntimeDiagEvent.bootstrap ||
            failureMask <= 0 ||
            failureMask >= 1 << TransferFailure.values.length)) {
      throw ArgumentError('invalid F6 failure mask');
    }
    if (!enabled) return;
    try {
      final uploadRun = switch (event) {
        RuntimeDiagEvent.uploadJoin => joinedUploadRun,
        RuntimeDiagEvent.uploadStep ||
        RuntimeDiagEvent.uploadStall => currentUploadProgress?.uploadRun,
        _ => null,
      };
      final record = <String, Object>{
        'v': 1,
        'upload_run': ?uploadRun,
        if (event == RuntimeDiagEvent.uploadStall &&
            const {'acquire', 'renew', 'commit'}.contains(manifestLeaseStage))
          'manifest_lease_stage': manifestLeaseStage!,
        if (event == RuntimeDiagEvent.uploadStall &&
            manifestPagesRead != null &&
            manifestPagesRead >= 0)
          'manifest_pages_read': manifestPagesRead,
        if (event == RuntimeDiagEvent.uploadJoin) ...{
          if (join != null) 'join': join.name,
          if (pendingUploadStep != null)
            'pending_phase': pendingUploadStep.name,
          if (lastCompletedUploadStep != null)
            'last_completed': lastCompletedUploadStep.name,
        },
        if (event == RuntimeDiagEvent.uploadStall ||
            event == RuntimeDiagEvent.admission) ...{
          if (refusal != null) 'refusal': refusal.name,
          if (holderEntry != null) 'holder_entry': holderEntry.name,
          'holder_short_sql': ?holderShortSql,
          'holder_dead': ?holderDead,
        },
        'pid': pid,
        'source': _source,
        'seq': ++_sequence,
        'event': event.name,
        'stage': stage == RuntimeDiagStage.tBegin ? 'T_begin' : stage.name,
      };
      if (event == RuntimeDiagEvent.uploadStall) {
        // Detail fields keep the closed vocabulary and never create `_ref`
        // keys: an unknown value becomes 'other'.
        if (leaseRemainingMs != null && leaseRemainingMs >= 0) {
          record['lease_remaining_ms'] = leaseRemainingMs;
        }
        if (leaseScope != null) record['lease_scope'] = leaseScope.code;
        if (wakeSource != null) record['wake_source'] = wakeSource.code;
        if (freezeGapMs != null && freezeGapMs >= 0) {
          record['freeze_gap_ms'] = freezeGapMs;
        }
        if (originalCode != null) {
          record['original'] = _uploadDetailCodes.contains(originalCode)
              ? originalCode
              : 'other';
        }
        if (causeCode != null) {
          record['cause'] = _uploadDetailCodes.contains(causeCode)
              ? causeCode
              : 'other';
        }
      }
      if (capacity != null) record['control_capacity'] = capacity.toJson();
      if (failureMask != null) record['failure_mask'] = failureMask;
      if (event == RuntimeDiagEvent.reconfirmation &&
          phase == ReconfirmationStage.maintenanceAccess.name &&
          code == ReconfirmationReason.maintenanceMismatch.code &&
          reconfirmationAccessMismatch != null) {
        record['reason'] = reconfirmationAccessMismatch.code;
        if (reconfirmationAccessMismatch ==
                ReconfirmationAccessMismatch.outboxScope &&
            reconfirmationQueueReason != null) {
          record['queue'] =
              _reconfirmationQueueReasons.contains(
                reconfirmationQueueReason.code,
              )
              ? reconfirmationQueueReason.code
              : 'other';
        }
      }
      void value(String key, String? text, Set<String> allowed) {
        if (text == null) return;
        record[key] = allowed.contains(text) ? text : 'other';
        if (uploadRun == null && !allowed.contains(text)) {
          record['${key}_ref'] = _ref(text);
        }
      }

      void ref(String key, String? text) {
        if (uploadRun == null && text != null) {
          record['${key}_ref'] = _ref(text);
        }
      }

      void count(String key, int? n) {
        if (n != null && n >= 0) record[key] = n;
      }

      final callerTag = Zone.current[_zoneKey] as Map<String, Object>?;
      if (callerTag != null) {
        value('caller', callerTag['caller'] as String, _callers);
        value('trigger', callerTag['trigger'] as String, _triggers);
        count('run', callerTag['run'] as int);
      }
      const channelCaptureCodes = {
        'capture_retry_resolution',
        'absent_from_official_list',
      };
      value('code', code, switch (event) {
        RuntimeDiagEvent.reconfirmation => _reconfirmationCodes,
        RuntimeDiagEvent.uploadStall ||
        RuntimeDiagEvent.admission => _stallCodes,
        RuntimeDiagEvent.authInstall || RuntimeDiagEvent.authRecovery =>
          isIosApp
              ? {..._authStartupCodes, 'native_Unsupported'}
              : _authStartupCodes,
        RuntimeDiagEvent.channel => isIosApp
            ? {..._codes, ...channelCaptureCodes, 'native_Unsupported'}
            : {..._codes, ...channelCaptureCodes},
        _ => isIosApp ? {..._codes, 'native_Unsupported'} : _codes,
      });
      value('target', target, _codes);
      value('phase', phase, switch (event) {
        RuntimeDiagEvent.bootstrap => _bootstrapPhases,
        RuntimeDiagEvent.reconfirmation => _reconfirmationPhases,
        RuntimeDiagEvent.uploadStall => _stallPhases,
        RuntimeDiagEvent.uploadStep => _uploadStepPhases,
        RuntimeDiagEvent.channel => {..._codes, ...channelCaptureCodes},
        _ => _codes,
      });
      value('unit', unit, _units);
      value('method', method, _methods);
      ref('op', operation);
      ref('db', db);
      ref('handle', handle);
      ref('parent', parent);
      ref('request', request);
      ref('ledger', ledger);
      ref('process', process);
      ref('engine', engine);
      count('generation', generation);
      count('call', call);
      count('participants', participants);
      count('permits', permits);
      count('barriers', barriers);
      if (channel != null) {
        record['channel'] = switch (channel) {
          RuntimeDiagChannel.campaignControl => 'campaign_control_v1',
          RuntimeDiagChannel.communityWork => 'community_work',
          RuntimeDiagChannel.campaignControlV2 => 'campaign_control_v2',
        };
      }
      if (grant != null) record['grant'] = grant;
      if (replayed != null) record['replayed'] = replayed;
      if (error != null) {
        record['error'] = event == RuntimeDiagEvent.uploadStall
            ? _uploadError(error)
            : _error(error);
        // Class name only (no message, no stack); the closed shape mirrors
        // failureLocation/localDb so a real failure is classifiable without
        // guessing it from a single closed `error` group.
        if (stage == RuntimeDiagStage.error) {
          final type = error.runtimeType.toString();
          record['error_type'] = _typeName.hasMatch(type) ? type : 'other';
        }
      }
      _write(record);
    } catch (_) {
      // Observability never changes the caller's grant, return, exception or
      // original Future/Close obligation. In particular there is no retry here.
    }
  }

  static void _write(Map<String, Object> record) {
    RecentFailureBuffer.record(record);
    final line = '$tag ${jsonEncode(record)}';
    final output = sink;
    if (output != null) {
      output(line);
    } else {
      // stdout remains present in Android release.
      // ignore: avoid_print
      print(line);
    }
  }

  // A VM frame must end in a source location from one of the app packages.
  // Only the basename and line are extracted. Never emit the frame text.
  static final _appFrame = RegExp(
    r'^#[0-9]+[ \t]+[^()\r\n]+[ \t]+\(package:'
    r'(?:safetyreport|community_attestation|app_file_storage)/'
    r'(?:[A-Za-z_][A-Za-z0-9_-]*/)*([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\.dart)'
    r':([1-9][0-9]{0,6})(?::[0-9]+)?\)$',
  );

  static void failureLocation(
    RuntimeDiagFailureStage stage,
    Object error,
    StackTrace stack, {
    int? run,
  }) {
    if (!enabled) return;
    try {
      final type = error.runtimeType.toString();
      final progress = currentUploadProgress;
      final record = <String, Object>{
        'v': 1,
        'pid': pid,
        'source': _source,
        'seq': ++_sequence,
        'event': 'failureLocation',
        'stage': stage.name,
        'run': run ?? failureRun(),
        if (progress != null) 'upload_run': progress.uploadRun,
        'error': error is TypeError ? 'type' : _error(error),
        'error_type': _typeName.hasMatch(type) ? type : 'other',
      };
      for (final line in const LineSplitter().convert(stack.toString())) {
        final frame = _appFrame.firstMatch(line.trimRight());
        if (frame == null) continue;
        record['file'] = frame[1]!;
        record['line'] = int.parse(frame[2]!);
        break;
      }
      _write(record);
    } catch (_) {
      // Observation cannot replace the original failure or cleanup.
    }
  }

  static const _localDbSteps = {
    'open',
    'open_ordinary',
    'gate_owner',
    'gate_adopt',
    'gate_refresh',
    'gate_deactivate',
    'activation_context_write',
    'activation_context_read',
    'activation_reconnect_read',
    'activation_reconnect_replay',
    'activation_verified_outbox',
    'publish_deferred',
  };
  static const _localDbMethods = {
    'dbConnect',
    'dbDrain',
    'dbExchange',
    'dbWrite',
    'dbCheck',
    'dbCheckExclusiveOpen',
    'dbRelease',
    'dbResolve',
    'dbValidateFile',
  };
  static final _holderKey = RegExp(
    r'^(connection|write|drain|exchange|other)_(self|other|detached)(_max_age_s)?$',
  );

  /// Personal DB could not be used (2026-11-08 fold: stuck until restart).
  /// Names the step, the refused native lease call/range and who holds leases
  /// (kind x this engine / another live engine / destroyed engine, counts and
  /// max age in seconds). No path, id, SQL or message text is logged.
  static void localDb(
    String step,
    Object error, {
    GateRefreshCheckpoint? lastCompleted,
  }) {
    if (!enabled) return;
    try {
      final record = <String, Object>{
        'v': 1,
        'pid': pid,
        'source': _source,
        'seq': ++_sequence,
        'event': 'localDb',
        'stage': 'error',
        'step': _localDbSteps.contains(step) ? step : 'other',
        'error': error is DatabaseStorageBusy ? 'busy' : _error(error),
      };
      if (lastCompleted != null) {
        record['last_completed'] = lastCompleted.name;
        final type = error.runtimeType.toString();
        record['error_type'] = _typeName.hasMatch(type) ? type : 'other';
        final code = _closedErrorCode(error);
        if (code != null) record['code'] = code;
      }
      final detail = error is DatabaseStorageBusy ? error.detail : null;
      if (detail != null) {
        final method = detail['method'];
        if (method is String) {
          record['method'] = _localDbMethods.contains(method)
              ? method
              : 'other';
        }
        final range = detail['range'];
        if (range is int && range >= -1 && range <= 2) record['range'] = range;
        for (final entry in detail.entries) {
          final value = entry.value;
          if (_holderKey.hasMatch(entry.key) && value is int && value >= 0) {
            record[entry.key] = value;
          }
        }
      }
      RecentFailureBuffer.record(record);
      final line = '$tag ${jsonEncode(record)}';
      final output = sink;
      if (output != null) {
        output(line);
      } else {
        // ignore: avoid_print
        print(line);
      }
    } catch (_) {}
  }

  /// The startup splash waited 30s for the personal DB (no restart advice is shown; this names why).
  static void startupDelayed({
    required bool upgrading,
    required bool backgroundWork,
  }) {
    if (!enabled) return;
    try {
      final line =
          '$tag ${jsonEncode({'v': 1, 'pid': pid, 'source': _source, 'seq': ++_sequence, 'event': 'localDb', 'stage': 'startup_delayed', 'upgrading': upgrading, 'background_work': backgroundWork})}';
      final output = sink;
      if (output != null) {
        output(line);
      } else {
        // ignore: avoid_print
        print(line);
      }
    } catch (_) {}
  }

  /// A startup wait other than the DB open passed 30s (the splash now says what it waits for).
  /// [waiting] is a closed name; anything else is logged as `other`.
  static void startupCheckDelayed(String waiting) {
    if (!enabled) return;
    try {
      const known = {'account_check', 'account_data'};
      final line =
          '$tag ${jsonEncode({'v': 1, 'pid': pid, 'source': _source, 'seq': ++_sequence, 'event': 'startup', 'stage': 'check_delayed', 'waiting': known.contains(waiting) ? waiting : 'other'})}';
      final output = sink;
      if (output != null) {
        output(line);
      } else {
        // ignore: avoid_print
        print(line);
      }
    } catch (_) {}
  }

  /// Closed, identifier-free worker/network facts. No queue or account scope
  /// hash is accepted here; process/isolate source is the existing SR_U2 tag.
  static void backgroundCheck(
    String reason, {
    bool? actualHttp,
    int? httpStatus,
    int? failures,
    int? lastSuccessAgeSeconds,
    int? retryAfterSeconds,
    int? pendingBefore,
    int? pendingAfter,
  }) {
    if (!enabled ||
        !const {
          'server_wait',
          'net',
          'timeout',
          'http_error',
          'normal',
          'grace_allowed',
          'grace_expired',
          'blocked',
          'needs_foreground',
          'scope_changed',
          'official_login_required',
          'update_required',
          'drained',
          'retry',
          'no_pending',
          'started',
          'bootstrap_failed',
          'legacy_wait_cleared',
          'status_submitted',
          'status_response',
          'status_timeout',
          'status_cooldown',
          'status_probe_busy',
          'status_admission_wait',
          'status_service_unavailable',
          'status_published',
          'status_stale',
          'status_worker_wake',
          'status_worker_retry',
        }.contains(reason)) {
      return;
    }
    try {
      final record = <String, Object?>{
        'v': 1,
        'pid': pid,
        'source': _source,
        'seq': ++_sequence,
        'event': RuntimeDiagEvent.backgroundCheck.name,
        'reason': reason,
        'actual_http': ?actualHttp,
        if (httpStatus != null && httpStatus >= 100 && httpStatus <= 599)
          'http_status': httpStatus,
        if (failures != null && failures >= 0) 'failures': failures,
        if (lastSuccessAgeSeconds != null && lastSuccessAgeSeconds >= 0)
          'last_success_age_s': lastSuccessAgeSeconds,
        if (retryAfterSeconds != null && retryAfterSeconds >= 0)
          'retry_after_s': retryAfterSeconds,
        if (pendingBefore != null && pendingBefore >= 0)
          'pending_before': pendingBefore,
        if (pendingAfter != null && pendingAfter >= 0)
          'pending_after': pendingAfter,
      };
      final line = '$tag ${jsonEncode(record)}';
      if (sink != null) {
        sink!(line);
      } else {
        // ignore: avoid_print
        print(line);
      }
    } catch (_) {
      /* Observation never changes a decision. */
    }
  }

  static String? _text(Object? value) => value is String ? value : null;
  static int? _integer(Object? value) => value is int ? value : null;

  /// Only the listed reference fields are inspected; arbitrary native payloads
  /// and malformed/custom Map access cannot escape this observation boundary.
  static void control(
    RuntimeDiagStage stage,
    int call,
    String method,
    Map<String, Object?> args, {
    String? code,
    bool? grant,
    bool? replayed,
    Object? error,
  }) {
    if (!enabled) return;
    try {
      emit(
        RuntimeDiagEvent.channel,
        stage,
        channel: RuntimeDiagChannel.campaignControl,
        call: call,
        method: method,
        code: code,
        grant: grant,
        replayed: replayed,
        error: error,
        request: _text(args['requestId']),
        unit: _text(args['unit']),
        db: _text(args['dbUuid'] ?? args['newDbUuid']),
        handle: _text(args['handle'] ?? args['permitId']),
        parent: _text(args['parentHandle']),
        ledger: _text(args['ledgerEpoch']),
        process: _text(args['processEpoch']),
      );
    } catch (_) {}
  }

  static void workerReady(int call, Map<String, Object?>? input) {
    if (!enabled) return;
    try {
      final control = input?['campaignControl'];
      final handle = control is Map ? _text(control['handle']) : null;
      emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.reply,
        channel: RuntimeDiagChannel.communityWork,
        method: 'ready',
        call: call,
        code: input == null ? 'ProtocolUnknown' : 'Ready',
        handle: handle,
        target: input?['campaignBootstrap'] == true
            ? 'bootstrap'
            : (handle == null ? 'legacy' : 'claimed'),
      );
    } catch (_) {}
  }

  /// Snapshot observation, not a claim that Dart performed native recovery.
  static void nativeSnapshot(Map<String, Object?> data) {
    if (!enabled) return;
    try {
      final recovery = data['lastRecovery'];
      final capacity = ControlCapacitySnapshot.tryParse(
        data['controlCapacity'],
      );
      emit(
        RuntimeDiagEvent.nativeState,
        RuntimeDiagStage.observed,
        code: _text(data['health']),
        db: _text(data['boundDbUuid']),
        ledger: _text(data['ledgerEpoch']),
        process: _text(data['processEpoch']),
        engine: _text(data['engineId']),
        capacity: capacity,
        participants: recovery is Map
            ? _integer(recovery['participants'])
            : null,
        permits: recovery is Map ? _integer(recovery['permits']) : null,
        barriers: recovery is Map ? _integer(recovery['barriers']) : null,
      );
    } catch (_) {}
  }

  /// Correlates concurrent channel invocations within pid/source. No request or
  /// capability is minted and turning diagnostics off does not affect callers.
  static int nextCall() => ++_calls;
}

/// Bug-report attachment: a small in-memory ring of recent sanitized failures.
///
/// Independent of the SR_U2 log path and never persisted. Only fields already
/// accepted by the diagnostic writer are copied here; exception messages,
/// 신고번호·차량번호·아이디·토큰·경로·해시 ref never enter it.
class RecentFailureBuffer {
  RecentFailureBuffer._();

  /// Bounded so a long session cannot grow the app's memory.
  static const int capacity = 40;

  static final ListQueue<_RecentFailure> _items = ListQueue<_RecentFailure>();

  /// Failure diagnostics useful in a bug report. `failureLocation` carries the
  /// app frame; the others must be error-stage records.
  static const _capturedEvents = {
    'uploadStall',
    'admission',
    'channel',
    'localDb',
    'failureLocation',
  };

  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  static void record(Map<String, Object> record) {
    try {
      final event = record['event'];
      if (event is! String || !_capturedEvents.contains(event)) return;
      if (event != 'failureLocation' && record['stage'] != 'error') return;
      final phase = record['phase'] ?? record['step'] ?? record['stage'];
      final step = phase is String && phase.isNotEmpty
          ? '$event/$phase'
          : event;
      final rawCode = record['code'] ?? record['error'];
      final code = rawCode is String && rawCode.isNotEmpty ? rawCode : 'other';
      String? location;
      if (event == 'failureLocation') {
        final file = record['file'];
        final line = record['line'];
        if (file is String && file.isNotEmpty && line is int) {
          location = '$file:$line';
        }
      }
      _items.addLast(_RecentFailure(clock(), step, code, location));
      while (_items.length > capacity) {
        _items.removeFirst();
      }
    } catch (_) {
      // Observation must never change the caller's failure path.
    }
  }

  /// Up to five distinct recent failures, newest first, with identical entries
  /// merged into one line like:
  /// `- 2026-12-09 10:30 | uploadStall/preflight | code=timeout (2건)`.
  /// Empty when nothing was captured.
  static String summary() {
    try {
      if (_items.isEmpty) return '';
      final groups = <String, _RecentFailureGroup>{};
      for (final item in _items) {
        final group = groups[item.key];
        if (group == null) {
          groups[item.key] = _RecentFailureGroup(item);
        } else {
          group.count++;
          if (item.at.isAfter(group.at)) group.at = item.at;
        }
      }
      final ordered = groups.values.toList()
        ..sort((a, b) => b.at.compareTo(a.at));
      return ordered.take(5).map((group) => group.line).join('\n');
    } catch (_) {
      return '';
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _items.clear();
    clock = DateTime.now;
  }
}

class _RecentFailure {
  _RecentFailure(this.at, this.step, this.code, this.location);

  final DateTime at;
  final String step;
  final String code;
  final String? location;

  String get key => '$step\u0000$code\u0000${location ?? ''}';
}

class _RecentFailureGroup {
  _RecentFailureGroup(_RecentFailure item)
    : at = item.at,
      step = item.step,
      code = item.code,
      location = item.location;

  DateTime at;
  final String step;
  final String code;
  final String? location;
  int count = 1;

  String get line {
    final where = location == null ? '' : ' | $location';
    return '- ${_minute(at)} | $step | code=$code$where ($count건)';
  }

  static String _minute(DateTime at) {
    final local = at.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year.toString().padLeft(4, '0')}-'
        '${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }
}
