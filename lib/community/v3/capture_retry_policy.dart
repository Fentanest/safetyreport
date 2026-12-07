/// D540/D541 shared retry policy.
///
/// The normal due wake-up, the upload backlog counting and the bridge failure
/// writer must all agree on what a stored `capture_retry` reason means. Keep
/// the classification, the recapture trigger and the pending trigger set in
/// this one place so a future SQL change cannot drift from the writer.
library;

/// A retained capture retry reason is either a temporary wait, an automatic
/// recapture candidate, or a permanent non-send.
enum CaptureRetryClass { transient, recapturable, permanent }

/// Trigger used when the current personal data is captured again without
/// writing the personal database. It never produces a `pending` save.
const supplementRecaptureTrigger = 'supplement_recapture';

/// Upper bound of automatic recapture attempts before a row becomes a
/// permanent `cannotSend` obligation.
const maxRecaptureAttempts = 5;

/// Personal-save states that are still recoverable by the normal link/replay
/// path. Kept as the single SQL source for `normal_due` and the bridge.
const recoverablePendingTriggers = <String>{
  'realtime',
  'rebuild',
  'sync',
  'reparse',
};

/// Quote values for a literal SQL `IN` list. The accepted values are internal
/// fixed identifiers, never user text, but a doubling quote keeps this helper
/// safe if a later caller passes a new token.
String sqlStringList(Iterable<String> values) =>
    values.map((value) => "'${value.replaceAll("'", "''")}'").join(',');

/// SQL literal list for [recoverablePendingTriggers].
String get recoverablePendingTriggersSql =>
    sqlStringList(recoverablePendingTriggers);

/// Retry reasons that only wait for the next scheduled try. They keep
/// `next_retry_ms` backoff and stay in the `pending` count.
const transientCaptureRetryReasons = <String>{
  'unavailable',
  'personal_raw_unavailable',
  'original_ack_unconfirmed',
  'raw_hash_changed_refetch',
};

/// Retry reasons that can be solved by recapturing the current personal data.
/// They stay `recapturable` regardless of the compact journal marker: the
/// fold measurement showed compact rows that only changed supplemental fields
/// are still valid recapture targets. A changed `raw.sha256` uses the separate
/// permanent `compact_raw_mismatch` reason instead.
const recapturableCaptureRetryReasons = <String>{
  'raw_observation_mismatch',
  'personal_snapshot_changed',
  // D528·D542: b47 이전/실행 중 비완료 관측을 영구 보류로 남긴 사유. 이제 전 상태가
  // 백업 대상이므로 재캡처로 풀린다(기존에 저장된 행도 즉시 재캡처 후보가 된다).
  'ineligible_current_status',
};

/// Marker written into the stored `capture_retry` JSON after the current
/// official status was checked directly. Without it an
/// [unverifiedIneligibleReason] row is only an untrusted guess: an older build
/// could classify a completed report from a stale `unconfigured` revision.
const ineligibleVerifiedField = 'ineligible_verified';

/// Retry reason that is permanent only after [ineligibleVerifiedField] is set.
const unverifiedIneligibleReason = 'ineligible_current_status';

/// SQL predicate: the stored `capture_retry` JSON in `r.value` is an
/// unverified [unverifiedIneligibleReason] obligation. Kept as one string so
/// the due query and the recapture writer cannot drift.
const unverifiedIneligibleSql = '''(
  json_valid(r.value)
  AND json_extract(r.value,'\$.reason')='$unverifiedIneligibleReason'
  AND COALESCE(json_extract(r.value,'\$.$ineligibleVerifiedField'),0)!=1
)''';

/// One recapture verdict that must be written to `capture_retry`. A twenty-row
/// pass batches these so the owner write permit is taken once, not once per
/// row (b43 budget: <= 10 writes per run).
class RecaptureOutcomeEntry {
  const RecaptureOutcomeEntry({
    required this.sourceId,
    required this.eventId,
    required this.reason,
    required this.at,
    this.recaptureAttempts,
    this.lastError,
    this.nextRetryAt,
    this.onlyIfStillLatest = true,
    this.ineligibleVerified,
  });

  final String sourceId;
  final String eventId;
  final String reason;
  final DateTime at;
  final int? recaptureAttempts;
  final String? lastError;
  final DateTime? nextRetryAt;
  final bool onlyIfStillLatest;

  /// `true` seals an [unverifiedIneligibleReason] verdict. `null` keeps any
  /// previously stored marker untouched.
  final bool? ineligibleVerified;
}

/// Writes a batch of recapture verdicts in one owner transaction. Implemented
/// by [NormalCaptureBridge.recordRecaptureOutcomes].
typedef RecaptureBatchOutcomeRecorder =
    Future<int> Function(List<RecaptureOutcomeEntry> entries);

/// Retry reasons that cannot be sent any more. They are excluded from `due`
/// and counted as `cannotSend`, never as `pending`.
const permanentCaptureRetryReasons = <String>{
  'personal_raw_missing',
  'personal_raw_corrupt',
  'personal_raw_unsupported',
  'missing',
  'corrupt',
  'unsupported',
  'compact_personal_lineage_unproven',
  'compact_raw_mismatch',
  'journal_raw_format_unrecognized',
  'legacy_ack_quarantined',
  'ownership_excluded',
  'recapture_failed_cap',
};

/// Classify one stored reason. An unknown reason is treated as a temporary
/// wait so an unrecognised new value cannot silently drop an obligation. The
/// permanent list always wins. [isCompact] is kept for call-site compatibility;
/// compaction no longer changes a recapturable reason.
CaptureRetryClass captureRetryClass(Object? reason, {bool isCompact = false}) {
  if (reason is! String || reason.isEmpty) {
    return CaptureRetryClass.transient;
  }
  if (permanentCaptureRetryReasons.contains(reason)) {
    return CaptureRetryClass.permanent;
  }
  if (recapturableCaptureRetryReasons.contains(reason)) {
    return CaptureRetryClass.recapturable;
  }
  if (transientCaptureRetryReasons.contains(reason)) {
    return CaptureRetryClass.transient;
  }
  return CaptureRetryClass.transient;
}

/// Whether the reason should be excluded from the next-due wake-up.
bool captureRetryBlocksDue(Object? reason, {bool isCompact = false}) =>
    captureRetryClass(reason, isCompact: isCompact) ==
    CaptureRetryClass.permanent;

/// Exponential recapture backoff: 15 minutes for the first attempt, doubling
/// each time, capped at one day.
Duration recaptureBackoff(int attempt) {
  final steps = attempt < 1 ? 1 : attempt;
  const base = Duration(minutes: 15);
  const cap = Duration(days: 1);
  final multiplier = 1 << (steps - 1).clamp(0, 16);
  final delay = base * multiplier;
  return delay > cap ? cap : delay;
}
