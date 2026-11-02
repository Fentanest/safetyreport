/// Storage-wait gate for the challenge queue (M1e design v4/v5 §1).
///
/// One gate per database. A storage failure (a write transaction failing, or a
/// read of the queue/sweep state failing) raises `notBefore` through the single
/// function [recordFailure]. Only a successful challenge **write** commit lifts
/// it ([recordWriteSuccess], and only when no newer failure exists); a successful read never does, because a disk that
/// still reads but cannot write would otherwise reset the backoff to one minute
/// forever. The gate is memory-only on purpose (a restart gets one fresh try).
library;

/// An entry point was called inside a storage-wait window: nothing was read or
/// written and the caller should come back at [until].
class GatedUntil {
  const GatedUntil(this.until);
  final DateTime until;
  @override
  String toString() => 'GatedUntil($until)';
}

class ChallengeStorageGate {
  ChallengeStorageGate();

  DateTime? _notBefore;
  int _failures = 0;

  /// Counts every recorded failure; never reset. A write attempt takes the
  /// value before it starts ([writeToken]) and may lift the gate only if no
  /// failure was recorded since (a late, older success must not erase a newer
  /// failure).
  int _failureGen = 0;

  static final Expando<ChallengeStorageGate> _perDb = Expando('challengeGate');

  /// The shared gate of a database object (the `Database` handle).
  static ChallengeStorageGate forDb(Object db) =>
      _perDb[db] ??= ChallengeStorageGate();

  int get failures => _failures;

  /// The still-active lower bound, or null when none applies at [now].
  DateTime? activeNotBefore(DateTime now) {
    final nb = _notBefore;
    return nb != null && nb.isAfter(now) ? nb : null;
  }

  /// Record a storage failure. Returns a time strictly after [now]; an active
  /// future bound is never shortened.
  DateTime recordFailure(DateTime now) {
    _failures += 1;
    _failureGen += 1;
    final minutes = _failures >= 5 ? 15 : (1 << (_failures - 1));
    final backoff = Duration(minutes: minutes > 15 ? 15 : minutes);
    final candidate = now.add(backoff);
    final existing = activeNotBefore(now);
    final next = existing != null && existing.isAfter(candidate)
        ? existing
        : candidate;
    _notBefore = next;
    return next;
  }

  /// Take this **before** starting a write transaction; hand it to
  /// [recordWriteSuccess] when that transaction has committed.
  int writeToken() => _failureGen;

  /// A challenge write transaction committed. Ignored when a failure was
  /// recorded after [token] was taken: that failure is newer than this success.
  void recordWriteSuccess(int token) {
    if (token != _failureGen) return;
    _failures = 0;
    _notBefore = null;
  }
}
