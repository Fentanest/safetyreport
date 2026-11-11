import 'handshake.dart';
import 'session_contract.dart';

/// Uses the existing encrypted pending-store representation. The caller holds
/// the shared attestation lease across this entire operation, including reads.
class UploadSessionCache {
  UploadSessionCache({
    required this.sessions,
    required this.cooldown,
    required this.rejections,
    DateTime Function()? now,
    this.waitFailure,
  }) : now = now ?? DateTime.now;

  final AttestationPendingStore sessions, cooldown, rejections;
  final DateTime Function() now;
  final AttestationExchangeFailure Function(Duration)? waitFailure;

  // Fallback only when a write fails. The account key includes the server
  // environment; new cache instances in this execution must observe the wait.
  static final _waitInMemory = <String, Map<String, Object?>>{};

  Future<void> _clear(AttestationPendingStore store, String scope) async {
    try {
      await store.clear(scope);
    } catch (_) {
      // Best effort: never emit an exception containing stored session values.
    }
  }

  Future<({Map<String, Object?>? value, bool failed})> _load(
    AttestationPendingStore store,
    String scope, {
    bool Function(Map<String, Object?>)? valid,
  }) async {
    try {
      final value = await store.load(scope);
      if (value != null && valid != null && !valid(value)) {
        throw const FormatException('attestation_cache_value_invalid');
      }
      return (value: value, failed: false);
    } catch (_) {
      await _clear(store, scope);
      return (value: null, failed: true);
    }
  }

  Future<bool> _save(
    AttestationPendingStore store,
    String scope,
    Map<String, Object?> value,
  ) async {
    try {
      await store.save(scope, value);
      return true;
    } catch (_) {
      return false;
    }
  }

  bool _validWait(Map<String, Object?> value) {
    final until = value['until_ms'];
    final stage = value['stage'] ?? 1; // Already persisted pre-hotfix waits.
    return until is int &&
        until >= 0 &&
        until <= now().add(const Duration(days: 1)).millisecondsSinceEpoch &&
        stage is int &&
        stage >= 0 &&
        stage <= 2 &&
        (stage == 0 ? until == 0 : until > 0);
  }

  Future<Map<String, Object?>?> _readWait(String account) async {
    final stored = await _load(cooldown, account, valid: _validWait);
    return _waitInMemory[account] ?? stored.value;
  }

  Future<void> _writeWait(String account, Map<String, Object?> value) async {
    // Publish before awaiting storage so another caller sees the same deadline.
    _waitInMemory[account] = value;
    if (await _save(cooldown, account, value) &&
        identical(_waitInMemory[account], value)) {
      _waitInMemory.remove(account);
    }
  }

  Future<Map<String, Object?>> get({
    required String scope,
    required String account,
    required Map<String, Object?> binding,
    required Future<bool> Function() current,
    required Future<Map<String, Object?>> Function() issue,
  }) async {
    Future<void> fence() async {
      if (!await current()) {
        throw const AttestationExchangeFailure(
          'context_mismatch',
          retryable: false,
        );
      }
    }

    await fence();
    final saved = (await _load(sessions, scope)).value;
    if (saved != null) {
      IssuedUploadSession? session;
      try {
        session = IssuedUploadSession.fromJson(saved);
        final readAt = saved['_cache_read_at_ms'];
        if (!IssuedUploadScope.keys.every(
              (k) => session!.scope.fields[k] == binding[k],
            ) ||
            now().isBefore(session.issuedAt) ||
            (readAt != null &&
                (readAt is! int || now().millisecondsSinceEpoch < readAt)) ||
            !now().isBefore(session.renewAfter) ||
            !now().isBefore(session.expiresAt)) {
          session = null;
        }
      } catch (_) {
        // Only local data is parsed here; authority fences stay outside catch.
        session = null;
      }
      if (session != null) {
        final rejected = await _load(
          rejections,
          session.sessionId,
          valid: (value) => value['rejected'] == true,
        );
        if (!rejected.failed && rejected.value == null) {
          await fence();
          await _save(sessions, scope, {
            ...saved,
            '_cache_read_at_ms': now().millisecondsSinceEpoch,
          });
          return saved;
        }
      }
      await _clear(sessions, scope);
    }
    final wait = await _readWait(account);
    final until = wait?['until_ms'];
    if (until is int && until > now().millisecondsSinceEpoch) {
      final remaining = Duration(
        milliseconds: until - now().millisecondsSinceEpoch,
      );
      throw waitFailure?.call(remaining) ??
          AttestationExchangeFailure(
            'rate_limited',
            retryable: true,
            retryAfter: remaining,
          );
    }
    await fence();
    try {
      final response = await issue();
      final session = IssuedUploadSession.fromJson(response);
      await fence();
      if (!IssuedUploadScope.keys.every(
            (k) => session.scope.fields[k] == binding[k],
          ) ||
          now().isBefore(session.issuedAt) ||
          !now().isBefore(session.renewAfter) ||
          !now().isBefore(session.expiresAt)) {
        throw const FormatException('upload_session_time_invalid');
      }
      await _save(sessions, scope, {
        ...response,
        '_cache_read_at_ms': now().millisecondsSinceEpoch,
      });
      await _writeWait(account, {'until_ms': 0, 'stage': 0});
      return response;
    } on AttestationExchangeFailure catch (error) {
      if (error is SessionRateLimited) {
        final previous = await _readWait(account);
        final stage = previous?['stage'] ?? (previous == null ? 0 : 1);
        // Session 429 cannot distinguish the common minute limit from the
        // hourly decode quota. Cross a minute window once, then back off hourly.
        final minimum = stage is int && stage > 0
            ? const Duration(hours: 1)
            : const Duration(seconds: 90);
        final delay = error.retryAfter > minimum ? error.retryAfter : minimum;
        final next = now().add(delay).millisecondsSinceEpoch;
        final priorUntil = previous?['until_ms'];
        final deadline = priorUntil is int && priorUntil > next
            ? priorUntil
            : next;
        await _writeWait(account, {
          'until_ms': deadline,
          'stage': stage is int && stage > 0 ? 2 : 1,
        });
        final remaining = Duration(
          milliseconds: deadline - now().millisecondsSinceEpoch,
        );
        throw waitFailure?.call(remaining) ??
            AttestationExchangeFailure(
              'rate_limited',
              retryable: true,
              retryAfter: remaining,
            );
      }
      rethrow;
    }
  }
}

/// Only definitive session denials permit abandoning signed bytes and issuing
/// a replacement. Ownership/policy/signature failures keep their existing rules.
bool uploadSessionRejected(
  String code, {
  int? status,
  AttestationRetryMode? mode,
}) =>
    (status == null || status == 401 || status == 403) &&
    (mode == null || mode == AttestationRetryMode.reattest) &&
    const {
      'upload_session_required',
      'upload_session_expired',
      'session_expired',
      'session_invalid',
      'attestation_required',
      'reattest_required',
    }.contains(code);
