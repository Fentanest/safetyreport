import '../community/notify/user_action_notifier.dart';
import 'native_work_scheduler.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import 'work_log.dart';
import '../community/diagnostics/diagnostics_delivery.dart';
import 'bundled_sqlite.dart';
import 'worker_finish.dart';

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';

import '../community/raw_backfill_runtime.dart';
import '../community/soft_reset.dart';
import '../community/cloud_availability.dart';
import '../community/consent_catchup.dart';
import '../community/sharing/sharing_assembly.dart';
import '../community/community_wiring.dart';
import 'sync_engine.dart';

import 'dart:ui' show DartPluginRegistrant;

import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../community/community_store.dart';
import '../community/gate/gate_state.dart' show datasetKeyForOfficialId;
import '../community/rebuild/community_rebuild.dart';
import '../community/upload/community_schedule.dart';
import '../community/upload/community_uploader.dart' show UploadRunResult;
import '../community/upload/upload_background.dart';
import '../community/backfill_progress.dart';
import '../community/campaign/control/ownership.dart';
import '../community/campaign/slice/auth_product_adapters.dart'
    show registerM1fAuthProduct, registerAuthProductConsumers;
import '../community/campaign/slice/slice_wiring.dart';
import '../community/campaign/slice/slice_runner.dart' show SliceStatus;
import '../community/update_requirement.dart';
import '../community/upload_pause.dart';
import '../models/app_mode.dart';
import 'app_prefs_keys.dart';
import 'app_version.dart';
import 'local_db_service.dart';
import 'secure_storage_migration.dart';
import 'standalone_auth_service.dart';

/// WorkManager 백그라운드 isolate 진입점(main.dart 가 initialize 에 넘긴다).
@pragma('vm:entry-point')
void backgroundTaskDispatcher() {
  // Compatibility dispatcher for already persisted old Worker names.
  Workmanager().executeTask((task, inputData) async {
    DartPluginRegistrant.ensureInitialized();
    registerM1fAuthProduct(openStore: openCommunityStoreForBackground);
    registerAuthProductConsumers();
    try {
      final result = await dispatchFixedBackgroundTask(task);
      return result != 'unknown_task' && result != 'bootstrap_failed';
    } finally {
      await finishWorkerAfterDbClose(() async {});
    }
  });
}

const communityCampaignWakeTaskName = 'community-campaign-wake';

/// Worker 완료의 **유일한** 직렬화 지점. `resourcesEnded:true` 리터럴은 여기에만 있다.
/// [OwnedTerminal]이 가진 broker 발급 proof가 이 session의 것이고 아직 finish를 보내지 않았을 때만
/// 보낸다. Observed/OwnedPending/NotAdmitted에는 finish를 보내지 않는다(r3는 false 보고를 받지 않는다).
Future<void> sendWorkerFinish(
  MethodChannel channel,
  WorkerSession session,
  DispatchResult result, {
  Future<void> Function()? closeDatabase,
}) async {
  // Pending owns this dispatch but cannot invent a resourcesEnded proof.
  // Observers do not close another dispatch's resources.
  final broker = OwnershipBroker.engine;
  if (result is OwnedPending) {
    if (broker.ownsWorkerSession(session)) {
      await finishWorkerAfterDbClose(() async {}, closeDatabase: closeDatabase);
    }
    return;
  }
  if (result is! OwnedTerminal ||
      !broker.beginFinish(session, result.proof, result.outcome)) {
    return;
  }
  await finishWorkerAfterDbClose(
    () => _sendWorkerFinish(channel, session, result),
    closeDatabase: closeDatabase,
  );
}

Future<void> _sendWorkerFinish(
  MethodChannel channel,
  WorkerSession session,
  OwnedTerminal result,
) async {
  final broker = OwnershipBroker.engine;
  // 계약 r3: bootstrap 전용은 ready → handshake → finish. native가 Ready가 아니면 StorageWait로
  // 거절하는 것은 예외로 온다 — 삼키고 두 번째 ready·업무 body 우회 없이 native의 retry에 맡긴다.
  final diagnosticCall = RuntimeDiagnostics.nextCall();
  RuntimeDiagnostics.emit(
    RuntimeDiagEvent.channel,
    RuntimeDiagStage.call,
    channel: RuntimeDiagChannel.communityWork,
    method: 'finish',
    call: diagnosticCall,
    handle: session.claimedHandle,
    target: session.mode.name,
  );
  try {
    await channel.invokeMethod<void>('finish', {
      'outcome': result.outcome,
      'resourcesEnded': true,
    });
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.reply,
      channel: RuntimeDiagChannel.communityWork,
      method: 'finish',
      call: diagnosticCall,
      handle: session.claimedHandle,
      target: session.mode.name,
      code: result.outcome,
    );
    broker.acknowledgeFinish(session);
  } on PlatformException catch (e) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      channel: RuntimeDiagChannel.communityWork,
      method: 'finish',
      call: diagnosticCall,
      handle: session.claimedHandle,
      target: session.mode.name,
      code: e.code,
      error: e,
    );
    if (session.mode == WorkerMode.bootstrap && e.code == 'StorageWait') {
      broker.acknowledgeFinish(session);
    } else {
      broker.deferFinish(session);
    }
  } catch (e) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      channel: RuntimeDiagChannel.communityWork,
      method: 'finish',
      call: diagnosticCall,
      handle: session.claimedHandle,
      target: session.mode.name,
      error: e,
    );
    broker.deferFinish(session);
  }
}

Future<void> runFixedCommunityBackground() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  // Worker entry에서도 공통 인증 세대 서비스의 제품 binding을 등록한다(기본 off면 no-op).
  registerM1fAuthProduct(openStore: openCommunityStoreForBackground);
  registerAuthProductConsumers();
  const channel = MethodChannel('com.fentanest.mysafetyreport/community_work');
  final broker = OwnershipBroker.engine;
  final pending = broker.pendingWorkerFinish;
  if (pending != null) {
    await sendWorkerFinish(
      channel,
      pending,
      OwnedTerminal(pending.finishOutcome!, pending.finishProof!),
    );
    return;
  }
  Map<String, Object?>? input;
  final diagnosticCall = RuntimeDiagnostics.nextCall();
  RuntimeDiagnostics.emit(
    RuntimeDiagEvent.channel,
    RuntimeDiagStage.call,
    channel: RuntimeDiagChannel.communityWork,
    method: 'ready',
    call: diagnosticCall,
  );
  try {
    input = await channel.invokeMapMethod<String, Object?>('ready');
    RuntimeDiagnostics.workerReady(diagnosticCall, input);
  } catch (e) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      channel: RuntimeDiagChannel.communityWork,
      method: 'ready',
      call: diagnosticCall,
      code: e is PlatformException ? e.code : null,
      error: e,
    );
    input = null;
  }
  // ready 실패: engine 정체성·mode를 알 수 없다. 종료 증거가 없으므로 finish를 보내지 않는다.
  if (input == null) return;
  final task = input['task']?.toString() ?? 'unknown';
  final control = input['campaignControl'];
  final handle = control is Map ? control['handle']?.toString() : null;
  final isBootstrap =
      task == communityCampaignWakeTaskName &&
      input['campaignBootstrap'] == true;
  final isClaimed =
      task == communityCampaignWakeTaskName &&
      !isBootstrap &&
      handle != null &&
      handle.isNotEmpty;
  final session = broker.bindWorkerSession(
    isBootstrap
        ? WorkerMode.bootstrap
        : (isClaimed ? WorkerMode.claimed : WorkerMode.legacy),
    claimedHandle: isClaimed ? handle : null,
  );
  // 같은 engine의 두 번째 호출은 관찰자다: 별도 finish를 보내지 않는다.
  if (session == null) return;
  DispatchResult result;
  try {
    if (task == communityCampaignWakeTaskName) {
      result = await dispatchCampaignWake(input, session: session);
    } else {
      // legacy 고정 작업: 기존 legacy 완료 경로(별도 typed branch). campaign handle/permit과 무관.
      final outcome = await dispatchFixedBackgroundTask(task);
      final proof = broker.completionProof(session);
      result = proof == null
          ? const OwnedPending('legacy_no_proof')
          : OwnedTerminal(outcome, proof);
    }
  } catch (_) {
    final proof = broker.completionProof(session);
    result = proof == null
        ? const OwnedPending('dispatch_exception')
        : OwnedTerminal('bootstrap_failed', proof);
  }
  await sendWorkerFinish(channel, session, result);
}

/// campaign wake / bootstrap 진입 (sol-m1c r1: `ready` 응답의 campaignBootstrap·campaignControl).
/// - `campaignBootstrap:true`: body 권한 없는 전용 bootstrap engine. DB를 열어 검증하고 끝낸다.
/// - `campaignControl.handle`: native가 engine 생성 전에 claim한 Reserved driver → slice를 그 handle로 실행.
/// - 그 밖(옛 token·legacy 예약): engine body 없이 재평가만 요청한다.
///
/// 결과는 문자열이 아니라 [DispatchResult]다. 완료 proof는 소유 종료가 확인된 경우에만 붙는다.
Future<DispatchResult> dispatchCampaignWake(
  Map<String, Object?> input, {
  Future<CommunityStore?> Function()? openStore,
  WorkerSession? session,
}) async {
  if (!CampaignSliceWiring.available) return const NotAdmitted('disabled');
  final broker = OwnershipBroker.engine;
  final control = input['campaignControl'];
  final handle = control is Map ? control['handle']?.toString() : null;
  final isBootstrap = input['campaignBootstrap'] == true;
  final mode = isBootstrap
      ? WorkerMode.bootstrap
      : ((handle == null || handle.isEmpty)
            ? WorkerMode.legacy
            : WorkerMode.claimed);
  // 직접 호출(시험·진입점 밖)이면 이 호출이 session의 유일한 dispatcher다.
  final own = session == null;
  final s = session ?? broker.bindWorkerSession(mode, claimedHandle: handle);
  if (s == null) return const Observed('worker_session_active');
  try {
    // 업무 DB는 native 입력을 분류하고 권한(bootstrap capability 또는 driver 입장)을 얻은 **뒤**에만
    // 열린다 (R2-P2-A). 여기서는 열지 않는다.
    Future<CommunityStore?> opener() async {
      await BundledSqlite.initialize();
      return (openStore ?? openCommunityStoreForBackground)();
    }

    if (isBootstrap) {
      final r = await CampaignSliceWiring.runBootstrapOnly(opener, session: s);
      if (r == null) return const NotAdmitted('disabled');
      final proof = r.completion;
      if (proof == null) {
        return r.reason == 'bootstrap_observed'
            ? const Observed('bootstrap_observed')
            : OwnedPending(r.reason);
      }
      if (r.reason == 'bootstrap_failed') {
        return OwnedTerminal('bootstrap_failed', proof);
      }
      return OwnedTerminal(
        r.status == SliceStatus.ran ? 'executed' : 'deferred',
        proof,
      );
    }
    if (handle == null || handle.isEmpty) {
      // 옛 token/legacy 예약: 재평가 요청 RPC 하나뿐이고 소유한 자원이 없다.
      await CampaignSliceWiring.requestEvaluationOnly();
      final proof = broker.completionProof(s);
      return proof == null
          ? const OwnedPending('legacy_no_proof')
          : OwnedTerminal('deferred', proof);
    }
    final r = await CampaignSliceWiring.runSliceLazy(
      opener,
      'wake',
      claimedHandle: handle,
      session: s,
    );
    if (r == null) return const NotAdmitted('disabled');
    final proof = r.completion;
    if (proof != null) {
      return OwnedTerminal(
        r.status == SliceStatus.ran ? 'executed' : 'deferred',
        proof,
      );
    }
    if (r.reason == 'cleanup_pending' || r.reason == 'slice_failed') {
      return OwnedPending(r.reason);
    }
    return Observed(r.reason);
  } finally {
    if (own &&
        s.finishPhase == WorkerFinishPhase.active &&
        s.ownedOps.isEmpty) {
      broker.releaseWorkerSession(s);
    }
  }
}

Future<String> dispatchFixedBackgroundTask(String task) =>
    task == diagnosticsTaskName
    ? WorkLog.duringDelivery(() => _dispatchFixedBackgroundTask(task))
    : WorkLog.track(
        WorkCategory.schedule,
        WorkStage.schedule,
        () => _dispatchFixedBackgroundTask(task),
        result: (value) => value == 'executed'
            ? WorkResult.completed
            : value == 'not_eligible'
            ? WorkResult.notEligible
            : value == 'bootstrap_failed'
            ? WorkResult.bootstrapFailed
            : WorkResult.deferred,
      );

Future<String> _dispatchFixedBackgroundTask(String task) async {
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
  try {
    DartPluginRegistrant.ensureInitialized();
    await BundledSqlite.initialize();
    await AppVersion.load();
    if (!await SecureStorageMigration.isDone()) return 'bootstrap_required';
    if (task == diagnosticsTaskName) {
      // 연동을 선택하지 않은 폰은 진단 전송을 시작하지 않는다(206 요청 0).
      // 판정을 읽지 못하면 "확인 못 함"으로 다음 기회에 다시 본다(deferred).
      final bool mayQuery;
      try {
        mayQuery = await mayQuerySharingBackground();
      } catch (_) {
        return 'deferred';
      }
      if (!mayQuery) return 'not_eligible';
      final result = await DiagnosticsDelivery.runForApp();
      return result == 'waiting_auth' ? 'deferred' : result;
    }
    if (task == communityStatusTaskName) return await runCommunityStatusTask();
    if (task == CommunityReset.retryTask) {
      final store = await CommunityStore.open();
      // 철회 재시도도 공유 판정 문 뒤에 둔다(P2-4b). 진행 중인 철회는 표시가
      // 남아 있어 문을 통과한다. 판정을 읽지 못하면 다음 기회에 다시 본다.
      bool mayQuery = false;
      try {
        mayQuery = await mayQuerySharingBackground();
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
    return await runCommunityUploadTask(task) ? 'executed' : 'deferred';
  } catch (_) {
    return 'bootstrap_failed';
  }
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
    final store = await (openStore ?? openCommunityStoreForBackground)();
    if (store == null) return 'bootstrap_failed';
    // 연동을 선택하지 않은 폰은 중앙 상태 확인을 시작하지 않는다(206 요청 0).
    // 판정을 읽지 못하면 "확인 못 함"으로 다음 기회에 다시 본다(deferred).
    final bool mayQuery;
    try {
      mayQuery =
          await mayQuerySharingBackground(openStore: () async => store);
    } catch (_) {
      return 'deferred';
    }
    if (!mayQuery) {
      return 'not_eligible';
    }
    final gate =
        await (verifyGate?.call(store, prefs) ??
            refreshGateHeadless(store, prefs: prefs));
    await store.setMeta(
      'last_status_work_at',
      DateTime.now().toUtc().toIso8601String(),
    );
    if (gate != HeadlessGate.ok) return 'deferred';
    if (wakeUpload != null) {
      await wakeUpload();
    } else {
      await registerBackgroundJobs();
      await const NativeWorkScheduler().registerOneOffTask(
        'community-upload-wake-v3',
        communityPeriodicTaskName,
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: ExistingWorkPolicy.keep,
      );
    }
    return 'executed';
  } catch (_) {
    return 'bootstrap_failed';
  }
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
  Future<bool> Function(CommunityStore store, {DateTime? now})? recoveryCheck,
}) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final mode = AppModeX.fromString(prefs.getString(AppPrefsKeys.appMode));
    if (mode != AppMode.standalone) return true;
    if (prefs.getBool(AppPrefsKeys.standaloneDemoMode) ?? false) return true;
    // v10 이관 또는 v11 신규 설치 준비 표시 전에는 백그라운드가 보안 저장소를 열지 않는다.
    if (!await SecureStorageMigration.isDone(prefs)) return true;
    final store = await (openStore ?? openCommunityStoreForBackground)();
    if (store == null) return false; // community.db 를 열지 못함 — 저장 전 실패
    // 공유를 선택하지 않은 폰은 주기·자정·복구·재개·원본 보충·철회 재시도를
    // 시작하지 않는다(206 요청 0, P2-4b). 진단·상태 확인과 같은 문이다.
    // 읽기 실패(unknown)는 재시도 쪽으로 닫는다(false 반환 → deferred).
    final bool mayQuery;
    try {
      mayQuery = await mayQuerySharingBackground(
        openStore: () async => store,
      );
    } catch (_) {
      return false;
    }
    if (!mayQuery) return true;
    if (task == communityMidnightTaskName) await registerMidnightTask(now: now);
    // M1f: 업로드용 gate·잠금·pause의 조기 반환과 **분리**해 먼저 한 번 slice를 시도한다.
    // 로컬 유닛(U-C.local·U-G: C0/C1/C5)은 이 입장만으로 실행되고, 네트워크 유닛(U-N·U-R·U-C.recv·
    // U-M2)은 아래 지연 평가 gate를 통과해야만 실행된다 — 이미 있던 금지를 완화하지 않는다.
    // 등록된 scope 활성 정책이 실제 상태를 판정한다.
    if (CampaignSliceWiring.available) {
      await CampaignSliceWiring.runSliceFromTrigger(
        store,
        'periodic',
        verify: () async {
          final g =
              await (verifyGate?.call(store, prefs) ??
                  refreshGateHeadless(store, prefs: prefs));
          if (g != HeadlessGate.ok) return false;
          if ((await UpdateRequirement.load(prefs)).locked) return false;
          return await UploadPause.read(store) == null;
        },
        networkAllowed: () async {
          final g =
              await (verifyGate?.call(store, prefs) ??
                  refreshGateHeadless(store, prefs: prefs));
          if (g != HeadlessGate.ok) return false;
          if ((await UpdateRequirement.load(prefs)).locked) return false;
          return await UploadPause.read(store) == null;
        },
      );
    }
    // Inactive context must still get a bounded opportunity to recover.
    final gate =
        await (verifyGate?.call(store, prefs) ??
            refreshGateHeadless(store, prefs: prefs));
    final backgroundCache = CacheGateCheck(
      store: store,
      background: true,
      now: () => now ?? DateTime.now(),
    );
    final cachedUpload =
        gate == HeadlessGate.transient &&
        await backgroundCache.allowStatusFailure();
    if (gate != HeadlessGate.ok && !cachedUpload) {
      if (gate == HeadlessGate.transient) {
        // 과거(지난) nextAttemptAt 을 받아도 scheduleCloudRecovery 가 최소 지연을 둔다(결함 2:
        // probe 진행 중 로컬 재실행 루프 방지). PC·모바일 공용 원칙 cloud-retry-brief 참조.
        await scheduleCloudRecovery(
          CloudAvailability.shared?.nextAttemptAt ??
              (now ?? DateTime.now()).add(const Duration(minutes: 5)),
          now: () => now ?? DateTime.now(),
        );
      }
      return true;
    }
    // 필수 버전 잠금(6절): 업로드·1회 전송·진행 보고를 하지 않는다. status 는 위 게이트 확인에서 이미 다시 봤다.
    if ((await UpdateRequirement.load(prefs)).locked) {
      await BackfillProgress.report(store, background: true);
      return true;
    }
    // 업로드 일시 중지(5절): 업로드 시도 0회. 재개 시각이 있으면 그 시각(+지터)에 한 번만 다시 깨운다.
    final pause = await UploadPause.read(store);
    if (pause != null) {
      await UploadPause.scheduleResumeWake(pause, now: now);
      await RawBackfillRuntime.run(
        store: store,
        verify: () async => true,
        background: true,
      );
      return true;
    }
    if (cachedUpload) {
      // This fallback is ordinary upload only. It cannot start backfill,
      // consent catch-up, campaign/challenge work or 851 reissue.
      final runCached =
          upload ?? ((String trigger) => uploadFromBackground(store, trigger));
      await catchUp('os', store: store, runUpload: runCached, now: now);
      if (await (recoveryCheck ?? recoveryDue)(store, now: now)) {
        await runCached('recovery');
      }
      await backgroundCache.flush();
      return true;
    }
    // 백그라운드 isolate 에는 main.dart 의 SyncEngine.rebuildBlocks 가 없다 — 다시 불러오기가 필요하거나 진행·일시정지 중이면
    // 동의 후 전체 수집(SyncEngine.start)이 그보다 먼저 돌지 않게 같은 판정을 여기서 건다(포그라운드와 같은 규칙).
    SyncEngine.rebuildBlocks ??= () => headlessRebuildRequired(store, prefs);
    final Future<UploadRunResult> Function(String) run =
        upload ?? ((String trigger) => uploadFromBackground(store, trigger));
    await catchUp('os', store: store, runUpload: run, now: now);
    // The gate was verified a moment ago at the top of this task; the runtime itself looks at the
    // local state first (v2 ready? already done?) and never asks the server again just to find out.
    await RawBackfillRuntime.run(
      store: store,
      verify: () async => true,
      background: true,
    );
    await ConsentCatchup(store).dispatch(
      verify: () async =>
          await refreshGateHeadless(store, prefs: prefs) == HeadlessGate.ok,
      manifest: () async => (await CommunityWiring.refreshManifest(store)).isOk,
      collectAll: () async {
        await StandaloneAuthService.reloadStatus();
        final ctx = await store.activeContext();
        if (ctx == null) return false;
        final result = await SyncEngine.start(
          fullSync: true,
          preserveDataset: true,
          catchupKey: ConsentCatchup.jobKey(ctx),
          backgroundWorker: true,
        );
        return !result.failed && !result.busy && !result.cancelled;
      },
    );
    // 복구는 자정 결과와 별개다(자정 key 가 다른 실행에 잡혀 deferred 여도 재시도 시각이 된 행은 보낸다)
    if ((task == communityPeriodicTaskName ||
            task == communityRecoveryTaskName ||
            task == uploadResumeTaskName) &&
        await (recoveryCheck ?? recoveryDue)(store, now: now)) {
      await run('recovery');
    }
    return true;
  } catch (_) {
    return false;
  }
}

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
}) {
  final id = prefs.getString(AppPrefsKeys.standaloneUsername) ?? '';
  return CommunityRebuild(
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
          try {
            const NativeWorkScheduler().registerOneOffTask(
              'community-upload-wake-v3',
              communityPeriodicTaskName,
            );
          } catch (_) {}
        },
    personalDbPath: LocalDbService.getDbPath,
    personalDbFacts: personalDbFacts ?? LocalDbService.personalDbFacts,
  ).required();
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
      PersonalAccessStatus.locked || PersonalAccessStatus.ownerQuarantined =>
        RebuildPersonalAccess.locked,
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
  static const taskName = 'standaloneDailyLoginCheck';
  static const _uniqueName = 'standalone-daily-login-check';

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
        _uniqueName,
        taskName,
        frequency: const Duration(hours: 24),
        initialDelay: const Duration(hours: 6),
        constraints: Constraints(
          networkType: NetworkType.connected,
          requiresBatteryNotLow: true,
        ),
        existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
      );
    } catch (_) {
      // 플러그인이 없는 환경(테스트 등)에서는 조용히 넘어간다.
    }
  }

  /// Client 모드 전환·데모·로그아웃 때 끈다.
  static Future<void> cancel() async {
    if (!schedulingEnabled) return;
    try {
      await const NativeWorkScheduler().cancelByUniqueName(_uniqueName);
    } catch (_) {}
  }
}
