import 'reconfirmation/cloud_writer_recovery.dart'
    show readOfficialSaveCandidate;
import 'reconfirmation/official_account_reconfirmation.dart';
import 'reconfirmation/reconfirmation_execution.dart';
import 'reconfirmation/reconfirmation_record.dart';
import 'diagnostics/runtime_diagnostics.dart';
import '../services/work_log.dart';
import 'upload/share_upload_defaults.dart';
import 'upload/persistent_share_upload_service.dart';
import 'v3/persistence.dart' show V3WriteExecutor;
import 'auth/shared_scope_wiring.dart';
import 'auth/shared_scope_assessment.dart';
import 'auth/auth_commit_fence.dart' show AuthFenceWait;
import 'auth/sharing_job_writes.dart';
import 'campaign/control/ownership.dart';
import 'sharing/sharing_assembly.dart';
import 'sharing/sharing_recovery.dart';
import 'consent_catchup.dart';
import 'auth/auth_control_sharing.dart';
import 'manifest_result.dart';
import 'lease_liveness.dart';
import 'soft_reset.dart';
import '../services/maintenance_service.dart';
// T5(게이트·초기화) ↔ T6(capture·업로드) 연결 (통합, `contracts/community-ingest/interfaces.md`).
//
// main.dart 가 게이트를 만든 직후 한 번 호출한다. 병렬 작업 중 비어 있던 자리를 실제 구현으로 채우고,
// 연결이 없을 때 통과하던 경로(fail-open)를 막는다.
import 'dart:async';

import '../services/community_auth_config.dart';
import '../services/community_auth_service.dart';
import 'capture/fine_estimate_resend.dart';
import 'capture/server_completed.dart' as completed;
import 'community_store.dart';
import 'gate/community_gate.dart';
import 'upload/community_ingest_client.dart';
import 'upload/community_schedule.dart' as schedule;
import 'upload/community_uploader.dart';
import 'upload/upload_background.dart' show activeUploadLeaseInfo;
import 'upload/upload_controller.dart';
import 'upload/upload_defaults.dart';
import 'upload_hooks.dart';
import 'upload_pause.dart';
import 'update_requirement.dart';
import 'backfill_progress.dart';
import 'raw_backfill_runtime.dart';
import 'package:flutter/foundation.dart'
    show ValueNotifier, VoidCallback, visibleForTesting;
import '../services/sync_engine.dart';
import '../services/sync_operation_admission.dart';

/// 포그라운드 uploader 용 게이트 어댑터: 새 작업은 60초 이내 재검증(plan §6.1).
class LiveGateCheck
    implements
        CommunityGateCheck,
        CommunityGenerationFence,
        CommunityScopeFence {
  @override
  Object get generation => gate.generation;
  @override
  String? get contributorFingerprint =>
      gate.canEnter ? gate.lastStatus?.fingerprint : null;
  LiveGateCheck(this.gate);
  final CommunityGate gate;
  String? _blockedState;

  SharingServerDecision get writerDecision {
    if (gate.writerSuperseded || gate.writerConnectionBlockCode != null) {
      return SharingServerDecision.denied;
    }
    return gate.writerConnectionDelayed
        ? SharingServerDecision.unknown
        : SharingServerDecision.allowed;
  }

  @override
  Future<bool> requireFresh() async {
    // Some writer and reconfirmation holds exist only in this sharing verdict.
    final verified = await gate.requireFreshSharing();
    _blockedState = !verified.canEnter
        ? verified.state
        : gate.writerSuperseded
        ? 'writer_superseded'
        : gate.writerConnectionBlockCode;
    return _blockedState == null;
  }

  @override
  String? get blockedState => _blockedState;

  @override
  void invalidate(String reason) => gate.invalidate(reason);
}

class CommunityWiring {
  CommunityWiring._();

  static Future<ReconfirmationResult>? _reconfirmation;
  static String? _wokenConfirmation;

  static Future<ReconfirmationResult> resumeReconfirmation({
    required CommunityStore store,
    required CommunityAuthService auth,
    required ReconfirmationRecord record,
  }) async {
    final pending = _reconfirmation;
    if (pending != null) return pending;
    final flight = _resumeReconfirmation(store, auth, record);
    _reconfirmation = flight;
    try {
      return await flight;
    } finally {
      if (identical(_reconfirmation, flight)) _reconfirmation = null;
    }
  }

  static Future<ReconfirmationResult> _resumeReconfirmation(
    CommunityStore store, CommunityAuthService auth, ReconfirmationRecord record,
  ) async {
    final currentGate = gate;
    var stage = ReconfirmationStage.continuePreparation;
    if (currentGate == null || sharingStatus == null) {
      return const ReconfirmationResult(ReconfirmationOutcome.wait).report(stage);
    }
    bool current() => identical(gate, currentGate) && currentGate.appMode == 'standalone';
    try {
      if (!await hasReconfirmedAccess(store, record, auth: auth)) {
        if (await readRetainedWriterReconnect(store, record, auth: auth) !=
                null ||
            await readOfficialSaveCandidate(
                  store,
                  auth: auth,
                  record: record,
                ) !=
                null) {
          return const ReconfirmationResult(ReconfirmationOutcome.pending)
              .report(stage);
        }
        final scope = await ReconfirmationExecution.open(
          shared: store.path, scopeRoot: store.creationScopeRoot, record: record,
        );
        final local = await scope.validate(
          allowActive: true, requireFresh: false,
          allowConfirmed: await hasReconfirmedAccess(
            store, record, requireCaptureOrigin: false,
          ),
        );
        if (local.login.tag == null || local.sql.loginTransitionPending) {
          await scope.readFresh(auth, local, isCurrent: () async => current());
          await auth.recheckReconfirmedPreparation(scope);
        }
        if (!current()) {
          return const ReconfirmationResult(ReconfirmationOutcome.changed)
              .report(stage);
        }
        final result = await scope.run(() => currentGate.refreshReconfirmedWriter(scope));
        if (result.outcome != ReconfirmationOutcome.saved) {
          return result.report(stage);
        }
      }
      stage = ReconfirmationStage.continueSharing;
      if (!current() || await sharingStatus?.isSharingActive() != true) {
        return const ReconfirmationResult(ReconfirmationOutcome.wait).report(stage);
      }
      if (record.confirmationId != _wokenConfirmation) {
        _wokenConfirmation = record.confirmationId;
        // The existing controller resumes only the active grant's pending
        // jobs, followed by manifest and the normal upload admission.
        CommunityUploadController.instance.wake('recovery');
      }
      return const ReconfirmationResult(ReconfirmationOutcome.saved);
    } catch (error) {
      return ReconfirmationResult.fromFailure(error).report(stage, error: error);
    }
  }

  static Future<void> resumeStoredReconfirmation(
    CommunityStore store, CommunityAuthService auth,
  ) async {
    try {
      final record = await retainedReconfirmation(store);
      if (record != null) await resumeReconfirmation(store: store, auth: auth, record: record);
    } on FormatException {
      // The ordinary gate continues to hold the damaged approval.
    }
  }

  static CommunityGate? _gate;

  /// 시작 때 홈을 먼저 열면 게이트 연결([wire])보다 화면이 먼저 그려질 수 있다.
  /// 게이트를 처음 읽은 위젯이 null 을 붙잡고 영영 안내를 못 그리는 일이 없도록,
  /// 설치·교체를 알리는 알림을 함께 둔다(위젯은 [installedGate] 를 듣는다).
  static final ValueNotifier<CommunityGate?> installedGate = ValueNotifier(
    null,
  );

  static CommunityGate? get gate => _gate;

  static set gate(CommunityGate? value) {
    if (identical(_gate, value)) return;
    _gate = value;
    installedGate.value = value;
  }

  /// The exact FLOW-assembled service. No independent selection holder.
  static SharingStatusService? get sharingStatus => SharingScope.service;
  static Future<void> Function()? _recoverPendingSharing;

  /// 공유 시작이 같은 엔진 동기화에 밀렸을 때, 그 동기화가 끝나는 순간 확인
  /// 기록으로 작업을 다시 시작하는 1회성 듣기. 화면이 이미 닫혔어도 동작한다.
  static int _wireGeneration = 0;
  static VoidCallback? _jobRecoveryOwnerListener;
  static VoidCallback? _jobRecoveryRunListener;
  static int? _jobRecoveryRunningGen;

  static void _clearJobRecoveryWait() {
    final owner = _jobRecoveryOwnerListener;
    final run = _jobRecoveryRunListener;
    if (owner != null) SyncOperationAdmission.ownerChanges.removeListener(owner);
    if (run != null) SyncEngine.runStateChanges.removeListener(run);
    _jobRecoveryOwnerListener = null;
    _jobRecoveryRunListener = null;
  }

  static void _armJobRecoveryWait({
    required int generation,
    required CommunityGate expectedGate,
    required SharingStatusService expectedService,
  }) {
    if (generation != _wireGeneration ||
        !identical(gate, expectedGate) ||
        !identical(SharingScope.service, expectedService)) {
      return;
    }
    _clearJobRecoveryWait();
    void check() => unawaited(
      _runJobRecoveryWhenIdle(
        generation: generation,
        expectedGate: expectedGate,
        expectedService: expectedService,
      ),
    );
    _jobRecoveryOwnerListener = check;
    _jobRecoveryRunListener = check;
    SyncOperationAdmission.ownerChanges.addListener(check);
    SyncEngine.runStateChanges.addListener(check);
    // 등록 직후 이미 풀린 경합 창도 바로 처리한다.
    check();
  }

  static Future<void> _runJobRecoveryWhenIdle({
    required int generation,
    required CommunityGate expectedGate,
    required SharingStatusService expectedService,
  }) async {
    bool isCurrent() =>
        generation == _wireGeneration &&
        identical(gate, expectedGate) &&
        identical(SharingScope.service, expectedService);
    if (!isCurrent()) {
      _clearJobRecoveryWait();
      return;
    }
    if (SyncOperationAdmission.hasOwner || SyncEngine.isRunning) return;
    if (_jobRecoveryRunningGen == generation) return;
    _jobRecoveryRunningGen = generation;
    var rearm = false;
    try {
      _clearJobRecoveryWait();
      if (!isCurrent()) return;
      await _recoverPendingSharing?.call();
    } on AuthFenceWait catch (error) {
      if (error.code == 'sharing_job_admission_busy' &&
          (SyncOperationAdmission.hasOwner || SyncEngine.isRunning) &&
          isCurrent()) {
        // 복구 직전 또 다른 같은 엔진 동기화가 개인 입장을 잡았다.
        // 그 동기화가 끝나면 다시 확인하도록 대기를 새로 건다.
        rearm = true;
        return;
      }
      // 확인 기록은 SQLite에 남아 있다. 다음 깨우기가 다시 시도한다.
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: 'sharing_job_failed',
        error: error,
      );
    } catch (error) {
      // 확인 기록은 SQLite에 남아 있다. 다음 깨우기가 다시 시도한다.
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: 'sharing_job_failed',
        error: error,
      );
    } finally {
      if (_jobRecoveryRunningGen == generation) {
        _jobRecoveryRunningGen = null;
      }
      if (rearm && isCurrent()) {
        _armJobRecoveryWait(
          generation: generation,
          expectedGate: expectedGate,
          expectedService: expectedService,
        );
      }
    }
  }

  /// 시험 사이 정리: 남은 대기 듣기·복구 진입·게이트를 지운다.
  @visibleForTesting
  static void resetForTest() {
    _wireGeneration++;
    _clearJobRecoveryWait();
    _recoverPendingSharing = null;
    _jobRecoveryRunningGen = null;
    _wokenConfirmation = null;
    if (_pauseListener != null) {
      UploadPause.current.removeListener(_pauseListener!);
    }
    if (_lockListener != null) {
      UpdateRequirement.current.removeListener(_lockListener!);
    }
    gate = null;
  }

  /// 포그라운드에서 쓸 게이트 확인. 게이트가 없으면(백그라운드 isolate) 캐시 판정.
  static CommunityGateCheck gateCheck() {
    final g = gate;
    return g == null ? schedule.CacheGateCheck() : LiveGateCheck(g);
  }

  static void wire({
    required CommunityGate communityGate,
    required CommunityStore store,
    Object? assembledSharingStatus,
    bool deferStartupDiagnostics = false,
    Future<bool> Function()? mayQueryServer,
    Future<bool> Function()? isSharingActive,
    Future<void> Function()? recoverPendingSharing,
    ShareUploadService? shareUploadService,
    Future<ShareUploadScope?> Function()? readShareScope,
    V3WriteExecutor? jobWrite,
    V3WriteExecutor? collectorWrite,
  }) {
    // 새 조립은 앞 조립이 건 대기 듣기를 먼저 해제한다.
    final generation = ++_wireGeneration;
    _clearJobRecoveryWait();
    _jobRecoveryRunningGen = null;
    if (assembledSharingStatus != null) {
      if (assembledSharingStatus is! SharingStatusService) {
        throw ArgumentError('assembled_sharing_service_required');
      }
      SharingScope.install(assembledSharingStatus);
    }
    final service = SharingScope.service;
    if (service != null && !deferStartupDiagnostics) {
      unawaited(WorkLog.bindSharingDiagnostics(service));
    }
    final controller = CommunityUploadController.instance;
    controller.stop();
    final localWrites = SharingJobWrites(store);
    ShareUploadService? uploadJobs = shareUploadService;
    ShareUploadService jobs() {
      if (service == null) {
        throw const AuthFenceWait('sharing_status_unavailable');
      }
      if (!identical(SharingScope.service, service)) {
        throw const AuthFenceWait('sharing_scope_changed');
      }
      return uploadJobs ??= buildDefaultShareUploadService(
        store: store,
        sharing: service,
        projectNamespace: projectNamespace(
          CommunityAuthConfig.fromEnvironment.supabaseUrl,
        ),
        jobWrite: jobWrite ?? localWrites.job,
        collectorWrite: collectorWrite ?? localWrites.collector,
        scheduleExistingWake: (scope, due) async {
          controller.requestWakeAt(due);
        },
        reportFailure: (error, stack) {
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.channel,
            RuntimeDiagStage.error,
            code: 'sharing_job_failed',
            error: error,
          );
        },
      );
    }

    Future<void>? recoveringFirstJob;

    Future<void> recoverJobs() async {
      if (service == null || !await service.isSharingActive()) return;
      final uploads = jobs();
      if (readShareScope != null) {
        final scope = await readShareScope();
        if (scope == null) {
          throw const AuthFenceWait('sharing_scope_unavailable');
        }
        await ConsentCatchup(
          sharing: service,
          uploads: uploads,
        ).startOrResume(scope, reason: ShareUploadStartReason.recoverPending);
      } else if (uploads is PersistentShareUploadService) {
        final pending = recoveringFirstJob;
        if (pending != null) {
          await pending;
        } else {
          recoveringFirstJob = SharingRecovery.recoverFirstJob(
            gate: communityGate,
            store: store,
            uploads: uploads,
            current: () => identical(gate, communityGate) &&
                identical(SharingScope.service, service),
          );
          try {
            await recoveringFirstJob;
          } finally {
            recoveringFirstJob = null;
          }
        }
        await uploads.recoverDueCurrent();
      } else if (recoverPendingSharing != null) {
        await recoverPendingSharing();
      } else {
        throw const AuthFenceWait('sharing_job_recovery_unavailable');
      }
    }

    final liveGateCheck = LiveGateCheck(communityGate);
    void installPump() {
      if (service == null) {
        throw const AuthFenceWait('sharing_status_unavailable');
      }
      controller.start(
        () => buildDefaultUploader(gate: gateCheck(), sharing: service),
        sharing: service,
        writerDecision: () => liveGateCheck.writerDecision,
        buildParticipating: (cap) => buildDefaultUploader(
          gate: gateCheck(),
          sharing: service,
          participation: cap,
        ),
        prepareSharing: () => refreshManifest(store),
        activeLease: () => activeUploadLeaseInfo(store, DateTime.now()),
        recoverSharingJobs: recoverJobs,
        nextSharingJobDue: () async {
          final uploads = jobs();
          return uploads is PersistentShareUploadService
              ? uploads.nextDueCurrent()
              : null;
        },
      );
    }

    CommunityUploadHooks.prepareCollectionUploadPump = () async {
      installPump();
    };
    CommunityUploadHooks.wakeParticipatingUpload =
        controller.wakeWithParticipation;
    _recoverPendingSharing = recoverJobs;
    if (service != null) {
      AuthControlSharing.bind(
        service: service,
        mayQueryServer: service.mayQueryServer,
        isSharingActive: service.isSharingActive,
      );
      SharingStarter.install(
        starter: (scope, {required reason}) async {
          await recoveringFirstJob;
          if (!await service.isSharingActive()) {
            throw const AuthFenceWait('sharing_not_allowed');
          }
          try {
            return await ConsentCatchup(
              sharing: service,
              uploads: jobs(),
            ).startOrResume(scope, reason: reason);
          } on AuthFenceWait catch (error) {
            if (error.code == 'sharing_job_admission_busy' &&
                (SyncOperationAdmission.hasOwner || SyncEngine.isRunning)) {
              // 같은 엔진의 동기화가 개인 입장을 쥐고 있다. 화면이 닫혀 있어도
              // 그 동기화가 끝나면 확인 기록으로 작업을 다시 시작한다.
              _armJobRecoveryWait(
                generation: generation,
                expectedGate: communityGate,
                expectedService: service,
              );
            }
            rethrow;
          }
        },
        progressReader: (scope) => jobs().readProgress(scope),
      );
    } else {
      AuthControlSharing.unbind();
    }
    // Integration passes this exact service into UPLOAD constructors/factories.
    // SharingScope remains the sole holder; no upload_hooks status holder.
    gate = communityGate;
    unawaited(
      Future<void>(() async {
        try {
          if (sharingStatus == null) return;
          if (!await AuthControlSharing.mayPrepare()) return;
          final pending = await CommunityReset.pending(store);
          if (pending != null) {
            CommunityReset.resumePending(store);
            unawaited(CommunityReset.attempt(store));
          }
        } on AuthFenceWait catch (wait) {
          // A newer assembly took the sharing scope while mayQuery was in
          // flight; this stale confirmation has nothing left to do.
          if (wait.code != 'sharing_scope_changed') rethrow;
        }
      }),
    );
    CommunityUploadHooks.refreshManifestResult = () => refreshManifest(store);
    CommunityUploadHooks.rebuildGateCheck = () async {
      final state = await communityGate.sharingVerdict(
        await communityGate.refreshNow(silent: true),
      );
      return state.canEnter
          ? const ManifestResult(ManifestStatus.ok)
          : ManifestResult(
              ManifestResult.statusForCode(state.state),
              serverCode: state.state,
            );
    };
    CommunityUploadHooks.refreshServerCompleted = () async =>
        (await refreshManifest(store)).isOk;
    // Standalone writer(데모 제외)로 게이트를 통과했을 때만 불린다(ReportProvider.onGatePassed).
    CommunityUploadHooks.registerBackgroundJobs = () async {
      if (!await _mayRunSharingBusiness()) return;
      MaintenanceService.resumeForAccount();
      // 원문 보충(같은 grant만)의 앱 화면 진입. 화면 흐름과 같은 공유 판정 서비스로
      // 시작하고, start가 보관하는 진입을 '다시 시도'·앱 복귀 깨우기가 그대로 쓴다.
      // 실제 실행 여부는 run이 그 서비스의 활성 판정으로 정한다(판정 불가는 비활성으로
      // 바꾸지 않는다). 새 grant로 가는 길은 D206 전체 동기화뿐이다(D217).
      await RawBackfillRuntime.start(
        store,
        () async => (await communityGate.requireFresh()).canEnter,
        sharing: _sharingService(),
      );
      await schedule.registerBackgroundJobs();
      await _recoverPendingSharing?.call();
      // 진행 보고(4-1) ① 앱 시작·게이트 통과 뒤 1회 + 사용자 조치 알림 판단(8절).
      unawaited(BackfillProgress.report(store, start: true));
      // 업로더의 배치별 진행 문구는 동기화 로그에 싣지 않는다 — 동기화가 10건 단위로 'N/M건 전송'을 따로 적는다.
      installPump();
    };
    CommunityUploadHooks.cancelBackgroundJobs = () async {
      RawBackfillRuntime.stop();
      CommunityUploadController.instance.stop();
      await schedule.cancelBackgroundJobs();
    };
    CommunityUploadHooks.wakeUpload = (trigger) {
      unawaited(_wakeAllowedUpload(trigger));
    };
    // 재개 시각이 지났는데 중지로 남았을 때 업로더가 한 번 부르는 status 확인(D4) = 조용한 게이트 갱신.
    UploadPause.statusProbe = () async {
      await AuthControlSharing.requirePreparation();
      await communityGate.refreshNow(silent: true);
    };
    // 점검이 끝났거나(업로드 일시 중지 해제) 필수 버전 잠금이 풀리면 업로더·1회 전송을 곧바로 깨운다.
    _pauseListener ??= () {
      final paused = UploadPause.current.value != null;
      if (_wasPaused && !paused) _resume('maintenance_over');
      _wasPaused = paused;
    };
    _lockListener ??= () {
      final locked = UpdateRequirement.current.value.locked;
      if (_wasLocked && !locked) _resume('update_lock_released');
      _wasLocked = locked;
    };
    _wasPaused = UploadPause.current.value != null;
    _wasLocked = UpdateRequirement.current.value.locked;
    UploadPause.current.removeListener(_pauseListener!);
    UpdateRequirement.current.removeListener(_lockListener!);
    UploadPause.current.addListener(_pauseListener!);
    UpdateRequirement.current.addListener(_lockListener!);
    CommunityUploadHooks.uploadBeforeSync = () async {
      await _requireSharingBusiness();
      final uploader = await buildDefaultUploader(
        gate: gateCheck(),
        sharing: _sharingService(),
      );
      final run = await uploader.requestCommunityUpload('recovery');
      final status = await uploader.uploadStatus();
      return (run: run, remaining: status.pending + status.authRequired);
    };
    CommunityUploadHooks.catchUp = (reason) async {
      if (!await _mayRunSharingBusiness()) return;
      final uploader = await buildDefaultUploader(
        gate: gateCheck(),
        sharing: _sharingService(),
      );
      await schedule.catchUp(
        reason,
        store: store,
        runUpload: uploader.requestCommunityUpload,
      );
      await _recoverPendingSharing?.call();
      // 같은 grant 원문 보충을 이어 간다(앱 화면 게이트 확인으로).
      await RawBackfillRuntime.run(
        store: store,
        verify: () async => (await communityGate.requireFresh()).canEnter,
        sharing: _sharingService(),
      );
      CommunityUploadController.instance.wake('recovery');
    };
    CommunityUploadHooks.resendFineEstimate = () async {
      if (!await _mayRunSharingBusiness()) return;
      await resendFineEstimateIfNeeded(
        store: store,
        sharing: _sharingService(),
      );
    };
    CommunityUploadHooks.onContributionsDeleted = () =>
        completed.applyPendingDeletion(store: store); // 남은 표시 없음 = true
    CommunityUploadHooks.beginDeletion = () =>
        completed.beginDeletion(store: store);
    CommunityUploadHooks.cancelDeletion = (id) =>
        completed.cancelDeletion(id, store: store);
    CommunityUploadHooks.confirmDeletion = () =>
        completed.confirmDeletion(store: store);
  }

  static Future<void> startRestoredDiagnostics(SharingStatusService service) async {
    if (identical(SharingScope.service, service)) {
      await WorkLog.bindSharingDiagnostics(service);
    }
  }

  /// D213 assembly: OWNER supplies the strict independent personal snapshot.
  /// Missing assembly fails this account change only; there is no legacy route.
  static SharedScopeReader sharedScopeReaderFor(
    CommunityStore store, {
    required Future<SharedLocalEvidence> Function() readLocal,
    CommunityAuthService? auth,
    OwnershipBroker? broker,
  }) => assembleSharedScopeReader(
    store: store,
    readLocal: readLocal,
    auth: auth,
    broker: broker,
  );

  static SharingStatusService _sharingService() =>
      SharingScope.service ??
      (throw const AuthFenceWait('sharing_status_unavailable'));

  static VoidCallback? _pauseListener;
  static VoidCallback? _lockListener;
  static bool _wasPaused = false;
  static bool _wasLocked = false;

  static void _resume(String reason) {
    final g = gate;
    if (g == null || !g.isWriter) return;
    unawaited(_wakeAllowedUpload('recovery'));
    // 점검이 끝났거나 잠금이 풀리면 보관된 원문 보충 진입도 깨운다(start 전·stop 뒤면 noEntry).
    RawBackfillRuntime.wake();
  }

  static Future<void> _requireSharingBusiness() async {
    if (sharingStatus == null) {
      throw StateError('sharing_status_unavailable');
    }
    await AuthControlSharing.requireBusiness();
  }

  static Future<bool> _mayRunSharingBusiness() async {
    if (sharingStatus == null) throw StateError('sharing_status_unavailable');
    return AuthControlSharing.mayRunBusiness();
  }

  static Future<void> _wakeAllowedUpload(String trigger) async {
    if (!await _mayRunSharingBusiness()) return;
    await _recoverPendingSharing?.call();
    CommunityUploadController.instance.wake(trigger);
  }

  /// manifest 전 페이지 → server_completed 교체. 받는 동안 upload lease 를 잡아 자기 업로드로 세대가 바뀌지 않게 한다.
  /// 원인을 보존한다. 잠금을 기다리며 다른 작업을 막지 않고 실행기가 재시도한다.
  static Future<ManifestResult> refreshManifest(
    CommunityStore store, {
    CommunityIngestClient? client,
    Future<String?> Function()? token,
  }) async {
    await AuthControlSharing.requirePreparation();
    final ctx = await store.activeContext();
    final datasetKey = ctx?['dataset_key'] as String?;
    final connectionId = ctx?['connection_id'] as String?;
    final epoch = int.tryParse('${ctx?['writer_epoch']}');
    if (datasetKey == null || connectionId == null || epoch == null) {
      return const ManifestResult(ManifestStatus.noContext);
    }
    // 업로드 일시 중지(서버 점검) 중에는 manifest 도 요청하지 않는다(서버가 503 으로 끝낸다).
    if (await UploadPause.isPaused(store)) {
      return const ManifestResult(ManifestStatus.paused);
    }
    final credential = token == null
        ? await CommunityAuthService.instance.getAccessTokenResult()
        : null;
    if (credential?.status == CommunityTokenStatus.temporarilyUnavailable) {
      return const ManifestResult(ManifestStatus.network);
    }
    final access = token == null ? credential?.accessToken : await token();
    if (access == null || access.isEmpty) {
      return const ManifestResult(ManifestStatus.noToken);
    }
    final config = CommunityAuthConfig.fromEnvironment;
    final c =
        client ??
        CommunityIngestClient(
          supabaseUrl: config.supabaseUrl,
          publishableKey: config.publishableKey,
        );
    final owner = LeaseLiveness.system.mint();
    if (!await store.acquireLease('upload', owner, uploadLeaseDuration)) {
      if (client == null) c.close();
      return const ManifestResult(
        ManifestStatus.busyUploadLease, leaseStage: ManifestLeaseStage.acquire,
      );
    }
    var last = const ManifestResult(ManifestStatus.invalidResponse);
    var pagesRead = 0;
    try {
      final ok = await completed.refreshServerCompleted(
        datasetKey: datasetKey,
        writerEpoch: epoch,
        store: store,
        commitAllowed: (tx) async {
          final current = await tx.query(
            'context',
            where: 'id=1 AND state=?',
            whereArgs: ['active'],
          );
          if (current.isEmpty ||
              ![
                'connection_id',
                'writer_epoch',
                'dataset_key',
                'contributor_fingerprint',
                'consent_grant_id',
              ].every((k) => current.first[k] == ctx![k])) {
            last = last.withStatus(ManifestStatus.noContext);
            return false;
          }
          final lease = await tx.query(
            'leases',
            where: 'name=? AND owner=? AND until>?',
            whereArgs: ['upload', owner, isoUtc(DateTime.now())],
          );
          if (lease.length != 1) {
            last = last.withStatus(
              ManifestStatus.busyUploadLease, leaseStage: ManifestLeaseStage.commit,
              pagesRead: pagesRead,
            );
            return false;
          }
          return true;
        },
        fetchPage: (after, limit) async {
          if (!await store.renewLease('upload', owner, uploadLeaseDuration)) {
            last = last.withStatus(
              ManifestStatus.busyUploadLease, leaseStage: ManifestLeaseStage.renew,
              pagesRead: pagesRead,
            );
            return null;
          }
          if (!await _sameContext(store, ctx!)) {
            last = last.withStatus(ManifestStatus.noContext);
            return null;
          }
          last = await c.fetchManifestPage(
            access,
            connectionId,
            after: after,
            limit: limit,
            onMaintenance: (error) =>
                UploadPause.applyMaintenance(store, error),
          );
          final page = last.isOk ? completed.ManifestPage.fromJson(last.page!) : null;
          if (page != null) pagesRead++;
          return page;
        },
      );
      return ok
          ? last
          : last.isOk
          ? last.withStatus(ManifestStatus.invalidResponse)
          : last;
    } finally {
      if (client == null) c.close();
      await store.releaseLease('upload', owner);
    }
  }

  static Future<bool> _sameContext(
    CommunityStore store,
    Map<String, Object?> expected,
  ) async {
    final current = await store.activeContext();
    return current != null &&
        [
          'connection_id',
          'writer_epoch',
          'dataset_key',
          'contributor_fingerprint',
          'consent_grant_id',
        ].every((k) => current[k] == expected[k]);
  }
}
