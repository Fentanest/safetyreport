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

class CommunityUploadController {
  CommunityUploadController({
    DateTime Function()? now,
    Timer Function(Duration, void Function())? makeTimer,
    this.onFailure,
  }) : _now = now ?? (() => DateTime.now().toUtc()),
       _makeTimer = makeTimer ?? Timer.new;

  static CommunityUploadController instance = CommunityUploadController();

  final DateTime Function() _now;
  final Timer Function(Duration, void Function()) _makeTimer;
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
  SyncSqlParticipation? _pendingParticipation;
  Timer? _timer;
  UploadProgress? _activeProgress;
  final _stateChanges = ValueNotifier<int>(0);
  String? _pending;
  int _stopGeneration = 0;
  Future<void>? _loop;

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
  static const minCooldownDelay = Duration(seconds: 60);

  /// 다른 실행이 업로드 임대를 잡고 있을 때 다시 보는 간격.
  static const busyRetryDelay = Duration(seconds: 5);

  /// 테스트·상태 표시용: 예약된 다음 실행 시각.
  DateTime? scheduledAt;

  /// Standalone writer 로 게이트를 통과한 뒤 시작한다. Client·데모에서는 시작하지 않는다(호출자 판단).
  void start(
    Future<CommunityUploader> Function() build, {
    SharingStatusService? sharing,
    SharingServerDecision Function()? writerDecision,
    Future<ManifestResult> Function()? prepareSharing,
    Future<void> Function()? recoverSharingJobs,
    Future<DateTime?> Function()? nextSharingJobDue,
    Future<DateTime?> Function()? activeLeaseUntil,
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
    _buildParticipating = buildParticipating;
    wake('recovery');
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
    _clearTimer();
    _pending = null;
    _pastDueStreak = 0;
    _stateChanges.value++;
  }

  void wake([String trigger = 'realtime']) {
    wakeWithParticipation(trigger);
  }

  void wakeWithParticipation(
    String trigger, {
    SyncSqlParticipation? participation,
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
    }
    final active = _activeProgress;
    if (active != null) {
      RuntimeDiagnostics.uploadJoined(UploadJoin.controller, active);
      return;
    }
    final progress = UploadProgress(now: _now);
    _activeProgress = progress;
    _loop = SyncOperationAdmission.runDetached(() => _drainLoop(progress));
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
        await RuntimeDiagnostics.traceUploadRun(
          progress,
          trigger,
          () => _runAttempt(trigger),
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

  Future<void> _runAttempt(String trigger) async {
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
      final leaseReader = _activeLeaseUntil;
      if (leaseReader != null) {
        final mayQuery = sharing != null && await sharing.mayQueryServer();
        if (mayQuery) {
          // A live upload lease means another isolate (WorkManager) or another
          // pending run owns the sender. Do not spend this wake on readiness,
          // manifest or HTTP: defer briefly and let the owner continue. The
          // lease reader returns null for an expired or proven-dead owner.
          final leaseUntil = await leaseReader();
          if (leaseUntil != null && leaseUntil.isAfter(_now())) {
            RuntimeDiagnostics.uploadStall(
              UploadStallPhase.preflight,
              code: 'busy_other_run',
            );
            RuntimeDiagnostics.uploadRunResult(
              'busy_other_run',
              errorCode: 'busy_other_run',
              phase: UploadStallPhase.preflight,
            );
            if (stopGeneration == _stopGeneration &&
                _pending == null &&
                _build != null) {
              final due = _now().add(busyRetryDelay);
              _armWake(due, busyRetryDelay, 'recovery');
            }
            return;
          }
        }
      }
      final decision = await _checkReadiness();
      if (stopGeneration != _stopGeneration) return;
      if (!identical(sharing, _sharing)) {
        wake(trigger);
        return;
      }
      if (decision != SharingServerDecision.allowed) {
        final reason = sharing == null
            ? 'sharing_status_unavailable'
            : 'sharing_not_allowed';
        RuntimeDiagnostics.uploadStall(phase, code: reason);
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
          _pastDueStreak = 0;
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
        RuntimeDiagnostics.uploadStall(phase, error: error);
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
    if (stopGeneration == _stopGeneration &&
        _pending == null &&
        _build != null) {
      await step(
        UploadStep.controllerNextDue,
        () => _schedule(uploader, result, participation),
      );
    }
  }

  Future<SharingServerDecision> _checkReadiness() async {
    final sharing = _sharing;
    final status = sharing == null
        ? null
        : await RuntimeDiagnostics.uploadStep(
            UploadStep.sharingCheck,
            sharing.check,
          );
    if (status == null || !status.mayQueryServer) {
      return SharingServerDecision.denied;
    }
    final writer = _writerDecision?.call() ?? SharingServerDecision.allowed;
    if (writer == SharingServerDecision.denied) return writer;
    return status.isSharingActive ? writer : status.server;
  }

  void _reportFailure(Object error, StackTrace stack) {
    final report = onFailure;
    if (report != null) {
      report(error, stack);
    } else {
      debugPrint('normal_upload_pump_failed:${error.runtimeType}');
    }
  }

  void _clearTimer() {
    final wasScheduled = scheduledAt != null;
    _timer?.cancel();
    _timer = null;
    scheduledAt = null;
    if (wasScheduled) _stateChanges.value++;
  }

  /// Merge a durable job's due into the EXISTING single timer. A null job due
  /// never cancels a timer that may belong to ordinary saved-data delivery.
  void requestWakeAt(DateTime? due) {
    if (due == null || _build == null) return;
    if (scheduledAt != null && !due.isBefore(scheduledAt!)) return;
    final delay = due.difference(_now());
    _armWake(due, delay.isNegative ? Duration.zero : delay, 'recovery');
  }

  void _armWake(
    DateTime due,
    Duration delay,
    String trigger, {
    SyncSqlParticipation? participation,
  }) {
    _timer?.cancel();
    scheduledAt = due;
    _timer = _makeTimer(delay, () {
      _timer = null;
      scheduledAt = null;
      wakeWithParticipation(trigger, participation: participation);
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
    if (advanced) _pastDueStreak = 0;
    if (_writerDecision?.call() == SharingServerDecision.denied ||
        outcome == 'needs_auth' ||
        outcome == 'needs_consent' ||
        (outcome == 'blocked_gate' && result?.retrySharingGate != true) ||
        outcome == 'writer_superseded' ||
        outcome == 'ownership_blocked') {
      _clearTimer();
      _pastDueStreak = 0;
      return;
    }
    if (result?.retrySharingGate == true) {
      _scheduleGateRetry(participation);
      return;
    }
    // Another sender owns the upload lease. Do not run a readiness HTTP check
    // just to re-confirm that: retry briefly and let the owner finish.
    if (outcome == 'busy_other_run') {
      if (_pending == null && _build != null) {
        final now = _now();
        _armWake(now.add(busyRetryDelay), busyRetryDelay, 'recovery');
      }
      return;
    }
    var dueReadFailed = false;
    try {
      final decision = await _checkReadiness();
      if (_pending != null || _build == null) return;
      if (decision != SharingServerDecision.allowed) {
        if (decision == SharingServerDecision.unknown) {
          _scheduleGateRetry(participation);
        } else {
          _clearTimer();
          _pastDueStreak = 0;
        }
        return;
      }
    } catch (error, stack) {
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
      if (_pending == null && _build != null) _scheduleGateRetry(participation);
      return;
    }
    DateTime? due;
    if (outcome == 'cooldown' && result?.nextAttemptAt != null) {
      due = DateTime.tryParse(result!.nextAttemptAt!);
      // 쿨다운이 이미 지난 시각을 주면 곧바로 다시 돌지 않는다(지연 0 반복 금지, D4).
      final now = _now();
      if (due != null && !due.isAfter(now)) due = now.add(minCooldownDelay);
    } else if (outcome == 'more_pending') {
      due = _now().add(minRequestInterval);
    } else {
      try {
        due = await uploader?.nextDueAt();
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
      if (outcome == null || outcome == 'failed') {
        final fallback = _now().add(const Duration(seconds: 60));
        if (due == null || due.isBefore(fallback)) due = fallback;
      }
    }
    final ordinaryDue = due;
    DateTime? jobDue;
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
    if (jobDue != null && (due == null || jobDue.isBefore(due))) due = jobDue;
    if (dueReadFailed) due ??= _now();
    if (due == null || _build == null || _pending != null) return;
    final now = _now();
    final continueUpload =
        outcome == 'more_pending' ||
        (advanced && ordinaryDue != null && !ordinaryDue.isAfter(now));
    var delay = due.difference(now);
    if (continueUpload) {
      delay = minRequestInterval;
      due = now.add(delay);
      _pastDueStreak = 0;
    } else if (outcome == 'busy_other_run') {
      // explicit short re-runs (5 s / the request interval): their own bound, not a stale "due".
      _pastDueStreak = 0;
    } else if (delay <= Duration.zero) {
      // D124 (U2 S20, ~143 runs/min): the next-due time computed from state was ALREADY PAST after a run that
      // could not act on it (a receipt/retry row the lane cannot clear right now, e.g. partial / waiting). A zero
      // delay re-ran at once, forever. Back off 30 s, 60 s, ... up to 15 min while the due time keeps being past;
      // the streak resets as soon as a due time lies in the future.
      delay = _backOff();
      due = _now().add(delay);
    } else {
      _pastDueStreak = 0;
    }
    _armWake(
      due,
      delay,
      continueUpload ? 'realtime' : 'recovery',
      participation: participation,
    );
  }

  void _scheduleGateRetry(SyncSqlParticipation? participation) {
    final now = _now();
    var due = now.add(_backOff());
    final cloudDue = CloudAvailability.shared?.nextAttemptAt;
    if (cloudDue != null && cloudDue.isAfter(due)) due = cloudDue;
    _armWake(
      due,
      due.difference(now),
      'recovery',
      participation: participation,
    );
    RuntimeDiagnostics.uploadStall(
      UploadStallPhase.nextDue,
      code: 'gate_retry_scheduled',
    );
  }

  Duration _backOff() {
    if (_pastDueStreak < 6) _pastDueStreak++;
    final seconds = 30 * (1 << (_pastDueStreak - 1));
    return Duration(seconds: seconds > 900 ? 900 : seconds);
  }
}
