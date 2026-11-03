/// Dedicated challenge queue worker (plan §7 W2, stage 1: the `received` step).
///
/// The worker only talks to a [ChallengeTransport]. It does not import or call
/// the uploader, so an upload can never be re-entered from here. Failures are
/// typed; none of them can become a mismatch (the client has no such verdict,
/// only the server's comparator does).
library;

import 'package:sqflite/sqflite.dart' show Transaction;
import '../auth/authorized_sql.dart' as auth;

import 'challenge_errors.dart';
import 'challenge_gate.dart';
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

/// The run cannot continue for this row right now for a reason that is neither
/// the server's nor the row's fault (the signed-in account is not the row's
/// account, or the credential changed while it was being obtained). The row is
/// handed back without counting a failure.
class ReceivedYield extends ReceivedOutcome {
  const ReceivedYield(this.reason, {this.after});
  final String reason;
  final Duration? after;
}

/// The local deadline passed before the call could be made (no HTTP sent).
class ReceivedExpired extends ReceivedOutcome {
  const ReceivedExpired();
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
    required this.writeRunner,
    required this.transport,
    required this.owner,
    DateTime Function()? clock,
    this.gate,
    this.currentAccount,
    this.fence,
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
  final auth.UnitSqlRunner writeRunner;

  Future<T> _mutate<T>(Future<T> Function(ChallengeStore) action) async {
    try {
      return await writeRunner<T>((tx, wc) async {
        final session = auth.UnitAuthSession.current;
        if (session == null) {
          auth.AuthSqlInvocation.deny(
            const auth.AuthStale('unit_execution_required'),
          );
        }
        await session.requireInTx(tx, wc);
        return action(ChallengeStore(tx, store.scope));
      });
    } on auth.AuthBusinessWriteDeclined {
      if (T == bool) {
        return false as T;
      } // exact business CAS decline, AFTER rollback/Close
      rethrow;
    }
  }

  final ChallengeTransport transport;
  final String owner;
  final DateTime Function() _clock;

  /// Storage-wait gate (design v4/v5). Null keeps the pre-M1e behaviour.
  final ChallengeStorageGate? gate;

  /// The account that is signed in right now (null when nobody is). Rows of
  /// another account are yielded, not sent (design v2 §3 / I-E6, B2).
  final Future<String?> Function()? currentAccount;

  /// Called before each claim; false stops the run (a unit fence from the
  /// caller, so a revoked run does not keep claiming rows).
  final Future<bool> Function()? fence;
  bool _running = false;

  /// Process every due row once. Re-entrant calls return 0 immediately.
  Future<int> runDue() async => (await run()).handled;

  /// Like [runDue] but reports a storage-wait gate and storage failures.
  Future<DueResult> run() async {
    requireChallengeUnitBody(store.ex, store.scope);
    if (_running) {
      return const DueResult(handled: 0);
    }
    final g = gate;
    final entry = g?.activeNotBefore(_clock());
    if (entry != null) return DueResult(handled: 0, gatedUntil: entry);
    _running = true;
    var handled = 0;
    try {
      try {
        await _mutate<void>((sql) => ChallengeStore.initialize(sql.ex));
      } catch (e, st) {
        rethrowSqlAuthorityFailure(e, st);
        return DueResult(
          handled: 0,
          gatedUntil: g?.recordFailure(_clock()),
          storageWait: true,
        );
      }
      while (true) {
        if (fence != null && !await fence!()) break;
        final ChallengeJob? job;
        try {
          job = await _mutate(
            (sql) => sql.claim(
              owner: owner,
              now: _clock(),
              // The signed response (responsePending) is stage 2.
              states: const {ChallengeQueueState.receivedPending},
            ),
          );
        } catch (e, st) {
          rethrowSqlAuthorityFailure(e, st);
          final until = g?.recordFailure(_clock());
          return DueResult(
            handled: handled,
            gatedUntil: until,
            storageWait: true,
          );
        }
        if (job == null) break;
        handled++;
        final token = g?.writeToken();
        try {
          await _handle(job);
          if (g != null && token != null) g.recordWriteSuccess(token);
        } catch (e, st) {
          rethrowSqlAuthorityFailure(e, st);
          final until = g?.recordFailure(_clock());
          return DueResult(
            handled: handled,
            gatedUntil: until,
            storageWait: true,
          );
        }
      }
    } finally {
      _running = false;
    }
    return DueResult(handled: handled);
  }

  Future<void> _handle(ChallengeJob job) async {
    // B1: past the local deadline nothing is sent.
    if (!job.challenge.expiresAt.isAfter(_clock().toUtc())) {
      await _mutate(
        (sql) => sql.close(
          job,
          state: ChallengeQueueState.expired,
          now: _clock(),
          reason: 'expired_before_send',
        ),
      );
      return;
    }
    // B2: another account's row is not sent with this account's credential.
    final who = currentAccount;
    if (who != null) {
      final current = await who();
      if (current != job.challenge.accountId) {
        await _mutate(
          (sql) => sql.yieldRow(
            job,
            now: _clock(),
            after: _clock().add(const Duration(minutes: 1)),
            reason: 'account_changed',
          ),
        );
        return;
      }
    }
    final requestId = await _mutate((sql) => sql.ensureReceivedRequestId(job));
    if (requestId == null) return; // fenced out
    ReceivedOutcome outcome;
    try {
      outcome = await transport.sendReceived(job, requestId);
    } catch (_) {
      outcome = const ReceivedRetry('transport_exception');
    }
    final now = _clock();
    switch (outcome) {
      case ReceivedYield(:final reason, :final after):
        await _mutate(
          (sql) => sql.yieldRow(
            job,
            now: now,
            after: now.add(after ?? const Duration(minutes: 1)),
            reason: reason,
          ),
        );
      case ReceivedExpired():
        await _mutate(
          (sql) => sql.close(
            job,
            state: ChallengeQueueState.expired,
            now: now,
            reason: 'expired_before_send',
          ),
        );
      case ReceivedAck(:final finalized, outcome: final o):
        await _mutate(
          (sql) =>
              sql.markReceived(job, finalized: finalized, outcome: o, now: now),
        );
      case ReceivedRetry(
        :final reason,
        :final retryAfter,
        :final newRequest,
        :final exactRetryAfter,
      ):
        if (newRequest && job.requestResets >= challengeMaxRequestResets) {
          await _mutate(
            (sql) => sql.close(
              job,
              state: ChallengeQueueState.abandoned,
              now: now,
              reason: 'request_reset_limit:$reason',
            ),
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
        await _mutate(
          (sql) => sql.retryLater(
            job,
            now: now,
            after: at,
            reason: reason,
            newRequest: newRequest,
          ),
        );
      case ReceivedAlreadyFinal(:final reason):
        await _mutate(
          (sql) => sql.close(
            job,
            state: ChallengeQueueState.finalized,
            now: now,
            reason: reason,
          ),
        );
      case ReceivedRefused(:final reason):
        await _mutate(
          (sql) => sql.close(
            job,
            state: ChallengeQueueState.abandoned,
            now: now,
            reason: reason,
          ),
        );
    }
  }
}

/// Result of one worker run. [gatedUntil] is set when the entry was blocked by
/// the storage-wait gate (nothing read or written) or a storage failure raised
/// it; [storageWait] is true for the latter.
class DueResult {
  const DueResult({
    required this.handled,
    this.gatedUntil,
    this.storageWait = false,
  });
  final int handled;
  final DateTime? gatedUntil;
  final bool storageWait;
}
