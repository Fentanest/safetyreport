/// Dedicated challenge queue worker (plan §7 W2, stage 1: the `received` step).
///
/// The worker only talks to a [ChallengeTransport]. It does not import or call
/// the uploader, so an upload can never be re-entered from here. Failures are
/// typed; none of them can become a mismatch (the client has no such verdict,
/// only the server's comparator does).
library;

import 'package:sqflite/sqflite.dart' show Transaction;

import 'challenge_errors.dart';
import 'challenge_store.dart';

sealed class ReceivedOutcome {
  const ReceivedOutcome();
}

/// Server confirmed receipt (`challenge-ack.schema.json`).
class ReceivedAck extends ReceivedOutcome {
  const ReceivedAck({required this.finalized, required this.outcome});
  final bool finalized;
  final String? outcome;
}

/// Network, login or server trouble: try again later. [retryAfter] is a floor
/// on the delay when the server supplied one (stage 2 maps `retry_after_seconds`).
class ReceivedRetry extends ReceivedOutcome {
  const ReceivedRetry(
    this.reason, {
    this.retryAfter,
    this.newRequest = false,
    this.exactRetryAfter = false,
  });
  final String reason;
  final Duration? retryAfter;

  /// Wait exactly [retryAfter] (server `retry_too_early`), no backoff floor.
  final bool exactRetryAfter;

  /// Drop the stored request id so the next attempt is a new request.
  final bool newRequest;
}

/// The server reports the challenge as already finalized (an error answer, not
/// a receipt). Closed as finalized without claiming that we confirmed receipt.
class ReceivedAlreadyFinal extends ReceivedOutcome {
  const ReceivedAlreadyFinal(this.reason);
  final String reason;
}

/// The server will never accept this challenge from us (e.g. unknown id).
class ReceivedRefused extends ReceivedOutcome {
  const ReceivedRefused(this.reason);
  final String reason;
}

/// Map a failed `received` call to a queue outcome. Only the typed code
/// decides; no input can yield a verdict.
ReceivedOutcome receivedOutcomeForError(ChallengeError e) {
  final a = challengeActionFor(e);
  switch (a.kind) {
    case ChallengeActionKind.closeFinalized:
      return ReceivedAlreadyFinal(a.reason);
    case ChallengeActionKind.closeNeutral:
      return ReceivedRefused(a.reason);
    case ChallengeActionKind.retryNewRequest:
      return ReceivedRetry(a.reason, newRequest: true);
    case ChallengeActionKind.retrySameRequest:
    case ChallengeActionKind.redoReceived: // already doing `received`
      return ReceivedRetry(
        a.reason,
        retryAfter: a.retryAfter,
        exactRetryAfter: a.exactRetryAfter,
      );
  }
}

abstract class ChallengeTransport {
  /// POST `/challenge/{challenge_id}/received` with [requestId]. Must throw
  /// nothing: map every failure to a [ReceivedOutcome].
  Future<ReceivedOutcome> sendReceived(ChallengeJob job, String requestId);
}

class ChallengeQueueWorker {
  ChallengeQueueWorker({
    required this.store,
    required this.transport,
    required this.owner,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    // The worker makes HTTP calls. Over a transaction it would hold the DB lock
    // across the network and lose the stored request id on rollback.
    if (store.ex is Transaction) {
      throw ArgumentError.value(
        store,
        'store',
        'ChallengeQueueWorker needs a Database-backed store, not a Transaction',
      );
    }
  }

  final ChallengeStore store;
  final ChallengeTransport transport;
  final String owner;
  final DateTime Function() _clock;
  bool _running = false;

  /// Process every due row once. Re-entrant calls return 0 immediately.
  Future<int> runDue() async {
    if (_running) return 0;
    _running = true;
    var handled = 0;
    try {
      while (true) {
        final job = await store.claim(
          owner: owner,
          now: _clock(),
          // The signed response (responsePending) is stage 2.
          states: const {ChallengeQueueState.receivedPending},
        );
        if (job == null) break;
        handled++;
        await _handle(job);
      }
    } finally {
      _running = false;
    }
    return handled;
  }

  Future<void> _handle(ChallengeJob job) async {
    final requestId = await store.ensureReceivedRequestId(job);
    if (requestId == null) return; // fenced out
    ReceivedOutcome outcome;
    try {
      outcome = await transport.sendReceived(job, requestId);
    } catch (_) {
      outcome = const ReceivedRetry('transport_exception');
    }
    final now = _clock();
    switch (outcome) {
      case ReceivedAck(:final finalized, outcome: final o):
        await store.markReceived(
          job,
          finalized: finalized,
          outcome: o,
          now: now,
        );
      case ReceivedRetry(
        :final reason,
        :final retryAfter,
        :final newRequest,
        :final exactRetryAfter,
      ):
        if (newRequest && job.requestResets >= challengeMaxRequestResets) {
          await store.close(
            job,
            state: ChallengeQueueState.abandoned,
            now: now,
            reason: 'request_reset_limit:$reason',
          );
          return;
        }
        final floor = retryAfter == null ? null : now.add(retryAfter);
        final base = now.add(challengeReceivedBackoff(job.receivedFailures));
        final DateTime at;
        if (exactRetryAfter && floor != null) {
          at = floor;
        } else {
          at = floor != null && floor.isAfter(base) ? floor : base;
        }
        await store.retryLater(
          job,
          now: now,
          after: at,
          reason: reason,
          newRequest: newRequest,
        );
      case ReceivedAlreadyFinal(:final reason):
        await store.close(
          job,
          state: ChallengeQueueState.finalized,
          now: now,
          reason: reason,
        );
      case ReceivedRefused(:final reason):
        await store.close(
          job,
          state: ChallengeQueueState.abandoned,
          now: now,
          reason: reason,
        );
    }
  }
}
