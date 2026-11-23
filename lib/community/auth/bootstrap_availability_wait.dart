// ENGINE-ORPHAN 4.1 (campaign-control-v2 optlink-4.8) — the original bootstrap gateway's waiter.
// One waiterId = one wait generation bound to one observed bootstrap row. Delivery attempts are kept
// apart from that logical waiter: only the CURRENT attempt's answer counts; a replaced attempt's late
// success or error (including CompletionUnavailable) is ignored and never cancels the operation. A
// lost/hanging delivery attempt is expired after a bounded backoff and the SAME waiterId/generation is
// re-observed — this re-delivers one logical result; it never polls bootstrap state, never creates
// another waiter and never grants anything by time.
import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../campaign/control/control_v2_transport.dart'
    show BootstrapAvailability;

/// One delivery attempt of `awaitBootstrapAvailability` (the transport's typed, already-validated wake).
typedef BootstrapAvailabilitySend =
    Future<BootstrapAvailability> Function(String waiterId, int generation);

/// The logical wait ended without availability (B's own session ended, W2) or the reply was invalid.
class BootstrapAvailabilityEnded implements Exception {
  const BootstrapAvailabilityEnded(this.code, [this.cause]);
  final String code;
  final Object? cause;
  @override
  String toString() => 'BootstrapAvailabilityEnded($code)';
}

class BootstrapAvailabilityWait {
  BootstrapAvailabilityWait(
    this._send, {
    Duration initialBackoff = const Duration(seconds: 30),
    Duration maxBackoff = const Duration(minutes: 10),
    Future<void> Function(Duration)? delay,
  }) : _initial = initialBackoff,
       _max = maxBackoff,
       _delay = delay ?? Future<void>.delayed;

  final BootstrapAvailabilitySend _send;
  final Duration _initial, _max;
  final Future<void> Function(Duration) _delay;

  /// Native keeps ONE slot per engine session fenced by a monotone generation, so the counter is per
  /// isolate (one engine session), shared by every gateway instance of that engine.
  static int _generation = 0;
  static int nextGeneration() => ++_generation;
  @visibleForTesting
  static void debugResetGeneration() => _generation = 0;

  /// Completes when native reports the observed row released (wake only: the caller retries its
  /// ORIGINAL preparation operation once). Throws [BootstrapAvailabilityEnded] when the wait itself ended.
  Future<void> wait({required String waiterId, required int generation}) async {
    var backoff = _initial;
    var attempt = 0;
    while (true) {
      final mine = ++attempt;
      final answer = Completer<Object?>();
      // A replaced attempt resolves into nothing: its completer is no longer the current one.
      _send(waiterId, generation).then(
        (reply) {
          if (!answer.isCompleted) answer.complete(reply);
        },
        onError: (Object error) {
          if (!answer.isCompleted) answer.complete(_AttemptError(error));
        },
      );
      final expired = _delay(backoff).then((_) => const _AttemptExpired());
      final outcome = await Future.any<Object?>([answer.future, expired]);
      if (outcome is _AttemptExpired) {
        // Only this delivery attempt expires; the logical waiter stays registered natively.
        final doubled = backoff * 2;
        backoff = doubled > _max ? _max : doubled;
        continue;
      }
      assert(mine == attempt);
      if (outcome is _AttemptError) {
        throw BootstrapAvailabilityEnded(_code(outcome.error), outcome.error);
      }
      final wake = outcome as BootstrapAvailability;
      if (wake.waiterId != waiterId || wake.generation != generation) {
        throw BootstrapAvailabilityEnded('Fault', wake);
      }
      return;
    }
  }

  static String _code(Object error) {
    try {
      final code = (error as dynamic).code;
      if (code is String) return code;
    } catch (_) {}
    return 'Fault';
  }
}

class _AttemptExpired {
  const _AttemptExpired();
}

class _AttemptError {
  const _AttemptError(this.error);
  final Object error;
}
