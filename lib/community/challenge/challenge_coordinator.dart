/// Public entry points of the challenge unit (M1e design v5 §4, M1f inputs).
///
/// - [runDue]  — the network part (`received`), one bounded pass.
/// - [sweep]   — the local part (stored ACK copies), HTTP 0, callable while the
///   network part is blocked.
/// - [challengeNextRun] — the one value a scheduler needs: the earliest time
///   either part has work, never earlier than the storage-wait gate. Calling the
///   entry points early is harmless (they return a [GatedUntil] bound).
///
/// Nothing here calls the uploader.
library;

import 'dart:async';
import '../auth/authorized_sql.dart' as auth;
import '../auth/product_auth_fence.dart' show authorizedV3State;
import 'challenge_errors.dart';

import 'package:sqflite/sqflite.dart' show Database;

import '../v3/persistence.dart';
import 'challenge_gate.dart';
import 'challenge_join.dart';
import 'challenge_recovery.dart';
import 'challenge_store.dart';
import 'challenge_worker.dart';

class ChallengeCoordinator {
  ChallengeCoordinator({
    required this.db,
    required this.writeRunner,
    required this.scope,
    required this.transport,
    required this.workerOwner,
    required this.state,
    required this.join,
    required this.currentAccount,
    required this.appVersion,
    DateTime Function()? clock,
    ChallengeStorageGate? gate,
  }) : _clock = clock ?? DateTime.now,
       gate = gate ?? ChallengeStorageGate.forDb(db) {
    store = ChallengeStore(db, scope);
    recovery = ChallengeRecovery(
      state: state,
      join: join,
      gate: this.gate,
      appVersion: appVersion,
      clock: _clock,
    );
  }

  final Database db;
  final auth.UnitSqlRunner writeRunner;
  final String scope, workerOwner, appVersion;
  final ChallengeTransport transport;
  final AtomicV3State state;
  final V3ChallengeJoin join;
  final Future<String?> Function() currentAccount;
  final DateTime Function() _clock;
  final ChallengeStorageGate gate;
  late final ChallengeStore store;
  late final ChallengeRecovery recovery;

  /// `received` for every due `receivedPending` row. [fence] false stops the run
  /// before the next claim (a revoked caller keeps no work).
  Future<DueResult> runDue({Future<bool> Function()? fence}) {
    final worker = ChallengeQueueWorker(
      store: store,
      writeRunner: writeRunner,
      transport: transport,
      owner: workerOwner,
      clock: _clock,
      gate: gate,
      currentAccount: currentAccount,
      fence: fence,
    );
    return worker.run();
  }

  /// Local recovery of stored ACK copies; makes no network call.
  Future<SweepResult> sweep({Future<bool> Function()? fence}) async {
    requireChallengeUnitBody(db, scope);
    // Initialization is a separate authorized SQL stage. Never write schema
    // from a constructor/due call or hold its tx while recovering other rows.
    if (gate.activeNotBefore(_clock()) != null) {
      return recovery.sweep(fence: fence);
    }
    // D124: an idle sweep must not open a write. The initialization below is a one-time cost: once the stored
    // sweep state exists AND says there is no work (`done`, or `waiting` with every hold in the future) the
    // tables exist and nothing is due, so return without a write transaction. A read failure or a missing
    // state (never initialized) falls through to the normal path.
    try {
      final stored = await state.read(chsweepKey);
      final st = SweepState.read(stored);
      if (stored != null) {
        final due = await recovery.recoveryDue();
        if (st.phase == SweepPhase.done ||
            (st.phase == SweepPhase.waiting &&
                due != null &&
                due.isAfter(_clock()))) {
          return const SweepResult(processed: 0, hasMore: false);
        }
      }
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      // fall through to the initializing path (it classifies storage failures)
    }
    try {
      await writeRunner<void>((tx, wc) async {
        final session = auth.UnitAuthSession.current;
        if (session == null) {
          auth.AuthSqlInvocation.deny(
            const auth.AuthStale('unit_execution_required'),
          );
        }
        final bound = await authorizedV3State(
          tx: tx,
          writeContext: wc,
          ticket: session.ticket,
          scope: scope,
          transactionCurrent: state is SqlV3State
              ? (state as SqlV3State).transactionCurrent
              : null,
        );
        await bound.initialize();
        await ChallengeStore.initialize(tx);
      });
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return SweepResult(
        processed: 0,
        hasMore: true,
        gatedUntil: gate.recordFailure(_clock()),
        storageWait: true,
      );
    }
    return recovery.sweep(fence: fence);
  }

  /// `max(min(nextReceivedDue, recoveryDue), gate.notBefore)`; null when there
  /// is nothing to do. A storage failure while reading raises the gate and the
  /// returned time is that gate (never null, never "now").
  Future<DateTime?> challengeNextRun() async {
    final now = _clock();
    final nb = gate.activeNotBefore(now);
    if (nb != null) {
      return nb;
    }
    DateTime? received, local;
    try {
      received = await store.nextReceivedDue(now);
    } catch (_) {
      return gate.recordFailure(_clock());
    }
    local = await recovery.recoveryDue();
    final fresh = gate.activeNotBefore(_clock());
    if (fresh != null) return fresh; // recoveryDue hit a storage failure
    DateTime? x;
    for (final t in [received, local]) {
      if (t != null && (x == null || t.isBefore(x))) x = t;
    }
    return x;
  }
}

/// A process-wide hook the upload path notifies after a challenge was queued.
/// The handler (installed by the product wiring or the future M1f scheduler)
/// must run outside the uploader's call stack.
class ChallengeWake {
  static void Function()? handler;
  static void notify() {
    final h = handler;
    if (h == null) return;
    scheduleMicrotask(h);
  }
}
