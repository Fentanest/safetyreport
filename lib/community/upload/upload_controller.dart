import '../manifest_result.dart';
import '../diagnostics/runtime_diagnostics.dart';
// 앱 isolate 의 업로드 제어기(UC-1 §2 모바일). PC `community_uploader.start_background` 의 대응.
//
// - wake(trigger): 수집 완료·앱 복귀가 부른다. 실행 중이면 "다시 실행" 표시만 남기고(가장 넓은 트리거 하나), 끝난 뒤 한 번 더 돈다
//   — 표시를 지우는 시점이 실행 시작이라 실행 중에 들어온 새 알림을 잃지 않는다.
// - 재시도 타이머: 실행이 끝날 때마다 다음 깨울 시각(가장 이른 next_retry_at·cooldown 끝)을 계산해 타이머 하나만 둔다
//   (행마다 타이머 없음). 인증·동의·게이트 대기는 시각으로 깨우지 않는다(게이트가 다시 통과하면 catchUp·resume 이 깨운다).
//   다른 실행이 잡고 있으면 5초, 실패면 60초 뒤, 예산을 다 쓴(more_pending) 실행은 요청 간격 뒤 곧바로 이어서.
// - 네트워크 복구는 별도 플러그인 없이 cooldown 타이머의 탐색 요청(probing)과 앱 복귀가 맡는다.
// 백그라운드 isolate(WorkManager)는 이 제어기를 쓰지 않는다 — lease 로 앱 실행과 겹치지 않는다.
import 'dart:async';
import 'package:flutter/foundation.dart' show debugPrint;
import '../../services/sync_operation_admission.dart';
import '../sharing/sharing_status.dart';

import 'community_uploader.dart';

class CommunityUploadController {
  CommunityUploadController({DateTime Function()? now, this.onFailure})
    : _now = now ?? (() => DateTime.now().toUtc());

  static CommunityUploadController instance = CommunityUploadController();

  final DateTime Function() _now;
  final void Function(Object error, StackTrace stack)? onFailure;
  Future<CommunityUploader> Function()? _build;
  Future<CommunityUploader> Function(SyncSqlParticipation?)?
  _buildParticipating;
  SharingStatusService? _sharing;
  Future<ManifestResult> Function()? _prepareSharing;
  Future<void> Function()? _recoverSharingJobs;
  Future<DateTime?> Function()? _nextSharingJobDue;
  SyncSqlParticipation? _pendingParticipation;
  Timer? _timer;
  bool _running = false;
  String? _pending;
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

  /// 쿨다운 결과가 이미 지난 시각을 줄 때의 지연.
  static const minCooldownDelay = Duration(seconds: 60);

  /// 테스트·상태 표시용: 예약된 다음 실행 시각.
  DateTime? scheduledAt;

  /// Standalone writer 로 게이트를 통과한 뒤 시작한다. Client·데모에서는 시작하지 않는다(호출자 판단).
  void start(
    Future<CommunityUploader> Function() build, {
    SharingStatusService? sharing,
    Future<ManifestResult> Function()? prepareSharing,
    Future<void> Function()? recoverSharingJobs,
    Future<DateTime?> Function()? nextSharingJobDue,
    Future<CommunityUploader> Function(SyncSqlParticipation?)?
    buildParticipating,
  }) {
    _build = build;
    _sharing = sharing;
    _prepareSharing = prepareSharing;
    _recoverSharingJobs = recoverSharingJobs;
    _nextSharingJobDue = nextSharingJobDue;
    _buildParticipating = buildParticipating;
    wake('recovery');
  }

  void stop() {
    _build = null;
    _sharing = null;
    _prepareSharing = null;
    _recoverSharingJobs = null;
    _nextSharingJobDue = null;
    _buildParticipating = null;
    _pendingParticipation = null;
    _timer?.cancel();
    _timer = null;
    scheduledAt = null;
    _pending = null;
  }

  void wake([String trigger = 'realtime']) {
    wakeWithParticipation(trigger);
  }

  void wakeWithParticipation(
    String trigger, {
    SyncSqlParticipation? participation,
  }) {
    if (_build == null) return;
    if (participation != null && participation.isLive) {
      _pendingParticipation = participation;
    }
    final current = _pending;
    if (current == null || (_rank[trigger] ?? 0) > (_rank[current] ?? 0)) {
      _pending = trigger;
    }
    if (_running) return;
    _loop = SyncOperationAdmission.runDetached(_drainLoop);
  }

  /// 테스트용: 진행 중 루프가 끝날 때까지 기다린다.
  Future<void> idle() async {
    while (_loop != null) {
      final loop = _loop;
      await loop;
      if (identical(loop, _loop)) break;
    }
  }

  Future<void> _drainLoop() async {
    _running = true;
    _timer?.cancel();
    _timer = null;
    scheduledAt = null;
    UploadRunResult? result;
    CommunityUploader? uploader;
    try {
      while (_pending != null && _build != null) {
        final trigger = _pending!;
        _pending = null; // 실행 시작 때 지운다 — 실행 중 새 wake 는 다음 반복이 처리
        UploadStallPhase? phase = UploadStallPhase.sharingActive;
        try {
          final sharing = _sharing;
          if (sharing == null || !await sharing.isSharingActive()) {
            RuntimeDiagnostics.uploadStall(
              phase,
              code: sharing == null
                  ? 'sharing_status_unavailable'
                  : 'sharing_not_allowed',
            );
            _pending = null;
            _pendingParticipation = null;
            return;
          }
          if (_build == null) {
            return; // stop/rewire may have happened during permission wait
          }
          phase = UploadStallPhase.preflight;
          final participation = _pendingParticipation;
          _pendingParticipation = null;
          // Explicitly bound attempts do not silently adopt another owner.
          // CONTROL rejects a permit that seals after this point.
          final buildParticipating = _buildParticipating;
          if (participation != null && buildParticipating == null) {
            throw StateError('participating_uploader_factory_required');
          }
          uploader = buildParticipating == null
              ? await _build!()
              : await buildParticipating(participation);
          phase = UploadStallPhase.jobRecovery;
          await _recoverSharingJobs
              ?.call(); // must return without awaiting Government collection
          phase = UploadStallPhase.manifest;
          final prepare = _prepareSharing;
          if (prepare != null) {
            final prepared = await prepare();
            if (!prepared.isOk) {
              final leaseStage = prepared.leaseStage;
              RuntimeDiagnostics.uploadStall(
                phase,
                code: prepared.jobError,
                manifestLeaseStage: leaseStage?.name,
                manifestPagesRead: leaseStage == null ? null : prepared.pagesRead,
              );
              result = UploadRunResult(
                runId: '',
                result: prepared.retryable ? 'cooldown' : 'blocked_gate',
                errorCode: prepared.jobError,
                runIdKeyed: false,
                nextAttemptAt: prepared.retryable
                    ? _now().add(minCooldownDelay).toIso8601String()
                    : null,
              );
              _pending = null;
              break;
            }
          }
          if (_build == null) return;
          phase = null; // CommunityUploader records its own admission failures.
          result = await uploader.requestCommunityUpload(trigger);
        } catch (error, stack) {
          if (phase != null) RuntimeDiagnostics.uploadStall(phase, error: error);
          final report = onFailure;
          if (report != null) {
            report(error, stack);
          } else {
            debugPrint('normal_upload_pump_failed:${error.runtimeType}');
          }
          result = null;
        }
      }
    } finally {
      _running = false;
    }
    if (_build == null || uploader == null) return;
    await _schedule(uploader, result);
  }

  /// Merge a durable job's due into the EXISTING single timer. A null job due
  /// never cancels a timer that may belong to ordinary saved-data delivery.
  void requestWakeAt(DateTime? due) {
    if (due == null || _build == null) return;
    if (scheduledAt != null && !due.isBefore(scheduledAt!)) return;
    _timer?.cancel();
    final delay = due.difference(_now());
    scheduledAt = due;
    _timer = Timer(delay.isNegative ? Duration.zero : delay, () {
      _timer = null;
      scheduledAt = null;
      wake('recovery');
    });
  }

  Future<void> _schedule(
    CommunityUploader uploader,
    UploadRunResult? result,
  ) async {
    final sharing = _sharing;
    if (sharing == null || !await sharing.isSharingActive()) return;
    final outcome = result?.result;
    DateTime? due;
    if (outcome == 'needs_auth' ||
        outcome == 'needs_consent' ||
        outcome == 'blocked_gate' ||
        outcome == 'writer_superseded') {
      due = null;
    } else if (outcome == 'cooldown' && result?.nextAttemptAt != null) {
      due = DateTime.tryParse(result!.nextAttemptAt!);
      // 쿨다운이 이미 지난 시각을 주면 곧바로 다시 돌지 않는다(지연 0 반복 금지, D4).
      final now = _now();
      if (due != null && !due.isAfter(now)) due = now.add(minCooldownDelay);
    } else if (outcome == 'busy_other_run') {
      due = _now().add(const Duration(seconds: 5));
    } else if (outcome == 'more_pending') {
      due = _now().add(minRequestInterval);
    } else {
      try {
        due = await uploader.nextDueAt();
      } catch (_) {
        due = null;
      }
      if (outcome == null || outcome == 'failed') {
        final fallback = _now().add(const Duration(seconds: 60));
        if (due == null || due.isBefore(fallback)) due = fallback;
      }
    }
    DateTime? jobDue;
    try {
      jobDue = await _nextSharingJobDue?.call();
    } catch (error, stack) {
      RuntimeDiagnostics.uploadStall(UploadStallPhase.jobRecovery, error: error);
      final report = onFailure;
      if (report != null) {
        report(error, stack);
      } else {
        debugPrint('normal_upload_schedule_failed:${error.runtimeType}');
      }
    }
    if (jobDue != null && (due == null || jobDue.isBefore(due))) due = jobDue;
    if (due == null || _build == null || _running) return;
    var delay = due.difference(_now());
    if (outcome == 'busy_other_run' || outcome == 'more_pending') {
      // explicit short re-runs (5 s / the request interval): their own bound, not a stale "due".
      _pastDueStreak = 0;
    } else if (delay <= Duration.zero) {
      // D124 (U2 S20, ~143 runs/min): the next-due time computed from state was ALREADY PAST after a run that
      // could not act on it (a receipt/retry row the lane cannot clear right now, e.g. partial / waiting). A zero
      // delay re-ran at once, forever. Back off 30 s, 60 s, ... up to 15 min while the due time keeps being past;
      // the streak resets as soon as a due time lies in the future.
      _pastDueStreak++;
      final seconds = 30 * (1 << (_pastDueStreak > 6 ? 5 : _pastDueStreak - 1));
      delay = Duration(seconds: seconds > 900 ? 900 : seconds);
      due = _now().add(delay);
    } else {
      _pastDueStreak = 0;
    }
    scheduledAt = due;
    _timer?.cancel();
    _timer = Timer(delay, () {
      _timer = null;
      scheduledAt = null;
      wake(outcome == 'more_pending' ? 'realtime' : 'recovery');
    });
  }
}
