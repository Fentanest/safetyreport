/// ACK-time join of a challenge with the stored ACK (M1e design v1 §B.3, table A).
///
/// [V3ChallengeJoin.applyAtAckTx] runs **inside the transaction that stores the
/// verified ACK**, so the ACK, its `chdisp` record and the queue row land or
/// roll back together (I-E2/I-E3). A problem with the challenge never blocks
/// the ACK settlement (I-E1): only a failed storage write does, and that rolls
/// the whole transaction back. A state that is not SQL-backed cannot join a
/// queue write and refuses (the caller turns that into a storage wait).
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../v3/persistence.dart';
import 'challenge_disposition.dart';
import 'challenge_entry_fence.dart';
import 'challenge_models.dart';
import 'challenge_store.dart';
import 'challenge_sweep_state.dart';

class V3ChallengeJoin {
  V3ChallengeJoin({
    required this.owner,
    required this.liveContext,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// Account that signed in when this run started (fixed for the run).
  final String? owner;

  /// The live community context read through the **transaction's** executor.
  final Future<Map<String, Object?>?> Function(DatabaseExecutor ex)
  liveContext;
  final DateTime Function() _now;
  bool _wake = false;

  /// True once, after at least one row was queued by this join. The caller wakes
  /// the worker after the upload finished and its lease is released.
  bool takeWake() {
    final v = _wake;
    _wake = false;
    return v;
  }

  /// Apply table A to a **verified** ACK stored under [ackKey]
  /// (`ack:<id>` or `late_ack:<id>:<hash>`).
  Future<Chdisp> applyAtAckTx(
    V3State tx, {
    required Map<String, Object?> ack,
    required Map<String, Object?> body,
    required String ackKey,
  }) async {
    final parsed = parseAckChallenge(ack);
    switch (parsed) {
      case ChallengeAckNone():
        return _put(tx, ackKey, const Chdisp(ChdispKind.none));
      case ChallengeAckMalformed(:final reason):
        return _put(tx, ackKey, Chdisp(ChdispKind.bad, reason: reason));
      case ChallengeAckIssued(:final challenge):
        if (tx is! SqlBacked) {
          // Never settle an ACK that carries a challenge without a queue write.
          throw const V3StorageWait();
        }
        final backed = tx as SqlBacked;
        final store = ChallengeStore(backed.executor, backed.stateScope);
        final existing = await store.get(challenge.id);
        if (existing != null) {
          final same =
              jsonEncode(existing.challenge.toJson()) ==
              jsonEncode(challenge.toJson());
          if (same) {
            return _put(
              tx,
              ackKey,
              Chdisp(ChdispKind.same, id: challenge.id),
            );
          }
          // Existing row is kept untouched; only a digest of the newcomer.
          if (await tx.read(chfaultKey(challenge.id)) == null) {
            await tx.write(chfaultKey(challenge.id), {
              'digest': challengeDigest(challenge.toJson()),
              'at_ms': _now().toUtc().millisecondsSinceEpoch,
            });
          }
          return _put(
            tx,
            ackKey,
            Chdisp(ChdispKind.conflict, id: challenge.id),
          );
        }
        final now = _now();
        final ctx = await liveContext(backed.executor);
        final failure = challengeFenceFailure(
          challenge: challenge,
          requestBody: body,
          liveContext: ctx,
          runOwner: owner,
        );
        final requestId = '${body['request_id']}';
        if (failure != null) {
          await store.enqueueDisposed(
            uploadRequestId: requestId,
            ack: ack,
            challenge: challenge,
            state: ChallengeQueueState.abandoned,
            reason: 'fence:$failure',
            now: now,
          );
          return _put(
            tx,
            ackKey,
            Chdisp(ChdispKind.fence, id: challenge.id, reason: failure),
          );
        }
        if (!challenge.expiresAt.isAfter(now.toUtc())) {
          await store.enqueueDisposed(
            uploadRequestId: requestId,
            ack: ack,
            challenge: challenge,
            state: ChallengeQueueState.expired,
            reason: 'expired_at_ack',
            now: now,
          );
          return _put(
            tx,
            ackKey,
            Chdisp(ChdispKind.expired, id: challenge.id),
          );
        }
        await store.enqueueFromAck(
          uploadRequestId: requestId,
          ack: ack,
          now: now,
        );
        _wake = true;
        return _put(tx, ackKey, Chdisp(ChdispKind.queued, id: challenge.id));
    }
  }

  /// A copy whose ACK did not verify (S4'): never queued. `ack_unknown` waits in
  /// `chhold`; a binding conflict is recorded as untrusted.
  Future<Chdisp> applyUnverified(
    V3State tx, {
    required String ackKey,
    required bool unknownProtocol,
  }) async {
    if (unknownProtocol) {
      final existing = await tx.read(chholdKey(ackKey));
      if (existing == null) {
        await tx.write(
          chholdKey(ackKey),
          Chhold(
            tries: 0,
            nextRetryMs: _now().toUtc().millisecondsSinceEpoch,
            reason: 'ack_unknown',
            appVersion: '',
          ).toJson(),
        );
      }
      // A finished sweep must look at the hold (same transaction).
      await chsweepReopenForHold(tx);
      return const Chdisp(ChdispKind.untrusted, reason: 'ack_unknown');
    }
    return _put(
      tx,
      ackKey,
      const Chdisp(ChdispKind.untrusted, reason: 'ack_conflict'),
    );
  }

  /// S3: a quarantined ACK copy never queues a challenge. Records that it had
  /// one; existing markers/guards/intents are not touched.
  Future<void> recordQuarantined(
    V3State tx,
    String id,
    Map<String, Object?>? ack,
  ) async {
    final had = ack != null && ack['challenge'] != null;
    await writeChdisp(
      tx,
      'qack:$id',
      Chdisp(
        ChdispKind.untrusted,
        reason: had ? 'had_challenge' : 'no_challenge',
      ),
    );
  }

  Future<Chdisp> _put(V3State tx, String ackKey, Chdisp d) async {
    await writeChdisp(tx, ackKey, d);
    return d;
  }
}
