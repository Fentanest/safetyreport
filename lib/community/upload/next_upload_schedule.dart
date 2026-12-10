import '../ownership/send_coordinator.dart'
    show communityUploadRequestInterval;
import '../sharing/sharing_status.dart' show SharingServerDecision;

/// 쿨다운 결과가 이미 지난 시각을 주거나 시각이 비어 있을 때의 최소 지연(D4).
const Duration defaultMinCooldownDelay = Duration(seconds: 60);

/// 다른 실행이 업로드 임대를 잡고 있을 때 다시 보는 기본 간격.
const Duration defaultBusyRetryDelay = Duration(seconds: 5);

/// 일반 실패·null 결과일 때 사용하는 기본 재시도 지연.
const Duration defaultFailedFallbackDelay = Duration(seconds: 60);

/// 클라우드 재시도 시각이 없을 때 사용하는 기본 지연(CommunityGate 공용).
const Duration defaultCloudRetryFallback = Duration(minutes: 5);

/// 클라우드 재시도 시각이 지났을 때의 최소 지연(CommunityGate 공용).
const Duration defaultCloudRetryMinDelay = Duration(seconds: 1);

/// 연속 전송(more_pending / V3 진행 중) 간격.
const Duration defaultMinRequestInterval = communityUploadRequestInterval;

/// 다음 V3/일반 업로드 기상을 기다리거나 중단하는 닫힌 사유 집합.
enum NextUploadWaitReason {
  /// 보낼 대기 작업이 없어 다음 기상을 예약하지 않음.
  none,

  /// 인증·동의·권한 교체·소유권 차단 등 확정 거절(타이머 해제·permit 폐기).
  definiteStop,

  /// 다른 실행(WorkManager 등)이 업로드 임대를 점유 중.
  busyOtherRun,

  /// 공유 게이트를 일시적으로 판정할 수 없어 점증 백오프로 재확인 대기.
  gateRetry,

  /// 서버·클라우드·점검·manifest·fresh_status_required 등 일시 쿨다운.
  cooldown,

  /// 예산 소진(more_pending) 또는 V3 진행 후 남은 즉시 대기 작업 이어 보내기.
  morePending,

  /// 미래 시각에 예정된 일반 큐/영수증 작업 대기.
  scheduledWork,

  /// 진전 없는 실행 뒤 이미 지난 기한(D124) 또는 기한 조회 실패의 점증 백오프.
  pastDueBackoff,

  /// 업로드 실패(failed/null) 뒤 기본 안전 지연 대기.
  failedFallback,

  /// 내구성 공유 작업 복구(jobDue) 또는 조기 기상(requestWakeAt).
  jobRecovery,
}

/// 다음 업로드 실행 시점 결정의 불변 결과.
class NextUploadSchedule {
  const NextUploadSchedule({
    required this.reason,
    this.due,
    this.delay,
    this.trigger,
    this.busyRetry = false,
    this.nextPastDueStreak = 0,
    this.discardPermit = false,
  });

  final DateTime? due;
  final Duration? delay;
  final NextUploadWaitReason reason;
  final String? trigger;
  final bool busyRetry;
  final int nextPastDueStreak;
  final bool discardPermit;

  bool get hasWake => due != null && delay != null && trigger != null;

  @override
  bool operator ==(Object other) =>
      other is NextUploadSchedule &&
      other.due == due &&
      other.delay == delay &&
      other.reason == reason &&
      other.trigger == trigger &&
      other.busyRetry == busyRetry &&
      other.nextPastDueStreak == nextPastDueStreak &&
      other.discardPermit == discardPermit;

  @override
  int get hashCode => Object.hash(
    due,
    delay,
    reason,
    trigger,
    busyRetry,
    nextPastDueStreak,
    discardPermit,
  );

  @override
  String toString() =>
      'NextUploadSchedule(reason: $reason, due: $due, delay: $delay, '
      'trigger: $trigger, busyRetry: $busyRetry, '
      'nextPastDueStreak: $nextPastDueStreak, discardPermit: $discardPermit)';
}

DateTime _alignToReference(DateTime value, DateTime reference) =>
    reference.isUtc && !value.isUtc ? value.toUtc() : value;

/// 두 예정 시각 중 더 이른 시각을 고른다. 한쪽이 null이면 나머지, 둘 다 null이면 null.
DateTime? earliestDue(DateTime? a, DateTime? b) {
  if (a == null) return b;
  if (b == null) return a;
  return a.isBefore(b) ? a : b;
}

/// 후보 시각 [candidate]가 차단 시각 [blockingUntil]보다 앞서지 않도록 끌어올린다.
///
/// [candidate]가 null이면 새 기상을 만들지 않고 null을 돌려준다.
/// [now]가 주어지고 [blockingUntil]이 이미 지났다면(<= now) 차단으로 보지 않는다.
DateTime? clampBlockingDue({
  required DateTime? candidate,
  DateTime? blockingUntil,
  DateTime? now,
}) {
  if (candidate == null) return null;
  if (blockingUntil == null) return candidate;
  if (now != null && !blockingUntil.isAfter(now)) return candidate;
  final effectiveBlocking = _alignToReference(blockingUntil, candidate);
  return effectiveBlocking.isAfter(candidate) ? effectiveBlocking : candidate;
}

/// CommunityGate `_scheduleCloudRetry`와 공용으로 쓰는 클라우드 재시도 지연 계산.
Duration computeCloudRetryDelay({
  required DateTime now,
  DateTime? nextCloudAttempt,
  Duration fallback = defaultCloudRetryFallback,
  Duration minDelay = defaultCloudRetryMinDelay,
}) {
  if (nextCloudAttempt == null) return fallback;
  final remaining = nextCloudAttempt.difference(now);
  return remaining < minDelay ? minDelay : remaining;
}

/// D124 점증 백오프(30초 → 60초 → 120초 → 240초 → 480초 → 최대 900초=15분).
({Duration delay, int nextStreak}) nextProgressiveBackoff(int currentStreak) {
  final clamped = currentStreak < 0 ? 0 : currentStreak;
  final nextStreak = clamped < 6 ? clamped + 1 : 6;
  final seconds = 30 * (1 << (nextStreak - 1));
  return (
    delay: Duration(seconds: seconds > 900 ? 900 : seconds),
    nextStreak: nextStreak,
  );
}

/// 재시도 없이 이번 실행을 끝내야 하는 확정 거절 여부.
///
/// 제어기의 in-run permit 전달 판단과 다음 실행 스케줄러가 같은 집합을 공유한다.
bool isDefiniteStopOutcome({
  String? outcome,
  bool retrySharingGate = false,
  SharingServerDecision? writerDecision,
  SharingServerDecision? readinessDecision,
}) {
  return writerDecision == SharingServerDecision.denied ||
      readinessDecision == SharingServerDecision.denied ||
      outcome == 'needs_auth' ||
      outcome == 'needs_consent' ||
      (outcome == 'blocked_gate' && !retrySharingGate) ||
      outcome == 'writer_superseded' ||
      outcome == 'ownership_blocked';
}

/// 단일 규칙으로 다음 업로드 기상 시점·사유·트리거·busy 표지·백오프 연쇄를 결정한다.
NextUploadSchedule decideNextUploadSchedule({
  required DateTime now,
  String? outcome,
  String? errorCode,
  String? resultNextAttemptAt,
  bool retrySharingGate = false,
  bool madeV3Progress = false,
  SharingServerDecision? writerDecision,
  SharingServerDecision? readinessDecision,
  bool readinessCheckFailed = false,
  DateTime? ordinaryDue,
  DateTime? jobDue,
  bool dueReadFailed = false,
  DateTime? cloudCooldownUntil,
  int pastDueStreak = 0,
  Duration minCooldownDelay = defaultMinCooldownDelay,
  Duration busyRetryDelay = defaultBusyRetryDelay,
  Duration failedFallbackDelay = defaultFailedFallbackDelay,
  Duration minRequestInterval = defaultMinRequestInterval,
}) {
  final effectiveStreak = madeV3Progress ? 0 : (pastDueStreak < 0 ? 0 : pastDueStreak);
  final activeCloudCooldown =
      cloudCooldownUntil != null && cloudCooldownUntil.isAfter(now)
      ? _alignToReference(cloudCooldownUntil, now)
      : null;

  // 1. 확정 거절: 타이머 해제, live permit 폐기, streak 초기화.
  if (isDefiniteStopOutcome(
    outcome: outcome,
    retrySharingGate: retrySharingGate,
    writerDecision: writerDecision,
    readinessDecision: readinessDecision,
  )) {
    return const NextUploadSchedule(
      reason: NextUploadWaitReason.definiteStop,
      nextPastDueStreak: 0,
      discardPermit: true,
    );
  }

  // 2. 일시 게이트 실패/미결정: 점증 백오프와 클라우드 쿨다운 중 늦은 시각.
  if (retrySharingGate ||
      readinessCheckFailed ||
      readinessDecision == SharingServerDecision.unknown) {
    final backoff = nextProgressiveBackoff(effectiveStreak);
    final candidate = now.add(backoff.delay);
    final due = clampBlockingDue(
      candidate: candidate,
      blockingUntil: activeCloudCooldown,
      now: now,
    )!;
    return NextUploadSchedule(
      due: due,
      delay: due.difference(now),
      reason: NextUploadWaitReason.gateRetry,
      trigger: 'recovery',
      busyRetry: false,
      nextPastDueStreak: backoff.nextStreak,
    );
  }

  // 3. 다른 실행의 업로드 임대 점유(preflight·manifest·uploader 공통).
  // 정상 경합은 5초 + busyRetry:true를 유지하고, 유효한 미래 cloudCooldownUntil에
  // 밀리면 그 시각까지 기다리며 busy 표지를 남기지 않는다.
  if (outcome == 'busy_other_run') {
    final candidate = now.add(busyRetryDelay);
    final due = clampBlockingDue(
      candidate: candidate,
      blockingUntil: activeCloudCooldown,
      now: now,
    )!;
    final pushedByCloud =
        activeCloudCooldown != null && activeCloudCooldown.isAfter(candidate);
    return NextUploadSchedule(
      due: due,
      delay: due.difference(now),
      reason: NextUploadWaitReason.busyOtherRun,
      trigger: 'recovery',
      busyRetry: !pushedByCloud,
      nextPastDueStreak: 0,
    );
  }

  // 4. 쿨다운(서버/클라우드/점검/manifest/fresh_status_required).
  // 일반 쿨다운에서 nextAttemptAt이 비어 있으면 영속 쿨다운(ordinaryDue)의 미래 시각을
  // 존중하고, maintenance(무재개시각)·fresh_status_required·과거 시각은 기존 규칙을
  // 지킨다. jobDue는 모든 쿨다운에서 앞당기지 않는다.
  if (outcome == 'cooldown') {
    if (resultNextAttemptAt == null && errorCode == 'maintenance') {
      // 재개 시각이 없는 점검 중지(UploadPause wake==null): 평소 status 확인 대기.
      return const NextUploadSchedule(
        reason: NextUploadWaitReason.cooldown,
        nextPastDueStreak: 0,
      );
    }
    final DateTime? rawCandidate;
    if (resultNextAttemptAt != null) {
      rawCandidate = DateTime.tryParse(resultNextAttemptAt);
    } else if (errorCode != 'fresh_status_required') {
      rawCandidate = ordinaryDue;
    } else {
      rawCandidate = null;
    }
    final aligned = rawCandidate == null
        ? null
        : _alignToReference(rawCandidate, now);
    // D4: 이미 지난 시각이나 시각 누락(fresh_status_required 등)은 최소 지연.
    final candidate = (aligned == null || !aligned.isAfter(now))
        ? now.add(minCooldownDelay)
        : aligned;
    final due = clampBlockingDue(
      candidate: candidate,
      blockingUntil: activeCloudCooldown,
      now: now,
    )!;
    return NextUploadSchedule(
      due: due,
      delay: due.difference(now),
      reason: NextUploadWaitReason.cooldown,
      trigger: 'recovery',
      busyRetry: false,
      nextPastDueStreak: 0,
    );
  }

  // 5. 예산 소진(more_pending): 요청 간격 뒤 이어 보내되 cloudCooldownUntil 존중.
  if (outcome == 'more_pending') {
    final candidate = now.add(minRequestInterval);
    final due = clampBlockingDue(
      candidate: candidate,
      blockingUntil: activeCloudCooldown,
      now: now,
    )!;
    final pushedByCloud =
        activeCloudCooldown != null && activeCloudCooldown.isAfter(candidate);
    return NextUploadSchedule(
      due: due,
      delay: due.difference(now),
      reason: NextUploadWaitReason.morePending,
      trigger: pushedByCloud ? 'recovery' : 'realtime',
      busyRetry: false,
      nextPastDueStreak: 0,
    );
  }

  // 6. 일반 완료/부분 완료/실패: ordinaryDue + failed fallback + jobDue 합성.
  final isFailed = outcome == null || outcome == 'failed';
  var effectiveOrdinaryDue = ordinaryDue == null
      ? null
      : _alignToReference(ordinaryDue, now);
  var usedFailedFallback = false;
  if (isFailed) {
    final fallback = now.add(failedFallbackDelay);
    if (effectiveOrdinaryDue == null ||
        effectiveOrdinaryDue.isBefore(fallback)) {
      effectiveOrdinaryDue = fallback;
      usedFailedFallback = true;
    }
  }
  final effectiveJobDue = jobDue == null
      ? null
      : _alignToReference(jobDue, now);
  final pickedJobDue =
      effectiveJobDue != null &&
      (effectiveOrdinaryDue == null ||
          effectiveJobDue.isBefore(effectiveOrdinaryDue));
  final combined = earliestDue(effectiveOrdinaryDue, effectiveJobDue);

  if (combined == null) {
    if (!dueReadFailed) {
      return const NextUploadSchedule(
        reason: NextUploadWaitReason.none,
        nextPastDueStreak: 0,
      );
    }
    final backoff = nextProgressiveBackoff(effectiveStreak);
    final due = clampBlockingDue(
      candidate: now.add(backoff.delay),
      blockingUntil: activeCloudCooldown,
      now: now,
    )!;
    return NextUploadSchedule(
      due: due,
      delay: due.difference(now),
      reason: NextUploadWaitReason.pastDueBackoff,
      trigger: 'recovery',
      busyRetry: false,
      nextPastDueStreak: backoff.nextStreak,
    );
  }

  // V3 선택 창이 진전했고 일반 대기 작업이 이미 기한 도달: 요청 간격 뒤 바로 이어감.
  final continueUpload =
      madeV3Progress &&
      !isFailed &&
      effectiveOrdinaryDue != null &&
      !effectiveOrdinaryDue.isAfter(now);
  if (continueUpload) {
    final candidate = now.add(minRequestInterval);
    final due = clampBlockingDue(
      candidate: candidate,
      blockingUntil: activeCloudCooldown,
      now: now,
    )!;
    final pushedByCloud =
        activeCloudCooldown != null && activeCloudCooldown.isAfter(candidate);
    return NextUploadSchedule(
      due: due,
      delay: due.difference(now),
      reason: NextUploadWaitReason.morePending,
      trigger: pushedByCloud ? 'recovery' : 'realtime',
      busyRetry: false,
      nextPastDueStreak: 0,
    );
  }

  // D124: 진전 없는 실행 뒤 이미 지난 기한은 30s..15m 점증 백오프.
  if (!combined.isAfter(now)) {
    final backoff = nextProgressiveBackoff(effectiveStreak);
    final due = clampBlockingDue(
      candidate: now.add(backoff.delay),
      blockingUntil: activeCloudCooldown,
      now: now,
    )!;
    return NextUploadSchedule(
      due: due,
      delay: due.difference(now),
      reason: NextUploadWaitReason.pastDueBackoff,
      trigger: 'recovery',
      busyRetry: false,
      nextPastDueStreak: backoff.nextStreak,
    );
  }

  // 미래 시각: cloudCooldownUntil보다 앞서지 않도록 합성.
  final due = clampBlockingDue(
    candidate: combined,
    blockingUntil: activeCloudCooldown,
    now: now,
  )!;
  final reason = pickedJobDue
      ? NextUploadWaitReason.jobRecovery
      : (isFailed && usedFailedFallback
            ? NextUploadWaitReason.failedFallback
            : NextUploadWaitReason.scheduledWork);
  return NextUploadSchedule(
    due: due,
    delay: due.difference(now),
    reason: reason,
    trigger: 'recovery',
    busyRetry: false,
    nextPastDueStreak: 0,
  );
}

/// 내구성 공유 작업의 조기 기상(`requestWakeAt`)을 기존 타이머에 병합한다.
///
/// 기존 [currentScheduledAt]보다 늦거나 같으면 변경 없음(`null`)을 반환한다.
/// 더 이른 시각으로 당길 때 `busyRetry: false`로 표지해 busy 대기 라벨을 오염시키지 않는다.
NextUploadSchedule? mergeEarlyWake({
  required DateTime now,
  required DateTime? requestedDue,
  DateTime? currentScheduledAt,
  DateTime? cloudCooldownUntil,
  int pastDueStreak = 0,
}) {
  if (requestedDue == null) return null;
  final alignedRequested = _alignToReference(requestedDue, now);
  final effectiveDue = clampBlockingDue(
    candidate: alignedRequested,
    blockingUntil: cloudCooldownUntil,
    now: now,
  )!;
  if (currentScheduledAt != null && !effectiveDue.isBefore(currentScheduledAt)) {
    return null;
  }
  final rawDelay = effectiveDue.difference(now);
  final delay = rawDelay.isNegative ? Duration.zero : rawDelay;
  return NextUploadSchedule(
    due: effectiveDue,
    delay: delay,
    reason: NextUploadWaitReason.jobRecovery,
    trigger: 'recovery',
    busyRetry: false,
    nextPastDueStreak: pastDueStreak < 0 ? 0 : pastDueStreak,
  );
}
