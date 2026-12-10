import '../manifest_result.dart';
import '../cloud_availability.dart';
import '../diagnostics/runtime_diagnostics.dart';
// 앱 isolate 의 업로드 제어기(UC-1 §2 모바일). PC `community_uploader.start_background` 의 대응.
//
// - wake(trigger): 수집 완료·앱 복귀가 부른다. 실행 중이면 "다시 실행" 표시만 남기고(가장 넓은 트리거 하나), 끝난 뒤 한 번 더 돈다
//   — 표시를 지우는 시점이 실행 시작이라 실행 중에 들어온 새 알림을 잃지 않는다.
// - 재시도 타이머: 실행이 끝날 때마다 다음 깨울 시각(가장 이른 next_retry_at·cooldown 끝)을 계산해 타이머 하나만 둔다
//   (행마다 타이머 없음). 인증·동의 등 확정 거절은 사용자 조치를 기다리고,
//   일시적으로 판정할 수 없는 게이트는 기존 점증 백오프로 다시 확인한다.
//   다른 실행이 잡고 있으면 5초, 실패면 60초 뒤, 예산을 다 쓴(more_pending) 실행은 요청 간격 뒤 곧바로 이어서.
// - 네트워크 복구는 별도 플러그인 없이 cooldown 타이머의 탐색 요청(probing)과 앱 복귀가 맡는다.
// 백그라운드 isolate(WorkManager)는 이 제어기를 쓰지 않는다 — lease 로 앱 실행과 겹치지 않는다.
import 'dart:async';
import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, debugPrint;
import '../../services/sync_operation_admission.dart';
import '../sharing/sharing_status.dart';

import 'community_uploader.dart';
import 'next_upload_schedule.dart';
import 'upload_background.dart' show ActiveUploadLease;

class CommunityUploadController {
  CommunityUploadController({
    DateTime Function()? now,
    Timer Function(Duration, void Function())? makeTimer,
    DateTime? Function()? cloudCooldownUntil,
    this.onFailure,
  }) : _now = now ?? (() => DateTime.now().toUtc()),
       _makeTimer = makeTimer ?? Timer.new,
       _cloudCooldown = cloudCooldownUntil;

  static CommunityUploadController instance = CommunityUploadController();

  final DateTime Function() _now;
  final Timer Function(Duration, void Function()) _makeTimer;
  final DateTime? Function()? _cloudCooldown;
  final void Function(Object error, StackTrace stack)? onFailure;
  Future<CommunityUploader> Function()? _build;
  Future<CommunityUploader> Function(SyncSqlParticipation?)?
  _buildParticipating;
  SharingStatusService? _sharing;
  SharingServerDecision Function()? _writerDecision;
  Future<ManifestResult> Function()? _prepareSharing;
  Future<void> Function()? _recoverSharingJobs;
  Future<DateTime?> Function()? _nextSharingJobDue;
  Future<DateTime?> Function()? _activeLeaseUntil;
  Future<ActiveUploadLease?> Function()? _activeLease;
  SyncSqlParticipation? _pendingParticipation;
  SyncSqlParticipation? _armedParticipation;
  Timer? _timer;
  UploadProgress? _activeProgress;
  final _stateChanges = ValueNotifier<int>(0);
  String? _pending;
  UploadWakeSource? _pendingWakeSource;
  int? _pendingFreezeGapMs;
  int _stopGeneration = 0;
  Future<void>? _loop;

  /// While a `busy_other_run` retry timer is armed, this holds the time it
  /// expires. New realtime/recovery wakes must join that single wait instead of
  /// cancelling it and immediately re-reading the lease (the 1.1 s storm).
  DateTime? _busyRetryUntil;

  /// Consecutive reschedules whose computed due time was already past (D124 back-off input).
  int _pastDueStreak = 0;

  /// 넓은 트리거가 이긴다: recovery·manual 은 enqueue 를 하므로 realtime 보다 우선.
  static const Map<String, int> _rank = {
    'realtime': 0,
    'recovery': 1,
    'manual': 2,
  };

  bool get isStarted => _build != null && _sharing != null;
  bool get isRunning => _activeProgress != null;
  ValueListenable<int> get stateChanges => _stateChanges;

  /// 쿨다운 결과가 이미 지난 시각을 줄 때의 지연.
  static const minCooldownDelay = defaultMinCooldownDelay;

  /// 다른 실행이 업로드 임대를 잡고 있을 때 다시 보는 간격.
  static const busyRetryDelay = defaultBusyRetryDelay;

  /// 테스트·상태 표시용: 예약된 다음 실행 시각.
  DateTime? scheduledAt;

  NextUploadSchedule? _nextSchedule;

  /// 읽기 전용: 공용 결정기가 계산한 마지막 다음 실행 일정·대기 사유.
  NextUploadSchedule? get nextSchedule => _nextSchedule;

  DateTime? _cloudCooldownUntil() =>
      (_cloudCooldown ?? () => CloudAvailability.shared?.nextAttemptAt)();

  /// Standalone writer 로 게이트를 통과한 뒤 시작한다. Client·데모에서는 시작하지 않는다(호출자 판단).
  void start(
    Future<CommunityUploader> Function() build, {
    SharingStatusService? sharing,
    SharingServerDecision Function()? writerDecision,
    Future<ManifestResult> Function()? prepareSharing,
    Future<void> Function()? recoverSharingJobs,
    Future<DateTime?> Function()? nextSharingJobDue,
    Future<DateTime?> Function()? activeLeaseUntil,
    Future<ActiveUploadLease?> Function()? activeLease,
    Future<CommunityUploader> Function(SyncSqlParticipation?)?
    buildParticipating,
  }) {
    final active = _activeProgress;
    if (active != null && !identical(_sharing, sharing)) {
      RuntimeDiagnostics.uploadRunInterrupted(active, rewired: true);
    }
    _build = build;
    _sharing = sharing;
    _writerDecision = writerDecision;
    _prepareSharing = prepareSharing;
    _recoverSharingJobs = recoverSharingJobs;
    _nextSharingJobDue = nextSharingJobDue;
    _activeLeaseUntil = activeLeaseUntil;
    _activeLease = activeLease;
    _buildParticipating = buildParticipating;
    _busyRetryUntil = null;
    wakeWithParticipation('recovery', source: UploadWakeSource.startup);
  }

  void stop() {
    _stopGeneration++;
    final active = _activeProgress;
    if (active != null) RuntimeDiagnostics.uploadRunInterrupted(active);
    _build = null;
    _sharing = null;
    _writerDecision = null;
    _prepareSharing = null;
    _recoverSharingJobs = null;
    _nextSharingJobDue = null;
    _activeLeaseUntil = null;
    _activeLease = null;
    _buildParticipating = null;
    final pendingParticipation = _pendingParticipation;
    if (pendingParticipation != null) {
      RuntimeDiagnostics.participation(
        ParticipationStage.discarded,
        permit: pendingParticipation.diagnosticSequence,
        reason: ParticipationEndReason.stopped,
      );
    }
    _pendingParticipation = null;
    final armedParticipation = _armedParticipation;
    _armedParticipation = null;
    if (armedParticipation != null) {
      RuntimeDiagnostics.participation(
        ParticipationStage.discarded,
        permit: armedParticipation.diagnosticSequence,
        reason: ParticipationEndReason.stopped,
      );
    }
    _clearTimer();
    _pending = null;
    _pendingWakeSource = null;
    _pendingFreezeGapMs = null;
    _busyRetryUntil = null;
    _pastDueStreak = 0;
    _stateChanges.value++;
  }

  void wake([String trigger = 'realtime']) {
    wakeWithParticipation(trigger);
  }

  void wakeWithParticipation(
    String trigger, {
    SyncSqlParticipation? participation,
    UploadWakeSource? source,
    int? freezeGapMs,
  }) {
    if (_build == null) {
      if (participation != null) {
        RuntimeDiagnostics.participation(
          ParticipationStage.discarded,
          permit: participation.diagnosticSequence,
          reason: ParticipationEndReason.notStarted,
        );
      }
      return;
    }
    if (participation != null) {
      if (participation.isLive) {
        final previous = _pendingParticipation;
        if (previous != null &&
            previous.diagnosticSequence != participation.diagnosticSequence) {
          RuntimeDiagnostics.participation(
            ParticipationStage.discarded,
            permit: previous.diagnosticSequence,
            reason: ParticipationEndReason.replaced,
          );
        }
        RuntimeDiagnostics.participation(
          ParticipationStage.handed,
          permit: participation.diagnosticSequence,
        );
        _pendingParticipation = participation;
      } else {
        RuntimeDiagnostics.participation(
          ParticipationStage.ended,
          permit: participation.diagnosticSequence,
          reason: ParticipationEndReason.ownerEnded,
        );
      }
    }
    final current = _pending;
    if (current == null || (_rank[trigger] ?? 0) > (_rank[current] ?? 0)) {
      _pending = trigger;
      _pendingWakeSource =
          source ??
          (participation != null
              ? UploadWakeSource.collection
              : (trigger == 'manual'
                    ? UploadWakeSource.manual
                    : UploadWakeSource.other));
      _pendingFreezeGapMs = freezeGapMs;
    } else if (freezeGapMs != null && _pendingFreezeGapMs == null) {
      // A same-rank wake does not replace the trigger, but the first observed
      // freeze gap still describes the wait that is about to run.
      _pendingFreezeGapMs = freezeGapMs;
    }
    final active = _activeProgress;
    if (active != null) {
      RuntimeDiagnostics.uploadJoined(UploadJoin.controller, active);
      return;
    }
    // A live busy_other_run wait owns the next wake. A realtime/recovery request
    // must not cancel that timer and start another lease read loop; it joins the
    // one wait (keeping the newest live permit). A manual press stays immediate.
    if (trigger != 'manual' && _busyRetryActive) {
      _holdForBusyRetry();
      return;
    }
    final progress = UploadProgress(now: _now);
    _activeProgress = progress;
    _loop = SyncOperationAdmission.runDetached(() => _drainLoop(progress));
  }

  bool get _busyRetryActive {
    final until = _busyRetryUntil;
    // At the due instant the timer itself will run; a wake must not race it.
    return until != null && scheduledAt != null && !_now().isAfter(until);
  }

  /// Move the just-handed permit onto the armed busy timer and keep it there.
  /// The single timer is never cancelled here, so the next lease check happens
  /// when the busy window expires, not on every saved report.
  void _holdForBusyRetry() {
    final pending = _pendingParticipation;
    if (pending == null) return;
    _pendingParticipation = null;
    final armed = _armedParticipation;
    if (armed == null ||
        armed.diagnosticSequence == pending.diagnosticSequence) {
      _armedParticipation = armed ?? pending;
    } else {
      if (armed.isLive) {
        RuntimeDiagnostics.participation(
          ParticipationStage.discarded,
          permit: armed.diagnosticSequence,
          reason: ParticipationEndReason.replaced,
        );
      } else {
        RuntimeDiagnostics.participation(
          ParticipationStage.ended,
          permit: armed.diagnosticSequence,
          reason: ParticipationEndReason.ownerEnded,
        );
      }
      _armedParticipation = pending;
    }
  }

  /// 테스트용: 진행 중 루프가 끝날 때까지 기다린다.
  Future<void> idle() async {
    while (_loop != null) {
      final loop = _loop;
      await loop;
      if (identical(loop, _loop)) break;
    }
  }

  Future<void> _drainLoop(UploadProgress progress) async {
    try {
      _stateChanges.value++;
      while (_pending != null && _build != null) {
        _activeProgress = progress;
        _clearTimer();
        final trigger = _pending;
        if (trigger == null || _build == null) return;
        _pending = null; // 실행 중 새 wake는 다음 반복이 처리한다.
        final wakeSource = _pendingWakeSource;
        final freezeGapMs = _pendingFreezeGapMs;
        _pendingWakeSource = null;
        _pendingFreezeGapMs = null;
        await RuntimeDiagnostics.traceUploadRun(
          progress,
          trigger,
          () => _runAttempt(
            trigger,
            wakeSource: wakeSource,
            freezeGapMs: freezeGapMs,
          ),
        );
        if (_pending != null && _build != null) {
          progress = UploadProgress(now: _now);
        }
      }
    } finally {
      _activeProgress = null;
      _stateChanges.value++;
    }
  }

  Future<void> _runAttempt(
    String trigger, {
    UploadWakeSource? wakeSource,
    int? freezeGapMs,
  }) async {
    final step = RuntimeDiagnostics.uploadStep;
    UploadRunResult? result;
    CommunityUploader? uploader;
    SyncSqlParticipation? participation;
    UploadStallPhase? phase = UploadStallPhase.sharingActive;
    final stopGeneration = _stopGeneration;
    try {
      // Capture the sharing service before the lease read: a rewire during the
      // await must still be visible to the identity checks below.
      final sharing = _sharing;
      // Only a selected, server-queryable sharing scope may touch the store or
      // the gate. In particular, an unselected wire/wake must stay I/O-free:
      // read the local selection first, and skip the lease/store probe when it
      // is false. The normal readiness path then returns denied before any
      // schedule/gate decision, as it did before this lease check existed.
      // When no lease reader is wired (unit tests/older callers), keep the
      // original synchronous path with no extra await.
      final leaseReader = _activeLease;
      final untilReader = _activeLeaseUntil;
      if (leaseReader != null || untilReader != null) {
        final mayQuery = sharing != null && await sharing.mayQueryServer();
        if (mayQuery) {
          // A live upload lease means another isolate (WorkManager) or another
          // pending run owns the sender. Do not spend this wake on readiness,
          // manifest or HTTP: defer briefly and let the owner continue. The
          // lease reader returns null for an expired or proven-dead owner.
          final lease = leaseReader != null
              ? await leaseReader()
              : await _leaseUntilAsInfo(untilReader!);
          if (lease != null && lease.until.isAfter(_now())) {
            RuntimeDiagnostics.uploadStall(
              UploadStallPhase.preflight,
              code: 'busy_other_run',
              leaseRemainingMs: _nonNegativeMs(lease.until.difference(_now())),
              leaseScope: lease.scope,
              wakeSource: wakeSource,
              freezeGapMs: freezeGapMs,
            );
            RuntimeDiagnostics.uploadRunResult(
              'busy_other_run',
              errorCode: 'busy_other_run',
              phase: UploadStallPhase.preflight,
            );
            if (stopGeneration == _stopGeneration &&
                _pending == null &&
                _build != null) {
              // Keep a permit that this attempt was handed: it waits on the
              // same busy timer instead of dropping to independent admission.
              final held = _pendingParticipation;
              _pendingParticipation = null;
              final schedule = decideNextUploadSchedule(
                now: _now(),
                outcome: 'busy_other_run',
                cloudCooldownUntil: _cloudCooldownUntil(),
                pastDueStreak: _pastDueStreak,
                minCooldownDelay: minCooldownDelay,
                busyRetryDelay: busyRetryDelay,
                minRequestInterval: minRequestInterval,
              );
              _applySchedule(schedule, participation: held);
            }
            return;
          }
        }
      }
      final readiness = await _readiness();
      final decision = readiness.decision;
      if (stopGeneration != _stopGeneration) return;
      if (!identical(sharing, _sharing)) {
        wake(trigger);
        return;
      }
      if (decision != SharingServerDecision.allowed) {
        if (sharing == null) {
          // The app-isolate pump was started without the assembled service.
          // That is a wiring defect (the pump is installed only after the
          // service exists), not the foreground start's expected initial wait.
          RuntimeDiagnostics.uploadStall(
            phase,
            code: 'upload_sharing_unbound',
            wakeSource: wakeSource,
            freezeGapMs: freezeGapMs,
          );
        } else if (!readiness.mayQuery) {
          // Confirmed "sharing not selected": a local choice, no server read
          // or retry of its own. Observation, not an error.
          RuntimeDiagnostics.uploadGateWait(
            phase,
            code: 'sharing_not_allowed',
            wakeSource: wakeSource,
            freezeGapMs: freezeGapMs,
          );
        } else {
          RuntimeDiagnostics.uploadStall(
            phase,
            code: 'sharing_not_allowed',
            wakeSource: wakeSource,
            freezeGapMs: freezeGapMs,
          );
        }
        final reason = sharing == null
            ? 'upload_sharing_unbound'
            : 'sharing_not_allowed';
        RuntimeDiagnostics.uploadRunResult(
          'blocked_gate',
          errorCode: reason,
          retrySharingGate: decision == SharingServerDecision.unknown,
        );
        if (decision == SharingServerDecision.unknown) {
          if (_pending == null && _build != null) {
            _scheduleGateRetry(_pendingParticipation);
            RuntimeDiagnostics.uploadRunResult(
              'gate_retry_scheduled',
              phase: UploadStallPhase.sharingActive,
            );
            _pendingParticipation = null;
          }
        } else {
          final dropped = _pendingParticipation;
          if (dropped != null) {
            RuntimeDiagnostics.participation(
              ParticipationStage.discarded,
              permit: dropped.diagnosticSequence,
              reason: ParticipationEndReason.gateDenied,
            );
          }
          _pendingParticipation = null;
          _pending = null;
          _applySchedule(
            decideNextUploadSchedule(
              now: _now(),
              readinessDecision: SharingServerDecision.denied,
              pastDueStreak: _pastDueStreak,
            ),
          );
        }
        return;
      }
      if (_build == null) {
        return; // stop/rewire may have happened during permission wait
      }
      phase = UploadStallPhase.preflight;
      final queuedParticipation = _pendingParticipation;
      _pendingParticipation = null;
      // A queued wake can outlive the collector that issued its permit.
      // Re-enter through normal admission when that permit has ended.
      if (queuedParticipation?.isLive == true) {
        RuntimeDiagnostics.participation(
          ParticipationStage.consumed,
          permit: queuedParticipation!.diagnosticSequence,
        );
        participation = queuedParticipation;
      } else if (queuedParticipation != null) {
        RuntimeDiagnostics.participation(
          ParticipationStage.ended,
          permit: queuedParticipation.diagnosticSequence,
          reason: ParticipationEndReason.ownerEnded,
        );
      }
      // Explicitly bound attempts do not silently adopt another owner.
      // CONTROL rejects a permit that seals after this point.
      final buildParticipating = _buildParticipating;
      if (participation != null && buildParticipating == null) {
        throw StateError('participating_uploader_factory_required');
      }
      final built = await step<CommunityUploader>(
        UploadStep.controllerBuild,
        buildParticipating == null
            ? _build!
            : () => buildParticipating(participation),
      );
      uploader = built;
      if (stopGeneration != _stopGeneration) return;
      phase = UploadStallPhase.jobRecovery;
      final recover = _recoverSharingJobs;
      if (recover != null) {
        // Must return without awaiting Government collection.
        await step(UploadStep.controllerRecovery, recover);
      }
      if (stopGeneration != _stopGeneration) return;
      phase = UploadStallPhase.manifest;
      final prepare = _prepareSharing;
      if (prepare != null) {
        final prepared = await step(UploadStep.controllerManifest, prepare);
        if (!prepared.isOk) {
          final leaseStage = prepared.leaseStage;
          RuntimeDiagnostics.uploadStall(
            phase,
            code: prepared.jobError,
            manifestLeaseStage: leaseStage?.name,
            manifestPagesRead: leaseStage == null ? null : prepared.pagesRead,
            wakeSource: wakeSource,
            freezeGapMs: freezeGapMs,
          );
          // A busy upload lease means another sender already owns the work.
          // That is contention, not a cooldown: retry in busyRetryDelay, not
          // after the 60 s cooldown. All other retryable manifest failures keep
          // their existing cooldown.
          final busyLease = prepared.status == ManifestStatus.busyUploadLease;
          result = UploadRunResult(
            runId: '',
            result: busyLease
                ? 'busy_other_run'
                : (prepared.retryable ? 'cooldown' : 'blocked_gate'),
            errorCode: prepared.jobError,
            runIdKeyed: false,
            nextAttemptAt: prepared.retryable && !busyLease
                ? _now().add(minCooldownDelay).toIso8601String()
                : null,
          );
        }
      }
      if (stopGeneration != _stopGeneration) return;
      if (_build == null) return;
      if (result == null) {
        phase = null; // CommunityUploader records its own admission failures.
        result = await step(
          UploadStep.controllerUpload,
          () => sharing?.uploadFreshness == null
              ? built.requestCommunityUpload(trigger)
              : built.drainFreshUpload(
                  trigger,
                  canContinue: () =>
                      stopGeneration == _stopGeneration &&
                      identical(sharing, _sharing) &&
                      _pending == null,
                ),
        );
      }
    } catch (error, stack) {
      if (phase != null) {
        RuntimeDiagnostics.uploadStall(
          phase,
          error: error,
          wakeSource: wakeSource,
          freezeGapMs: freezeGapMs,
        );
        RuntimeDiagnostics.failureLocation(
          RuntimeDiagFailureStage.uploadPreflight,
          error,
          stack,
        );
      }
      _reportFailure(error, stack);
      if (error is SyncAdmissionDenied &&
          error.reason == SyncAdmissionReason.ownershipBlocked) {
        result = const UploadRunResult(
          runId: '',
          result: 'ownership_blocked',
          runIdKeyed: false,
        );
      } else {
        RuntimeDiagnostics.uploadRunException(error, stack, phase: phase);
      }
    }
    result?.recordDiagnostic();
    if (stopGeneration == _stopGeneration && _build != null) {
      if (_pending != null) {
        // A different wake arrived while this attempt ran. If this attempt used
        // a live collector permit, keep it for the next iteration instead of
        // dropping to an independent admission. A refusal ending the run never
        // carries a permit forward.
        if (participation != null &&
            participation.isLive &&
            _pendingParticipation == null &&
            !_rejectsRun(result)) {
          _pendingParticipation = participation;
        }
      } else {
        await step(
          UploadStep.controllerNextDue,
          () => _schedule(uploader, result, participation),
        );
      }
    }
  }

  /// Outcomes that end this run without a retry. Shared by the scheduler and
  /// the in-run permit carry so both reject the same set.
  bool _rejectsRun(UploadRunResult? result) => isDefiniteStopOutcome(
    outcome: result?.result,
    retrySharingGate: result?.retrySharingGate == true,
    writerDecision: _writerDecision?.call(),
  );

  Future<({SharingServerDecision decision, bool mayQuery})> _readiness() async {
    final sharing = _sharing;
    if (sharing == null) {
      return (decision: SharingServerDecision.denied, mayQuery: false);
    }
    final status = await RuntimeDiagnostics.uploadStep(
      UploadStep.sharingCheck,
      sharing.check,
    );
    if (!status.mayQueryServer) {
      return (decision: SharingServerDecision.denied, mayQuery: false);
    }
    final writer = _writerDecision?.call() ?? SharingServerDecision.allowed;
    if (writer == SharingServerDecision.denied) {
      return (decision: writer, mayQuery: true);
    }
    return (
      decision: status.isSharingActive ? writer : status.server,
      mayQuery: true,
    );
  }

  Future<SharingServerDecision> _checkReadiness() async =>
      (await _readiness()).decision;

  void _reportFailure(Object error, StackTrace stack) {
    final report = onFailure;
    if (report != null) {
      report(error, stack);
    } else {
      debugPrint('normal_upload_pump_failed:${error.runtimeType}');
    }
  }

  /// Cancel the single timer. A permit that was waiting on it is not lost:
  /// by default a live permit becomes the next attempt's queued participation
  /// (or is discarded as replaced when a newer permit is already queued). A
  /// run-ending rejection passes [discardReason] so the permit is dropped
  /// instead of being carried into work the gate refused.
  void _clearTimer({
    ParticipationEndReason? discardReason,
    NextUploadSchedule? nextSchedule,
  }) {
    final armed = _armedParticipation;
    _armedParticipation = null;
    _busyRetryUntil = null;
    final wasScheduled = scheduledAt != null;
    _timer?.cancel();
    _timer = null;
    scheduledAt = null;
    _nextSchedule = nextSchedule;
    if (wasScheduled) _stateChanges.value++;
    if (armed == null) return;
    if (!armed.isLive) {
      RuntimeDiagnostics.participation(
        ParticipationStage.ended,
        permit: armed.diagnosticSequence,
        reason: ParticipationEndReason.ownerEnded,
      );
      return;
    }
    if (discardReason != null) {
      RuntimeDiagnostics.participation(
        ParticipationStage.discarded,
        permit: armed.diagnosticSequence,
        reason: discardReason,
      );
      return;
    }
    final pending = _pendingParticipation;
    if (pending != null) {
      if (pending.diagnosticSequence != armed.diagnosticSequence) {
        RuntimeDiagnostics.participation(
          ParticipationStage.discarded,
          permit: armed.diagnosticSequence,
          reason: ParticipationEndReason.replaced,
        );
      }
      return;
    }
    _pendingParticipation = armed;
  }

  /// Merge a durable job's due into the EXISTING single timer. A null job due
  /// never cancels a timer that may belong to ordinary saved-data delivery.
  void requestWakeAt(DateTime? due) {
    if (due == null || _build == null) return;
    final merged = mergeEarlyWake(
      now: _now(),
      requestedDue: due,
      currentScheduledAt: scheduledAt,
      cloudCooldownUntil: _cloudCooldownUntil(),
      pastDueStreak: _pastDueStreak,
    );
    if (merged == null) return;
    _applySchedule(merged);
  }

  void _applySchedule(
    NextUploadSchedule schedule, {
    SyncSqlParticipation? participation,
  }) {
    _pastDueStreak = schedule.nextPastDueStreak;
    if (schedule.discardPermit) {
      _clearTimer(
        discardReason: ParticipationEndReason.gateDenied,
        nextSchedule: schedule,
      );
      return;
    }
    if (!schedule.hasWake) {
      if (schedule.reason == NextUploadWaitReason.cooldown) {
        _clearTimer(nextSchedule: schedule);
      } else if (scheduledAt == null) {
        _nextSchedule = schedule;
      }
      return;
    }
    _armWake(
      schedule.due!,
      schedule.delay!,
      schedule.trigger!,
      schedule: schedule,
      participation: participation,
      busyRetry: schedule.busyRetry,
    );
  }

  void _armWake(
    DateTime due,
    Duration delay,
    String trigger, {
    NextUploadSchedule? schedule,
    SyncSqlParticipation? participation,
    bool busyRetry = false,
  }) {
    final previous = _armedParticipation;
    _timer?.cancel();
    // A timer can only hold one permit. When this arm has no permit of its own
    // (requestWakeAt moving the due earlier) a live previous permit stays with
    // the new timer. When this arm brings a different permit, the previous one
    // is dropped here and never queued alongside the new one.
    var armed = participation;
    if (previous != null &&
        previous.diagnosticSequence != participation?.diagnosticSequence) {
      if (!previous.isLive) {
        RuntimeDiagnostics.participation(
          ParticipationStage.ended,
          permit: previous.diagnosticSequence,
          reason: ParticipationEndReason.ownerEnded,
        );
      } else if (participation == null) {
        armed = previous;
      } else {
        RuntimeDiagnostics.participation(
          ParticipationStage.discarded,
          permit: previous.diagnosticSequence,
          reason: ParticipationEndReason.replaced,
        );
      }
    }
    _armedParticipation = armed;
    scheduledAt = due;
    _nextSchedule = schedule;
    _busyRetryUntil = busyRetry ? due : null;
    _timer = _makeTimer(delay, () {
      // A later realtime wake may have replaced the permit while this busy
      // timer waited; fire with the newest one, never a stale capture.
      final fired = _armedParticipation ?? armed;
      _timer = null;
      scheduledAt = null;
      _nextSchedule = null;
      _armedParticipation = null;
      _busyRetryUntil = null;
      final gap = _now().difference(due).inMilliseconds;
      wakeWithParticipation(
        trigger,
        participation: fired,
        source: UploadWakeSource.timer,
        freezeGapMs: gap < 0 ? 0 : gap,
      );
      _stateChanges.value++;
    });
    _stateChanges.value++;
  }

  Future<void> _schedule(
    CommunityUploader? uploader,
    UploadRunResult? result,
    SyncSqlParticipation? participation,
  ) async {
    final outcome = result?.result;
    // A V3 selection window may finish with more ordinary work already due.
    // Only repeated attempts without storage progress need D124 back-off.
    final advanced = result?.madeV3Progress == true;
    final writerDecision = _writerDecision?.call();
    if (isDefiniteStopOutcome(
          outcome: outcome,
          retrySharingGate: result?.retrySharingGate == true,
          writerDecision: writerDecision,
        ) ||
        result?.retrySharingGate == true ||
        outcome == 'busy_other_run') {
      if (outcome == 'busy_other_run' && (_pending != null || _build == null)) {
        return;
      }
      final schedule = decideNextUploadSchedule(
        now: _now(),
        outcome: outcome,
        errorCode: result?.errorCode,
        resultNextAttemptAt: result?.nextAttemptAt,
        retrySharingGate: result?.retrySharingGate == true,
        madeV3Progress: advanced,
        writerDecision: writerDecision,
        cloudCooldownUntil: _cloudCooldownUntil(),
        pastDueStreak: _pastDueStreak,
        minCooldownDelay: minCooldownDelay,
        busyRetryDelay: busyRetryDelay,
        minRequestInterval: minRequestInterval,
      );
      _applySchedule(schedule, participation: participation);
      if (schedule.reason == NextUploadWaitReason.gateRetry) {
        RuntimeDiagnostics.uploadStall(
          UploadStallPhase.nextDue,
          code: 'gate_retry_scheduled',
        );
      }
      return;
    }

    SharingServerDecision? readinessDecision;
    var readinessCheckFailed = false;
    try {
      readinessDecision = await _checkReadiness();
      if (_pending != null || _build == null) return;
    } catch (error, stack) {
      readinessCheckFailed = true;
      RuntimeDiagnostics.uploadRunException(
        error,
        stack,
        phase: UploadStallPhase.sharingActive,
      );
      RuntimeDiagnostics.uploadStall(
        UploadStallPhase.sharingActive,
        error: error,
      );
      _reportFailure(error, stack);
      if (_pending != null || _build == null) return;
    }
    if (readinessCheckFailed ||
        readinessDecision != SharingServerDecision.allowed) {
      final schedule = decideNextUploadSchedule(
        now: _now(),
        outcome: outcome,
        errorCode: result?.errorCode,
        resultNextAttemptAt: result?.nextAttemptAt,
        retrySharingGate: result?.retrySharingGate == true,
        madeV3Progress: advanced,
        writerDecision: writerDecision,
        readinessDecision: readinessDecision,
        readinessCheckFailed: readinessCheckFailed,
        cloudCooldownUntil: _cloudCooldownUntil(),
        pastDueStreak: _pastDueStreak,
        minCooldownDelay: minCooldownDelay,
        busyRetryDelay: busyRetryDelay,
        minRequestInterval: minRequestInterval,
      );
      _applySchedule(schedule, participation: participation);
      if (schedule.reason == NextUploadWaitReason.gateRetry) {
        RuntimeDiagnostics.uploadStall(
          UploadStallPhase.nextDue,
          code: 'gate_retry_scheduled',
        );
      }
      return;
    }

    var dueReadFailed = false;
    DateTime? ordinaryDue;
    DateTime? jobDue;
    final shouldReadOrdinaryDue =
        outcome != 'more_pending' &&
        (outcome != 'cooldown' ||
            (result?.nextAttemptAt == null &&
                result?.errorCode != 'maintenance' &&
                result?.errorCode != 'fresh_status_required'));
    if (shouldReadOrdinaryDue) {
      try {
        ordinaryDue = await uploader?.nextDueAt();
      } catch (error, stack) {
        dueReadFailed = true;
        RuntimeDiagnostics.uploadRunException(
          error,
          stack,
          phase: UploadStallPhase.nextDue,
        );
        RuntimeDiagnostics.uploadStall(
          UploadStallPhase.nextDue,
          code: 'upload_due_read_failed',
          error: error,
        );
        _reportFailure(error, stack);
      }
    }
    if (outcome != 'cooldown') {
      try {
        jobDue = await _nextSharingJobDue?.call();
      } catch (error, stack) {
        dueReadFailed = true;
        RuntimeDiagnostics.uploadRunException(
          error,
          stack,
          phase: UploadStallPhase.jobRecovery,
        );
        RuntimeDiagnostics.uploadStall(
          UploadStallPhase.jobRecovery,
          error: error,
        );
        _reportFailure(error, stack);
      }
    }
    if (_build == null || _pending != null) return;
    final schedule = decideNextUploadSchedule(
      now: _now(),
      outcome: outcome,
      errorCode: result?.errorCode,
      resultNextAttemptAt: result?.nextAttemptAt,
      retrySharingGate: result?.retrySharingGate == true,
      madeV3Progress: advanced,
      writerDecision: writerDecision,
      readinessDecision: readinessDecision,
      ordinaryDue: ordinaryDue,
      jobDue: jobDue,
      dueReadFailed: dueReadFailed,
      cloudCooldownUntil: _cloudCooldownUntil(),
      pastDueStreak: _pastDueStreak,
      minCooldownDelay: minCooldownDelay,
      busyRetryDelay: busyRetryDelay,
      minRequestInterval: minRequestInterval,
    );
    _applySchedule(schedule, participation: participation);
  }

  void _scheduleGateRetry(SyncSqlParticipation? participation) {
    final schedule = decideNextUploadSchedule(
      now: _now(),
      readinessDecision: SharingServerDecision.unknown,
      cloudCooldownUntil: _cloudCooldownUntil(),
      pastDueStreak: _pastDueStreak,
      minCooldownDelay: minCooldownDelay,
      busyRetryDelay: busyRetryDelay,
      minRequestInterval: minRequestInterval,
    );
    _applySchedule(schedule, participation: participation);
    RuntimeDiagnostics.uploadStall(
      UploadStallPhase.nextDue,
      code: 'gate_retry_scheduled',
    );
  }

  /// Older callers wire only `activeLeaseUntil`; keep its scope unknown rather
  /// than inventing an owner classification.
  Future<ActiveUploadLease?> _leaseUntilAsInfo(
    Future<DateTime?> Function() read,
  ) async {
    final until = await read();
    if (until == null) return null;
    return ActiveUploadLease(
      until: until,
      scope: UploadLeaseScope.unknown,
    );
  }

  int _nonNegativeMs(Duration duration) {
    final ms = duration.inMilliseconds;
    return ms < 0 ? 0 : ms;
  }
}
