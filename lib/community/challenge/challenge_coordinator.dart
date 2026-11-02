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
  Future<SweepResult> sweep({Future<bool> Function()? fence}) =>
      recovery.sweep(fence: fence);

  /// `max(min(nextReceivedDue, recoveryDue), gate.notBefore)`; null when there
  /// is nothing to do. A storage failure while reading raises the gate and the
  /// returned time is that gate (never null, never "now").
  Future<DateTime?> challengeNextRun() async {
    final now = _clock();
    final nb = gate.activeNotBefore(now);
    if (nb != null) return nb;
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
