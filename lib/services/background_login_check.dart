import '../community/gate/access_evidence.dart';
import '../community/gate/status_read_cache.dart';
import '../community/gate/status_verification.dart'
    show hasPendingStatusVerification;
import '../community/reconfirmation/cloud_writer_recovery.dart'
    show mayRecoverRetainedCloudWriter;
import '../community/reconfirmation/reconfirmation_record.dart'
    show reapprovalProgressKey;
import '../community/auth/shared_scope_assessment.dart'
    show SharingWorkAdmission;
import 'dart:async';
import '../community/notify/user_action_notifier.dart';
import 'native_work_scheduler.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import 'work_log.dart';
import '../community/diagnostics/diagnostics_delivery.dart';
import '../community/diagnostics/shared_diagnostics_dispatch.dart';
import '../community/sharing/sharing_assembly.dart';
import 'bundled_sqlite.dart';
import 'worker_finish.dart';
import 'owned_control_disposal.dart';
export 'worker_finish.dart' show sendWorkerFinish, OwnedWorkerFinishState;
import 'retired_community_work.dart';

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';

import '../community/raw_backfill_runtime.dart';
import '../community/soft_reset.dart';
import '../community/cloud_availability.dart';
import 'sync_engine.dart';

import 'dart:ui' show DartPluginRegistrant;

import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../community/community_store.dart';
import '../community/gate/gate_state.dart'
    show GateState, communityGateFreshMaxAge, datasetKeyForOfficialId;
import '../community/rebuild/community_rebuild.dart';
import '../community/upload/community_schedule.dart';
import '../community/upload/community_uploader.dart' show UploadRunResult, minRequestInterval;
import '../community/upload/upload_background.dart';
import '../community/backfill_progress.dart';
import '../community/campaign/control/ownership.dart';
import '../community/auth/auth_control_adapters.dart'
    show registerM1fAuthProduct;
import '../community/auth/auth_commit_fence.dart'
    show AuthExecutionContext, AuthFenceWait, AuthFreshSharingRequired;
import '../community/auth/background_upload_authority.dart';
export '../community/auth/background_upload_authority.dart' show HeadlessStatusAge;
import '../community/update_requirement.dart';
import '../community/upload_pause.dart';
import '../models/app_mode.dart';
import 'app_prefs_keys.dart';
import 'app_version.dart';
import 'local_db_service.dart';
import 'legacy_task_completion.dart';
import 'secure_storage_migration.dart';
import 'standalone_auth_service.dart';
import 'file_storage.dart' show DatabaseStorageBusy, PublicationJournalCorrupt;

/// WorkManager 백그라운드 isolate 진입점(main.dart 가 initialize 에 넘긴다).
/// onTaskStopped: the platform tears the engine down when that handler completes, so it waits for the same
/// owned disposal as the task's own return path (ENGINE-ORPHAN 6).
@pragma('vm:entry-point')
void backgroundTaskDispatcher() {
  Workmanager().executeTask(
    (task, inputData) => runLegacyBackgroundTask(task),
    onTaskStopped: (task, _) async {
      if (isRetiredCommunityWork(task)) return;
      await stopLegacyTask(
        disposalDone: () =>
            legacyOwnedDisposalDone(broker: OwnershipBroker.engine),
      );
    },
  );
}

/// Test seam: awaits the legacy task's owned disposal and reports whether it ACTUALLY completed
/// (production: the CONTROL operation's `done`, which succeeds only on actual completion).
@visibleForTesting
Future<bool> Function({OwnershipBroker? broker}) legacyOwnedDisposalDone =
    _legacyOwnedDisposalDone;
Future<bool> _legacyOwnedDisposalDone({OwnershipBroker? broker}) async =>
    (await beginOwnedControlDisposal(broker: broker).done).complete;

/// Persisted product tasks are retired before auth registration, logs or DB I/O.
/// The engine is handed back only after the original owned cleanup actually completed (true, false and
/// exception paths alike); an unconfirmed cleanup is never returned as false/exception.
Future<bool> runLegacyBackgroundTask(String task) async {
  if (isRetiredCommunityWork(task)) return true;
  DartPluginRegistrant.ensureInitialized();
  registerM1fAuthProduct(openStore: openCommunityStoreForBackground);
  final broker = OwnershipBroker.engine;
  return completeLegacyTask(
    dispatch: () =>
        broker.runOwnedSource(() => dispatchFixedBackgroundTask(task)),
    disposalDone: () => legacyOwnedDisposalDone(broker: broker),
    onDispatchError: (error) => RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      code: 'dispatch_exception',
      error: error,
    ),
  );
}

const communityCampaignWakeTaskName = 'community-campaign-wake';

Future<void> runFixedCommunityBackground() async {
  const channel = MethodChannel('com.fentanest.mysafetyreport/community_work');
  late final OwnershipBroker broker;
  late final WorkerSession session;
  late final String task;
  // Retries belong to sendWorkerFinish's original session progress listener.
  // A new engine cannot inherit another isolate's pending memory packet.
  try {
    WidgetsFlutterBinding.ensureInitialized();
    DartPluginRegistrant.ensureInitialized();
    final input = await readWorkerReady(channel);
    task = input['task']?.toString() ?? 'unknown';
    if (isRetiredCommunityWork(task)) {
      await channel.invokeMethod<void>('entryFailed');
      return;
    }
    broker = OwnershipBroker.engine;
    registerM1fAuthProduct(openStore: openCommunityStoreForBackground);
    broker.observeWorkerReady(input);
    final bound = broker.bindWorkerSession(WorkerMode.legacy);
    // A duplicate entry observes the original, which retains its finish.
    if (bound == null) return;
    session = bound;
    final binding = input['completionSession'] as Map;
    if (await channel.invokeMethod<bool>('begin', {'sessionId': binding['sessionId']}) != true) {
      throw StateError('worker_begin_unconfirmed');
    }
  } catch (error) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      channel: RuntimeDiagChannel.communityWork,
      code: 'dispatch_exception',
      error: error,
    );
    // This requests retirement. Native seals ingress and proves the drain.
    await channel.invokeMethod<void>('entryFailed');
    return;
  }
  DispatchResult result;
  try {
    final outcome = await broker.runOwnedSource(
      () => dispatchFixedBackgroundTask(task),
    );
    result = OwnedDispatchOutcome(outcome);
  } catch (error) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      channel: RuntimeDiagChannel.communityWork,
      method: 'finish',
      code: 'dispatch_exception',
      error: error,
    );
    result = const OwnedDispatchOutcome('bootstrap_failed');
  }
  await sendWorkerFinish(channel, session, result);
}

/// Compatibility tombstone for persisted campaign payloads. Never opens a
/// store, binds a control owner, emits a work log or requests another wake.
Future<DispatchResult> dispatchCampaignWake(
  Map<String, Object?> input, {
  Future<CommunityStore?> Function()? openStore,
  WorkerSession? session,
}) async => const NotAdmitted('feature_retired');

Future<String> dispatchFixedBackgroundTask(
  String task, {
  @visibleForTesting Future<CommunityStore?> Function()? openStore,
  @visibleForTesting
  Future<HeadlessGate> Function(CommunityStore, SharedPreferences)? verifyGate,
  @visibleForTesting Future<UploadRunResult> Function(String)? upload,
  @visibleForTesting
  Future<bool> Function(CommunityStore, {DateTime? now})? recoveryCheck,
}) => isRetiredCommunityWork(task)
    ? Future.value('feature_retired')
    : SharingScope.duringBackgroundRun(
        () => WorkLog.duringDelivery(() async {
          Future<String> dispatch() => _dispatchFixedBackgroundTask(
            task,
            openStore: openStore,
            verifyGate: verifyGate,
            upload: upload,
            recoveryCheck: recoveryCheck,
          );
          if (task == diagnosticsTaskName ||
              task == BackgroundLoginCheck.taskName) {
            return dispatch();
          }
          return WorkLog.track(
            WorkCategory.schedule,
            WorkStage.schedule,
            dispatch,
            result: (value) => value == 'executed'
                ? WorkResult.completed
                : value == 'not_eligible'
                ? WorkResult.notEligible
                : value == 'bootstrap_failed'
                ? WorkResult.bootstrapFailed
                : WorkResult.deferred,
          );
        }),
      );

Future<String> _dispatchFixedBackgroundTask(
  String task, {
  Future<CommunityStore?> Function()? openStore,
  Future<HeadlessGate> Function(CommunityStore, SharedPreferences)? verifyGate,
  Future<UploadRunResult> Function(String)? upload,
  Future<bool> Function(CommunityStore, {DateTime? now})? recoveryCheck,
}) async {
  const known = {
    diagnosticsTaskName,
    communityStatusTaskName,
    communityPeriodicTaskName,
    communityMidnightTaskName,
    communityRecoveryTaskName,
    uploadResumeTaskName,
    rawBackfillWakeTaskName,
    CommunityReset.retryTask,
    BackgroundLoginCheck.taskName,
  };
  if (!known.contains(task)) return 'unknown_task';
  // 예외는 여기서 바꾸지 않고 그대로 올린다: [runLegacyBackgroundTask]가 원 오류를
  // dispatch_exception으로 기록하고 실패로 보고한다(진단 작업과 같다, 삼키지 않는다).
  DartPluginRegistrant.ensureInitialized();
  await BundledSqlite.initialize();
  await AppVersion.load();
  if (!await SecureStorageMigration.isDone()) return 'bootstrap_required';
  if (task == diagnosticsTaskName) {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (AppModeX.fromString(prefs.getString(AppPrefsKeys.appMode)) !=
            AppMode.standalone ||
        prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true) {
      return 'not_eligible';
    }
    final store = await openCommunityStoreAtBackgroundStartup(
      openStore: openStore,
    );
    if (store == null) return 'deferred';
    final outcome = await installBackgroundSharing(store, prefs);
    switch (outcome) {
      case HeadlessSharingOutcome.notSelected:
      case HeadlessSharingOutcome.installedInactive:
        return 'not_eligible';
      case HeadlessSharingOutcome.failed:
        return 'deferred';
      case HeadlessSharingOutcome.installedActive:
        return dispatchSharedDiagnostics(
          sharing: SharingScope.service!,
          deliver: DiagnosticsDelivery.runForApp,
        );
    }
  }
  if (task == communityStatusTaskName) {
    return runCommunityStatusTask(openStore: openStore, verifyGate: verifyGate);
  }
  if (task == CommunityReset.retryTask) {
    final store = await openCommunityStoreAtBackgroundStartup(
      openStore: openStore ?? CommunityStore.open,
    );
    if (store == null) return 'deferred';
    // 철회 재시도도 공유 판정 문 뒤에 둔다(P2-4b). 진행 중인 철회는 표시가
    // 남아 있어 문을 통과한다. 판정을 읽지 못하면 다음 기회에 다시 본다.
    bool mayQuery = false;
    try {
      mayQuery = await mayQuerySharingBackground(openStore: () async => store);
    } catch (_) {
      return 'deferred';
    }
    if (!mayQuery) {
      bool hasPendingRevoke = false;
      try {
        hasPendingRevoke = await CommunityReset.pending(store) != null;
      } catch (_) {
        return 'deferred';
      }
      if (!hasPendingRevoke) return 'executed';
    }
    await CommunityReset.attempt(store, fromWorker: true);
    return 'executed';
  }
  if (task == BackgroundLoginCheck.taskName) {
    await BackgroundLoginCheck.run();
    return 'executed';
  }
  final override = communityUploadTaskForTest;
  return (await (override?.call(task) ??
          runCommunityUploadTask(
            task,
            openStore: openStore,
            verifyGate: verifyGate,
            upload: upload,
            recoveryCheck: recoveryCheck,
          )))
      ? 'executed'
      : 'deferred';
}

/// 시험용: 디스패처가 부르는 공유 업로드 작업(기본 [runCommunityUploadTask]).
/// 디스패처 전체(오류 기록·실패 보고)를 실제로 타는 시험이 작업 안의 예외를 만든다.
@visibleForTesting
Future<bool> Function(String task)? communityUploadTaskForTest;

/// How long a competing worker waits before trying to enter again.
///
/// A live lease is the only reliable signal, so wait until just after its
/// `until`: a live owner keeps renewing it, and a frozen/terminated owner
/// lets it expire. There is no five-minute floor — that floor turned a lease
/// with ten seconds left into a five-minute stall.
@visibleForTesting
Duration uploadContentionDelay(DateTime checkedAt, DateTime? liveUntil) {
  if (liveUntil == null) return const Duration(seconds: 30);
  final delay = liveUntil.add(minRequestInterval).difference(checkedAt);
  return delay > Duration.zero ? delay : minRequestInterval;
}

Future<bool> _scheduleUploadContention(
  CommunityStore store, {
  DateTime? now,
  DateTime? until,
  UploadLeaseScope? scope,
}) async {
  final checkedAt = now ?? DateTime.now();
  // The caller already knows the live lease (it just hit it): do not read the
  // row again. Only the leaseless contention path has to look it up, and a
  // storage failure there must stay visible, not be swallowed.
  final live = until == null
      ? await activeUploadLeaseInfo(store, checkedAt)
      : null;
  final liveUntil = until ?? live?.until;
  final leaseScope = until == null
      ? live?.scope
      : (scope ?? UploadLeaseScope.unknown);
  final remaining = liveUntil?.difference(checkedAt).inMilliseconds;
  RuntimeDiagnostics.uploadStall(
    UploadStallPhase.preflight,
    code: 'busy_other_run',
    leaseRemainingMs: remaining != null && remaining >= 0 ? remaining : null,
    leaseScope: leaseScope,
    wakeSource: UploadWakeSource.workManager,
  );
  return scheduleCloudRecovery(
    checkedAt.add(uploadContentionDelay(checkedAt, liveUntil)),
    now: () => checkedAt,
  );
}

/// Status discovery persists independently of upload gates and never collects reports.
Future<String> runCommunityStatusTask({
  Future<CommunityStore?> Function()? openStore,
  Future<HeadlessGate> Function(CommunityStore, SharedPreferences)? verifyGate,
  Future<void> Function()? wakeUpload,
}) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (AppModeX.fromString(prefs.getString(AppPrefsKeys.appMode)) !=
            AppMode.standalone ||
        (prefs.getBool(AppPrefsKeys.standaloneDemoMode) ?? false)) {
      return 'not_eligible';
    }
    if (!await SecureStorageMigration.isDone(prefs)) {
      return 'bootstrap_required';
    }
    final store = await openCommunityStoreAtBackgroundStartup(
      openStore: openStore,
    );
    if (store == null) return 'bootstrap_failed';
    if (await _independentSharingHold(store)) return 'deferred';
    final admission = await SharingWorkAdmission.read(store);
    if (admission == null && !await mayRecoverRetainedCloudWriter(store)) {
      return 'deferred';
    }
    // 연동을 선택하지 않은 폰은 중앙 상태 확인을 시작하지 않는다(206 요청 0).
    // 판정을 읽지 못하면 "확인 못 함"으로 다음 기회에 다시 본다(deferred).
    final bool mayQuery;
    try {
      mayQuery = await mayQuerySharingBackground(openStore: () async => store);
    } catch (_) {
      return 'deferred';
    }
    if (!mayQuery) {
      return 'not_eligible';
    }
    final HeadlessGate gate;
    try {
      final busyLease = await activeUploadLeaseInfo(store, DateTime.now());
      if (busyLease != null) {
        throw HeadlessUploadBusy(busyLease.until, scope: busyLease.scope);
      }
      gate = await (verifyGate?.call(store, prefs) ??
          refreshGateHeadless(
            store,
            prefs: prefs,
            avoidActiveUpload: true,
            sharing:
                SharingScope.service ?? backgroundPrecheckSharing(store: store),
          ));
    } on HeadlessUploadBusy catch (busy) {
      return await _scheduleUploadContention(
            store,
            until: busy.until,
            scope: busy.scope,
          )
          ? 'executed'
          : 'deferred';
    }
    await store.setMeta(
      'last_status_work_at',
      DateTime.now().toUtc().toIso8601String(),
    );
    if (gate == HeadlessGate.ok &&
        !(admission == null
            ? await SharingWorkAdmission.read(store) != null
            : await admission.current(store.db))) {
      return 'deferred';
    }
    if (gate == HeadlessGate.ok || gate == HeadlessGate.blocked) {
      await _ensureBackgroundSharing(store, prefs, verified: gate);
    }
    if (gate != HeadlessGate.ok) return 'deferred';
    if (wakeUpload != null) {
      await wakeUpload();
    } else {
      await registerBackgroundJobs();
      await reserveCommunityUploadWake();
    }
    RuntimeDiagnostics.backgroundCheck('status_worker_wake');
    return 'executed';
  } catch (_) {
    return 'bootstrap_failed';
  }
}

Future<bool> _independentSharingHold(CommunityStore store) async {
  final held = await store.meta('access_explicit_denial_v1') != null ||
      await store.meta('revoke_pending') != null ||
      await store.meta(reapprovalProgressKey) != null;
  if (held) {
    RuntimeDiagnostics.backgroundCheck('status_admission_wait', actualHttp: false);
  }
  return held;
}

/// 커뮤니티 업로드 백그라운드 작업 (UC-1 §2 모바일).
///
/// Standalone(데모 제외) + context active 일 때만. 게이트 캐시(600초)가 오래됐으면 [refreshGateHeadless] 로 중앙 상태를
/// 한 번 다시 확인하고, ok 일 때만 보낸다(일시 장애면 상태를 보존하고 끝, 명시적 거절이면 차단 기록).
/// - 자정 작업: 그날 key 를 `catchUp('os')` 로 실행하고 다음 자정 작업을 다시 예약한다.
/// - 주기 작업(1시간): 누락 자정 보충(`catchUp`) 뒤, 재시도 시각이 된 행이 있으면 `recovery` — 자정 성공 여부와 별개.
/// 반환: 상태를 저장했거나 할 일이 없으면 true, 저장 전 예기치 못한 예외면 false.
/// 정확 알람·상시 FGS·배터리 예외는 요구하지 않는다.
@pragma('vm:entry-point')
Future<bool> runCommunityUploadTask(
  String task, {
  DateTime? now,
  @visibleForTesting Future<CommunityStore?> Function()? openStore,
  @visibleForTesting
  Future<HeadlessGate> Function(CommunityStore, SharedPreferences)? verifyGate,
  @visibleForTesting Future<UploadRunResult> Function(String trigger)? upload,
  @visibleForTesting
  Future<UploadRunResult> Function(String, SharingStatusService)? protectedUpload,
  @visibleForTesting
  Future<bool> Function(CommunityStore store, {DateTime? now})? recoveryCheck,
}) async {
  // 예기치 못한 예외는 삼키지 않는다: 디스패처가 원 오류를 기록하고 실패로 보고한다
  // (예전에는 false → 'deferred' → WorkManager 성공으로 보고돼 원인이 사라졌다).
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final mode = AppModeX.fromString(prefs.getString(AppPrefsKeys.appMode));
  if (mode != AppMode.standalone) return true;
  if (prefs.getBool(AppPrefsKeys.standaloneDemoMode) ?? false) return true;
  // v10 이관 또는 v11 신규 설치 준비 표시 전에는 백그라운드가 보안 저장소를 열지 않는다.
  if (!await SecureStorageMigration.isDone(prefs)) return true;
  final store = await openCommunityStoreAtBackgroundStartup(
    openStore: openStore,
  );
  if (store == null) return false; // community.db 를 열지 못함 — 저장 전 실패
  // An independent hold is a completed no-op. Only unknown/incomplete
  // recovery asks WorkManager for another attempt.
  if (await _independentSharingHold(store)) return true;
  // 공유를 선택하지 않은 폰은 주기·자정·복구·재개·원본 보충·철회 재시도를
  // 시작하지 않는다(206 요청 0, P2-4b). 진단·상태 확인과 같은 문이다.
  // 읽기 실패(unknown)는 재시도 쪽으로 닫는다(false 반환 → deferred).
  final bool mayQuery;
  try {
    mayQuery = await mayQuerySharingBackground(openStore: () async => store);
  } catch (_) {
    return false;
  }
  if (!mayQuery) return true;
  if (task == communityMidnightTaskName) await registerMidnightTask(now: now);
  // Only the retained cloud writer can reach status without ordinary
  // admission. D422 approval and other independent holds still stop here.
  final admission = await SharingWorkAdmission.read(store);
  if (admission == null && !await mayRecoverRetainedCloudWriter(store)) {
    RuntimeDiagnostics.backgroundCheck('status_admission_wait', actualHttp: false);
    return true;
  }
  final HeadlessGate gate;
  try {
    final checkedAt = now ?? DateTime.now();
    final busyLease = await activeUploadLeaseInfo(store, checkedAt);
    if (busyLease != null) {
      throw HeadlessUploadBusy(busyLease.until, scope: busyLease.scope);
    }
    final evidence = AccessEvidence(store, prefs);
    final fresh = verifyGate == null && admission != null
        ? await evidence.readUploadStatus(checkedAt)
        : null;
    gate = withinSuccessfulCheck(fresh?.verifiedAt, checkedAt, const Duration(seconds: 35))
        ? HeadlessGate.ok
        : await (verifyGate?.call(store, prefs) ??
            refreshGateHeadless(
              store,
              prefs: prefs,
              avoidActiveUpload: true,
              sharing: SharingScope.service ?? backgroundPrecheckSharing(store: store),
            ));
  } on HeadlessUploadBusy catch (busy) {
    return _scheduleUploadContention(
      store,
      now: now,
      until: busy.until,
      scope: busy.scope,
    );
  }
  if (gate == HeadlessGate.ok &&
      !(admission == null
          ? await SharingWorkAdmission.read(store) != null
          : await admission.current(store.db))) {
    RuntimeDiagnostics.backgroundCheck(
      'status_admission_wait',
      actualHttp: false,
    );
    return false;
  }
  final sharing = gate == HeadlessGate.ok
      ? await _ensureBackgroundSharing(store, prefs, verified: gate)
      : null;
  if (gate == HeadlessGate.ok && sharing == null && upload == null) {
    return false;
  }
  if (gate != HeadlessGate.ok) {
    if (gate == HeadlessGate.transient) {
      // 과거(지난) nextAttemptAt 을 받아도 scheduleCloudRecovery 가 최소 지연을 둔다(결함 2:
      // probe 진행 중 로컬 재실행 루프 방지). PC·모바일 공용 원칙 cloud-retry-brief 참조.
      final scheduled = await scheduleCloudRecovery(
        CloudAvailability.shared?.nextAttemptAt ??
            (now ?? DateTime.now()).add(const Duration(seconds: 30)),
        now: () => now ?? DateTime.now(),
      );
      if (!scheduled) throw StateError('status_retry_not_reserved');
      RuntimeDiagnostics.backgroundCheck('status_worker_retry');
    }
    return false;
  }
  // 필수 버전 잠금(6절): 업로드·1회 전송·진행 보고를 하지 않는다. status 는 위 게이트 확인에서 이미 다시 봤다.
  if ((await UpdateRequirement.load(prefs)).locked) {
    await BackfillProgress.report(store, background: true);
    return true;
  }
  final authority = sharing == null || upload != null
      ? null
      : BackgroundUploadAuthority(store: store, prefs: prefs, sharing: sharing);
  bool? followupReserved;
  var authorityDeferred = false;
  var contention = false;
  Future<void> reserveFollowup({
    bool busy = false,
    DateTime? until,
    UploadLeaseScope? scope,
  }) async {
    if (followupReserved != null && (!busy || contention)) return;
    contention = busy;
    if (busy) {
      followupReserved = await _scheduleUploadContention(
        store,
        now: now,
        until: until,
        scope: scope,
      );
      return;
    }
    followupReserved = await scheduleCloudRecovery(
      CloudAvailability.shared?.nextAttemptAt ??
          (now ?? DateTime.now()).add(const Duration(seconds: 30)),
      now: () => now ?? DateTime.now(),
    );
    if (followupReserved == true) {
      RuntimeDiagnostics.backgroundCheck('status_worker_retry');
    }
  }

  bool retryAuthority(AuthFenceWait error) => !const {
    'auth_authority_unavailable',
    'db_unverified',
    'native_BootstrapRequired',
    'transition_provider_unavailable',
  }.contains(error.code);

  Future<void> backfill(SharingStatusService active) async {
    try {
      await RawBackfillRuntime.run(
        store: store,
        verify: () async => true,
        background: true,
        sharing: active,
        runProtected: authority?.run,
      );
    } on AuthFenceWait catch (error) {
      authorityDeferred = true;
      final busy = error is HeadlessUploadBusy || error.code == 'driver_Coalesced';
      if (!busy) {
        RuntimeDiagnostics.uploadStall(UploadStallPhase.nativeEntry, error: error);
      }
      if (retryAuthority(error)) {
        await reserveFollowup(
          busy: busy,
          until: error is HeadlessUploadBusy ? error.until : null,
          scope: error is HeadlessUploadBusy ? error.scope : null,
        );
      }
    } on DatabaseStorageBusy {
      authorityDeferred = true;
      await reserveFollowup();
    } on PublicationJournalCorrupt catch (error) {
      RuntimeDiagnostics.uploadStall(UploadStallPhase.nativeEntry, error: error);
      rethrow;
    }
  }
  // 업로드 일시 중지(5절): 업로드 시도 0회. 재개 시각이 있으면 그 시각(+지터)에 한 번만 다시 깨운다.
  final pause = await UploadPause.read(store);
  if (pause != null) {
    await UploadPause.scheduleResumeWake(pause, now: now);
    // 원문 보충은 공유 작업이라 이 isolate의 공유 판정 서비스로만 돈다.
    // 없으면(연동 안 함·판정 실패) 이번에는 하지 않는다 — 보충 표시는 남아 다음 예약이 다시 본다.
    final backfillSharing = await _ensureBackgroundSharing(store, prefs);
    if (backfillSharing != null) {
      await backfill(backfillSharing);
    }
    if (contention) return followupReserved == true;
    if (followupReserved == false) throw StateError('status_retry_not_reserved');
    return !authorityDeferred;
  }
  // 백그라운드 isolate 에는 main.dart 의 SyncEngine.rebuildBlocks 가 없다 — 다시 불러오기가 필요하거나 진행·일시정지 중이면
  // 동의 후 전체 수집(SyncEngine.start)이 그보다 먼저 돌지 않게 같은 판정을 여기서 건다(포그라운드와 같은 규칙).
  SyncEngine.rebuildBlocks ??= () => headlessRebuildRequired(store, prefs);
  // 실제 전송용 공유 service를 설치한다. 없으면 이번 작업은 다음 기회에 한다.
  // (주입된 upload는 시험용으로 그대로 쓴다.)
  Future<UploadRunResult> run(String trigger) async {
    UploadRunResult result;
    try {
      result = upload != null
          ? await upload(trigger)
          : protectedUpload != null
          ? await authority!.run(() => protectedUpload(trigger, sharing!))
          : await uploadFromBackground(
              store,
              trigger,
              sharing: sharing,
              runSegment: (segment) => BackgroundUploadAuthority(
                store: store,
                prefs: prefs,
                sharing: sharing!,
              ).run(segment),
            );
    } on AuthFenceWait catch (error) {
      authorityDeferred = true;
      final busy = error is HeadlessUploadBusy || error.code == 'driver_Coalesced';
      if (!busy) {
        RuntimeDiagnostics.uploadStall(UploadStallPhase.nativeEntry, error: error);
      }
      result = UploadRunResult(
        runId: '',
        result: busy ? 'busy_other_run' : 'blocked_gate',
        errorCode: error.code,
        retrySharingGate: !busy && retryAuthority(error),
      );
      if (busy) {
        await reserveFollowup(
          busy: true,
          until: error is HeadlessUploadBusy ? error.until : null,
          scope: error is HeadlessUploadBusy ? error.scope : null,
        );
      }
    } on DatabaseStorageBusy {
      authorityDeferred = true;
      result = UploadRunResult(runId: '', result: 'busy_other_run');
    } on PublicationJournalCorrupt catch (error) {
      RuntimeDiagnostics.uploadStall(UploadStallPhase.nativeEntry, error: error);
      authorityDeferred = true;
      return UploadRunResult(runId: '', result: 'blocked_gate', errorCode: 'db_unverified');
    }
    if (result.result == 'busy_other_run') {
      await reserveFollowup(busy: true);
    } else if (result.retrySharingGate ||
        result.errorCode == 'fresh_status_required' ||
        result.result == 'more_pending') {
      await reserveFollowup();
    }
    return result;
  }

  await catchUp('os', store: store, runUpload: run, now: now);
  if (contention) return followupReserved == true;
  // The gate was verified a moment ago at the top of this task; the runtime itself looks at the
  // local state first (v2 ready? already done?) and never asks the server again just to find out.
  // 원문 보충은 공유 작업이라 이 isolate의 공유 판정 서비스로만 돈다(위와 같음).
  final backfillSharing = await _ensureBackgroundSharing(store, prefs);
  if (backfillSharing != null) {
    await backfill(backfillSharing);
  }
  if (contention) return followupReserved == true;
  // D206: 수집은 D206 job(공유 설정·복구 확인·마이그레이션에서 시작, 예약이
  // 재개)이 맡는다. 여기서 별도 전체 수집을 돌리면 같은 grant가 두 번
  // 수집된다. 이어가기는 아래 'recovery' 트리거가 맡는다.
  // 복구는 자정 결과와 별개다(자정 key 가 다른 실행에 잡혀 deferred 여도 재시도 시각이 된 행은 보낸다)
  if ((task == communityPeriodicTaskName ||
          task == communityRecoveryTaskName ||
          task == uploadResumeTaskName) &&
      await (recoveryCheck ??
          ((s, {now}) async {
            final sharing = await _ensureBackgroundSharing(store, prefs);
            if (sharing == null) return false;
            return recoveryDue(s, now: now, sharing: sharing);
          }))(store, now: now)) {
    await run('recovery');
  }
  if (contention) return followupReserved == true;
  if (followupReserved == false) throw StateError('status_retry_not_reserved');
  return !authorityDeferred;
}

/// 백그라운드 실제 전송용 공유 service를 설치한다. 이미 있으면 그대로 쓴다.
/// 미연동·판정 실패·서버 장애면 null — 호출자는 이번 작업을 다음 기회로 미룬다.
/// (설치 2단계의 서버 판정은 로컬 사전 확인 뒤 [refreshGateHeadless] 본문이 한다.)
Future<SharingStatusService?> _ensureBackgroundSharing(
  CommunityStore store,
  SharedPreferences prefs, {
  HeadlessGate? verified,
}) async {
  final installed = SharingScope.service;
  if (installed != null && verified == null) return installed;
  // 설치 함수는 판정 실패·서버 장애를 typed outcome(failed)으로 돌려준다. 그 밖의
  // 예기치 못한 예외는 null(다음 기회)로 바꾸지 않고 위로 올린다.
  final outcome = await installBackgroundSharing(
    store,
    prefs,
    verified: verified,
  );
  switch (outcome) {
    case HeadlessSharingOutcome.installedActive:
    case HeadlessSharingOutcome.installedInactive:
      return SharingScope.service;
    case HeadlessSharingOutcome.notSelected:
      return null;
    case HeadlessSharingOutcome.failed:
      RuntimeDiagnostics.backgroundCheck(
        'status_service_unavailable',
        actualHttp: false,
      );
      return null;
  }
}

@visibleForTesting
Future<HeadlessSharingOutcome> installBackgroundSharing(
  CommunityStore store,
  SharedPreferences prefs, {
  HeadlessGate? verified,
  DateTime Function() clock = DateTime.now,
}) async {
  final precheck = backgroundPrecheckSharing(store: store);
  if (!await precheck.mayQueryServer()) {
    return HeadlessSharingOutcome.notSelected;
  }
  final evidence = AccessEvidence(store, prefs);
  Future<BackgroundUploadStatus?> readStatus() =>
      BackgroundUploadStatus.read(evidence, clock());
  var pinned = await readStatus();
  // A status worker can publish evidence before upload authority is adopted.
  // Bind that evidence to the handoff without using it as upload freshness.
  final statusAttempt = verified == HeadlessGate.ok && pinned == null
      ? await evidence.begin()
      : null;
  final statusProof = AccessEvidence.decode(statusAttempt?.identityAtStart);
  final statusContext = statusProof?['context'];
  final statusGeneration = statusProof?['status_verification'];
  final statusAt = statusProof?['last_success_at'];
  final statusAge = statusAt is int
      ? HeadlessStatusAge(statusAt, clock())
      : null;
  Future<HeadlessGate> refreshStatus() => refreshGateHeadless(
    store, prefs: prefs, sharing: precheck, avoidActiveUpload: true,
  );
  var verdict = verified;
  if (verdict == null) {
    if (pinned?.age.isFresh(clock(), const Duration(seconds: 35)) == true) {
      verdict = HeadlessGate.ok;
    } else {
      verdict = await refreshStatus();
      pinned = await readStatus();
    }
  }

  Future<GateState> check(
    Duration maxAge,
    bool refresh, {
    bool acceptStatusHandoff = false,
  }) async {
    if (verdict == HeadlessGate.blocked || verdict == HeadlessGate.needsForeground) {
      return _backgroundSharingVerdict(verdict!);
    }
    final inUnit = AuthExecutionContext.current != null ||
        CloudAvailability.operationWriteExecutor != null ||
        SharingStatusService.insideUploadLease;
    final current = await readStatus();
    final now = clock();
    final previous = pinned;
    final scopeChanged =
        current != null && previous != null && !current.sameScope(previous);
    if (verdict == HeadlessGate.ok &&
        current != null &&
        previous != null &&
        !scopeChanged &&
        current.age.isFresh(now, maxAge)) {
      if (current.samePublication(previous) &&
          previous.age.isFresh(now, maxAge)) {
        return _backgroundSharingVerdict(HeadlessGate.ok);
      }
      if (current.advances(previous) &&
          previous.age.isFresh(now, communityGateFreshMaxAge)) {
        StatusReadCache.shared.invalidate();
        pinned = current;
        return _backgroundSharingVerdict(HeadlessGate.ok);
      }
    }
    if (acceptStatusHandoff &&
        !inUnit &&
        current == null &&
        verdict == HeadlessGate.ok &&
        statusAttempt != null) {
      if (statusAge?.isFresh(now, maxAge) != true ||
          statusProof?['version'] != 1 ||
          statusProof?['local'] != statusAttempt.local ||
          statusProof?['database'] != statusAttempt.database ||
          statusProof?['access_revision'] != statusAttempt.nativeRevision ||
          (statusGeneration != null &&
              statusGeneration != statusAttempt.statusGeneration) ||
          statusContext is! Map ||
          !await evidence.attemptCurrent(statusAttempt) ||
          prefs.getString(processingIdentityKey) != statusAttempt.identityAtStart ||
          await hasPendingStatusVerification(store.db)) {
        return _backgroundSharingVerdict(HeadlessGate.transient);
      }
      final active = await store.activeContext();
      return _backgroundSharingVerdict(
        active != null &&
                contextFields.every((key) => active[key] == statusContext[key])
            ? HeadlessGate.ok
            : HeadlessGate.transient,
      );
    }
    if (inUnit) throw const AuthFreshSharingRequired();
    if (!refresh || scopeChanged) {
      return _backgroundSharingVerdict(HeadlessGate.transient);
    }
    final refreshed = await refreshStatus();
    verdict = refreshed;
    if (refreshed == HeadlessGate.ok) {
      final published = await readStatus();
      if (published == null ||
          !published.age.isFresh(clock(), maxAge) ||
          (previous != null &&
              (!published.sameScope(previous) || !published.advances(previous)))) {
        return _backgroundSharingVerdict(HeadlessGate.transient);
      }
      pinned = published;
    }
    return _backgroundSharingVerdict(refreshed);
  }

  return installSharingScopeForBackground(
    store: store,
    requireFreshSharing: () =>
        check(communityGateFreshMaxAge, true, acceptStatusHandoff: true),
    uploadFreshness: check,
  );
}

GateState _backgroundSharingVerdict(HeadlessGate headless) =>
    switch (headless) {
      HeadlessGate.ok => const GateState(state: 'ok', canEnter: true),
      HeadlessGate.blocked => const GateState(
        state: 'consent_required',
        canEnter: false,
      ),
      HeadlessGate.needsForeground => const GateState(
        state: 'verification_required',
        canEnter: false,
      ),
      HeadlessGate.transient => const GateState(
        state: 'cloud_unavailable',
        canEnter: false,
      ),
    };

/// 백그라운드 isolate 용 초기화(신고 내역 다시 불러오기) 필요 판정 — main.dart `standaloneRebuild(...).required()` 와 같은
/// 규칙을 ReportProvider 없이(아이디는 SharedPreferences 에서) 계산한다.
///
/// D217: 로컬 개인 확인·공유 상태·공유 대기 wake를 main.dart 공장과 같이 둔다.
/// 백그라운드 isolate에는 전역 조립이 없을 수 있어 [sharing]이 없으면
/// "미배선은 미완료"로 둔다(계약: missing wiring is not ready).
Future<bool> headlessRebuildRequired(
  CommunityStore store,
  SharedPreferences prefs, {
  Future<PersonalDbFacts> Function()? personalDbFacts,
  RebuildPersonalCheck? personalCheck,
  SharingStatusService? sharing,
  RebuildSharingWake? onSharingPending,
}) async =>
    // 판정을 끝내지 못했으면(다른 일꾼이 배타권을 쥠) 차단을 유지한다 — 일시 경합이라 안내는 호출한 쪽이 가린다.
    await headlessRebuildDecision(
      store,
      prefs,
      personalDbFacts: personalDbFacts,
      personalCheck: personalCheck,
      sharing: sharing,
      onSharingPending: onSharingPending,
    ) !=
    HeadlessRebuildDecision.clear;

/// 백그라운드 다시 불러오기 판정 결과. [pending] 은 다른 일꾼이 개인 배타권을 쥐고 있어 판정을 끝내지 못한 일시 경합이다
/// (필요 여부를 정한 것이 아니다). 알림 수집은 [pending] 에서 안내를 띄우지 않고 다음 기회에 다시 판정한다.
enum HeadlessRebuildDecision { clear, blocked, pending }

Future<HeadlessRebuildDecision> headlessRebuildDecision(
  CommunityStore store,
  SharedPreferences prefs, {
  Future<PersonalDbFacts> Function()? personalDbFacts,
  RebuildPersonalCheck? personalCheck,
  SharingStatusService? sharing,
  RebuildSharingWake? onSharingPending,
}) async {
  final id = prefs.getString(AppPrefsKeys.standaloneUsername) ?? '';
  try {
    return await CommunityRebuild(
    store: store,
    localDatasetId: store.localDatasetId,
    scopeGeneration: () => 0,
    sourceNamespace: () async => id.isEmpty ? '' : datasetKeyForOfficialId(id),
    gateFresh: () async => false,
    personalCheck:
        personalCheck ??
        () => _headlessPersonalCheck(
          id.isEmpty ? null : () => Future<String?>.value(id),
        ),
    sharing: sharing ?? SharingScope.service,
    onSharingPending:
        onSharingPending ??
        (_) {
          // 예약은 기다리지 않지만 실패는 버리지 않는다(P3-14): 원 오류를 진단에 남긴다.
          // 공유 대기는 영속 기록이라 다음 주기 작업이 다시 깨운다.
          unawaited(
            Future<void>.sync(
              () => const NativeWorkScheduler().registerOneOffTask(
                'community-upload-wake-v3',
                communityPeriodicTaskName,
              ),
            ).catchError((Object error) {
              RuntimeDiagnostics.emit(
                RuntimeDiagEvent.channel,
                RuntimeDiagStage.error,
                code: 'upload_wake_schedule_failed',
                error: error,
              );
            }),
          );
        },
    personalDbPath: LocalDbService.getDbPath,
    personalDbFacts: personalDbFacts ?? LocalDbService.personalDbFacts,
  ).required()
        ? HeadlessRebuildDecision.blocked
        : HeadlessRebuildDecision.clear;
  } on RebuildJudgmentPending {
    return HeadlessRebuildDecision.pending;
  }
}

/// D217 로컬 개인 확인(백그라운드 isolate 용). 서버 요청 0.
Future<RebuildPersonalAccess> _headlessPersonalCheck(
  Future<String?> Function()? officialAccountId,
) async {
  try {
    final result = await checkPersonalAccess(
      officialAccountId:
          officialAccountId ??
          () async {
            final prefs = await SharedPreferences.getInstance();
            final id = prefs.getString(AppPrefsKeys.standaloneUsername);
            return (id == null || id.isEmpty) ? null : id;
          },
    );
    return switch (result.status) {
      PersonalAccessStatus.ok => RebuildPersonalAccess.ready,
      PersonalAccessStatus.noOfficialAccount =>
        RebuildPersonalAccess.loginRequired,
      PersonalAccessStatus.ownerEmpty => RebuildPersonalAccess.ownerRequired,
      PersonalAccessStatus.locked ||
      PersonalAccessStatus.ownerQuarantined => RebuildPersonalAccess.locked,
      PersonalAccessStatus.accountChangePending =>
        RebuildPersonalAccess.scopeChanged,
    };
  } catch (_) {
    return RebuildPersonalAccess.storageUnavailable;
  }
}

/// Standalone 하루 1회 로그인 점검.
///
/// 토큰은 10분짜리라(2026-10-30 실측, 예전 1시간 아님) 미리 갱신해 둘 이유는 없다. 대신 앱이 닫혀 있는 동안 비밀번호가 바뀌거나
/// 계정이 잠긴 것을 미리 알아채서, 사용자가 동기화하다 실패하기 전에 "재로그인 필요" 알림을 띄운다.
/// 조치 알림은 UserActionNotifier의 공통 게시 경로를 사용한다.
/// 예전 문자열 알림 키는 이관 시 마지막 요청 시각을 읽는 용도로만 남긴다.
class BackgroundLoginCheck {
  static const taskName = personalLoginTaskName;

  /// 같은 사유로 매일 알리지 않는다.
  static const alertCooldown = Duration(hours: 72);

  /// 백그라운드에서 한 번 실행. 알림을 요청했으면 true.
  static Future<bool> run({DateTime? now}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload(); // 앱 isolate 가 쓴 최신 값을 읽는다
    final mode = AppModeX.fromString(prefs.getString(AppPrefsKeys.appMode));
    if (mode != AppMode.standalone) return false;
    if (prefs.getBool(AppPrefsKeys.standaloneDemoMode) ?? false) return false;
    // 보안 저장소 v10 이관은 포그라운드 앱만 한다(비밀번호를 읽기 전에 확인).
    if (!await SecureStorageMigration.isDone(prefs)) return false;
    await CommunityReset.resumeCleanupAtStartup(openCommunityStoreForBackground);
    // 최근에 앱이 로그인해 둔 토큰이 살아 있으면 점검할 필요가 없다.
    if (await StandaloneAuthService.isTokenValid()) {
      return false;
    }

    final actionScope = await UserActionNotifier.processingScope();
    final result = await StandaloneAuthService.relogin();
    if (!result.needsManualLogin) return false; // 성공 또는 일시 오류(다음 날 다시)
    return _requestAlert(prefs, now ?? DateTime.now(), actionScope);
  }

  static Future<bool> _requestAlert(
    SharedPreferences prefs,
    DateTime now,
    String expectedScope,
  ) async {
    if (await UserActionNotifier.processingScope() != expectedScope) {
      return false;
    }
    final previous = prefs.getString(AppPrefsKeys.standaloneAuthAlert) ?? '';
    final previousAt =
        prefs.getInt('standalone_auth_action_last_at') ??
        int.tryParse(previous.split('|').first);
    if (previousAt != null &&
        (prefs.getString('standalone_auth_action_last_scope') ??
                expectedScope) ==
            expectedScope &&
        now.millisecondsSinceEpoch >= previousAt &&
        now.millisecondsSinceEpoch - previousAt <
            alertCooldown.inMilliseconds) {
      return false;
    }
    await prefs.setInt(
      'standalone_auth_action_last_at',
      now.millisecondsSinceEpoch,
    );
    await prefs.setString('standalone_auth_action_last_scope', expectedScope);
    await UserActionNotifier.setOfficialLoginRequired(
      true,
      expectedScope: expectedScope,
    );
    return true;
  }

  @visibleForTesting
  static bool schedulingEnabled = true;

  /// Standalone(데모 제외) 로그인 상태에서 켠다. 이미 등록돼 있으면 그대로 둔다.
  static Future<void> schedule() async {
    if (!schedulingEnabled) return;
    try {
      await const NativeWorkScheduler().registerPeriodicTask(
        personalLoginWorkName,
        taskName,
        frequency: personalLoginFrequency,
        initialDelay: personalLoginDelay,
        constraints: Constraints(
          networkType: NetworkType.connected,
          requiresBatteryNotLow: true,
        ),
        existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
      );
    } catch (_) {
      // 예약 진단은 스케줄러가 기록한다. 개인 신고 조회는 계속한다.
    }
  }

  /// Client 모드 전환·데모·로그아웃 때 끈다.
  static Future<void> cancel() async {
    if (!schedulingEnabled) return;
    try {
      await const NativeWorkScheduler().cancelByUniqueName(personalLoginWorkName);
    } catch (_) {}
  }
}
