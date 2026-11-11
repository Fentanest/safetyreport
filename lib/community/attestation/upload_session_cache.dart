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
    final saved = await sessions.load(scope);
    if (saved != null) {
      try {
        final session = IssuedUploadSession.fromJson(saved);
        if (IssuedUploadScope.keys.every(
              (k) => session.scope.fields[k] == binding[k],
            ) &&
            !now().isBefore(session.issuedAt) &&
            (saved['_cache_read_at_ms'] is! int ||
                now().millisecondsSinceEpoch >=
                    (saved['_cache_read_at_ms'] as int)) &&
            now().isBefore(session.renewAfter) &&
            now().isBefore(session.expiresAt) &&
            await rejections.load(session.sessionId) == null) {
          await fence();
          await sessions.save(scope, {
            ...saved,
            '_cache_read_at_ms': now().millisecondsSinceEpoch,
          });
          return saved;
        }
      } on FormatException {
        // Malformed local cache never grants permission.
      }
      await sessions.clear(scope);
    }
    final wait = await cooldown.load(account);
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
      await sessions.save(scope, {
        ...response,
        '_cache_read_at_ms': now().millisecondsSinceEpoch,
      });
      return response;
    } on AttestationExchangeFailure catch (error) {
      if (error is SessionRateLimited) {
        // The server currently sends 30s even for the rolling hourly quota.
        // One hour avoids exhausting Integrity tokens on every wake. A longer
        // server hint wins; re-entry during this wait never extends it.
        final delay = error.retryAfter > const Duration(hours: 1)
            ? error.retryAfter
            : const Duration(hours: 1);
        final next = now().add(delay).millisecondsSinceEpoch;
        final previous = (await cooldown.load(account))?['until_ms'];
        await cooldown.save(account, {
          'until_ms': previous is int && previous > next ? previous : next,
        });
        throw waitFailure?.call(delay) ??
            AttestationExchangeFailure(
              'rate_limited',
              retryable: true,
              retryAfter: delay,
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
