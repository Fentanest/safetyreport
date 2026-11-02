/// Durable ACK + challenge store and its dedicated queue (plan §7 W2).
///
/// Every method works on the [DatabaseExecutor] given to the constructor. To
/// join an outer sqflite transaction (R9) construct the store over the `txn`
/// the transaction callback receives; never call the `Database` again from
/// inside that callback, it would wait for the transaction forever. No method
/// opens its own transaction: each state change is one conditional statement,
/// so the store is safe both inside and outside a transaction.
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../community_store.dart' show newUuidV4;
import 'challenge_models.dart';

/// Gap between retries of a retryable failure (and the spacing of signed
/// response attempts 1..3 after issuance).
const challengeRetryInterval = Duration(minutes: 15);

/// `received` is idempotent and light, so a failed call backs off briefly
/// (1, 2, 4, 8 minutes, then 15) instead of spending the one hour response
/// window on 15 minute gaps. The 15 minute gap belongs to signed response
/// attempts (server `095905:703`), see [challengeAttemptNotBefore].
Duration challengeReceivedBackoff(int failures) {
  if (failures < 0) failures = 0;
  final minutes = failures >= 4 ? 15 : (1 << failures);
  final d = Duration(minutes: minutes);
  return d > challengeRetryInterval ? challengeRetryInterval : d;
}

/// How many times one challenge may restart with a fresh request id.
const challengeMaxRequestResets = 3;

/// Lease an owner holds on a claimed row.
const challengeLeaseDuration = Duration(minutes: 2);

/// Signed response attempts are 0..3 (`challenge-response.schema.json`).
const challengeMaxAttempt = 3;

enum ChallengeQueueState {
  /// ACK stored, `/challenge/{id}/received` not confirmed yet.
  receivedPending,

  /// Receipt confirmed, signed response still to be produced (stage 2).
  responsePending,

  /// Server said the challenge is finalized.
  finalized,

  /// Deadline passed locally; nothing more is sent.
  expired,

  /// Terminal server/local refusal. Carries no score meaning.
  abandoned,
}

ChallengeQueueState _state(String v) =>
    ChallengeQueueState.values.firstWhere((s) => s.name == v);

/// Time of signed response [attempt] (0..3): immediately, then issue+15/30/45m.
DateTime challengeAttemptNotBefore(IssuedChallenge c, int attempt) {
  if (attempt < 0 || attempt > challengeMaxAttempt) {
    throw RangeError.range(attempt, 0, challengeMaxAttempt, 'attempt');
  }
  return c.issuedAt.add(challengeRetryInterval * attempt);
}

class ChallengeJob {
  const ChallengeJob({
    required this.scope,
    required this.challenge,
    required this.uploadRequestId,
    required this.ack,
    required this.state,
    required this.receivedRequestId,
    required this.attempt,
    required this.nextDue,
    required this.owner,
    required this.epoch,
    required this.finalized,
    required this.outcome,
    required this.lastError,
    required this.receivedFailures,
    required this.requestResets,
  });

  final String scope, uploadRequestId;
  final IssuedChallenge challenge;
  final Map<String, Object?> ack;
  final ChallengeQueueState state;

  /// Fixed before the first `received` call so a lost response is replayed
  /// with the same request id (server answers with the same ACK).
  final String? receivedRequestId;
  final int attempt;
  final DateTime nextDue;
  final String? owner, outcome, lastError;
  final int epoch;
  final bool finalized;

  /// Failed `received` calls so far (drives [challengeReceivedBackoff]).
  final int receivedFailures;

  /// Restarts with a new request id so far (bounded by
  /// [challengeMaxRequestResets]).
  final int requestResets;

  String get id => challenge.id;
}

sealed class EnqueueResult {
  const EnqueueResult();
}

class Enqueued extends EnqueueResult {
  const Enqueued(this.job);
  final ChallengeJob job;
}

/// Same challenge id already stored with identical content (ACK replay).
class AlreadyEnqueued extends EnqueueResult {
  const AlreadyEnqueued(this.job);
  final ChallengeJob job;
}

/// Same id, different content. The stored row is kept; this is a fault to log.
class EnqueueConflict extends EnqueueResult {
  const EnqueueConflict(this.job);
  final ChallengeJob job;
}

class NoChallenge extends EnqueueResult {
  const NoChallenge();
}

class UnusableChallenge extends EnqueueResult {
  const UnusableChallenge(this.reason);
  final String reason;
}

class ChallengeStore {
  ChallengeStore(this.ex, this.scope);
  final DatabaseExecutor ex;
  final String scope;

  static const _table = 'v3_challenge_queue';

  static Future<void> initialize(DatabaseExecutor ex) async {
    await ex.execute(
      'CREATE TABLE IF NOT EXISTS $_table('
      'scope TEXT NOT NULL,challenge_id TEXT NOT NULL,'
      'upload_request_id TEXT NOT NULL,challenge TEXT NOT NULL,ack TEXT NOT NULL,'
      'state TEXT NOT NULL,received_request_id TEXT,'
      'attempt INTEGER NOT NULL DEFAULT 0,next_due_ms INTEGER NOT NULL,'
      'expires_ms INTEGER NOT NULL,owner TEXT,'
      'epoch INTEGER NOT NULL DEFAULT 0,lease_until_ms INTEGER NOT NULL DEFAULT 0,'
      'outcome TEXT,finalized INTEGER NOT NULL DEFAULT 0,last_error TEXT,'
      'received_failures INTEGER NOT NULL DEFAULT 0,'
      'request_resets INTEGER NOT NULL DEFAULT 0,'
      'created_ms INTEGER NOT NULL,updated_ms INTEGER NOT NULL,'
      'PRIMARY KEY(scope,challenge_id))',
    );
    await ex.execute(
      'CREATE INDEX IF NOT EXISTS ${_table}_due ON $_table(scope,state,next_due_ms)',
    );
  }

  /// Persist the whole upload ACK with its challenge. Call it in the same
  /// transaction that stores the ACK itself so both land or neither does (that
  /// atomicity belongs to the integration step; this method is the join point).
  Future<EnqueueResult> enqueueFromAck({
    required String uploadRequestId,
    required Map<String, Object?> ack,
    required DateTime now,
  }) async {
    final parsed = parseAckChallenge(ack);
    switch (parsed) {
      case ChallengeAckNone():
        return const NoChallenge();
      case ChallengeAckMalformed(:final reason):
        return UnusableChallenge(reason);
      case ChallengeAckIssued(:final challenge):
        final existing = await get(challenge.id);
        final text = jsonEncode(challenge.toJson());
        if (existing != null) {
          return jsonEncode(existing.challenge.toJson()) == text
              ? AlreadyEnqueued(existing)
              : EnqueueConflict(existing);
        }
        final ms = now.toUtc().millisecondsSinceEpoch;
        await ex.insert(_table, {
          'scope': scope,
          'challenge_id': challenge.id,
          'upload_request_id': uploadRequestId,
          'challenge': text,
          'ack': jsonEncode(ack),
          'state': ChallengeQueueState.receivedPending.name,
          'next_due_ms': ms,
          'expires_ms': challenge.expiresAt.millisecondsSinceEpoch,
          'created_ms': ms,
          'updated_ms': ms,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        return Enqueued((await get(challenge.id))!);
    }
  }

  Future<ChallengeJob?> get(String challengeId) async {
    final rows = await ex.query(
      _table,
      where: 'scope=? AND challenge_id=?',
      whereArgs: [scope, challengeId],
    );
    return rows.isEmpty ? null : _job(rows.single);
  }

  Future<List<ChallengeJob>> all() async => [
    for (final r in await ex.query(
      _table,
      where: 'scope=?',
      whereArgs: [scope],
      orderBy: 'created_ms,challenge_id',
    ))
      _job(r),
  ];

  /// Earliest time any open row needs work, for the scheduler.
  Future<DateTime?> nextDue() async {
    final rows = await ex.rawQuery(
      'SELECT MIN(next_due_ms) m FROM $_table WHERE scope=? AND state IN (?,?)',
      [
        scope,
        ChallengeQueueState.receivedPending.name,
        ChallengeQueueState.responsePending.name,
      ],
    );
    final m = rows.single['m'] as int?;
    return m == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(m, isUtc: true);
  }

  /// Earliest time a `receivedPending` row can be worked (M1e design v2 §4).
  /// Per row: `max(next_due_ms, lease_until_ms)`; an already expired row counts
  /// as "now" (one `runDue` call marks it). `responsePending`, `finalized`,
  /// `expired` and `abandoned` rows are **not** included: this worker cannot
  /// process them, so counting them would re-schedule forever (I-E21). Use this
  /// instead of [nextDue] in product wiring.
  Future<DateTime?> nextReceivedDue(DateTime now) async {
    final nowMs = now.toUtc().millisecondsSinceEpoch;
    final rows = await ex.rawQuery(
      'SELECT MIN(CASE WHEN expires_ms<=? THEN ? '
      'WHEN next_due_ms>lease_until_ms THEN next_due_ms ELSE lease_until_ms END) m '
      'FROM $_table WHERE scope=? AND state=?',
      [nowMs, nowMs, scope, ChallengeQueueState.receivedPending.name],
    );
    final m = rows.single['m'] as int?;
    return m == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(m, isUtc: true);
  }

  /// Give a claimed row back without counting a failure: the lease is released
  /// and the row comes due at [after]. `received_failures`, `request_resets`
  /// and the stored request id stay as they were (an account switch or a lost
  /// deadline is not the server's fault).
  Future<bool> yieldRow(
    ChallengeJob job, {
    required DateTime now,
    required DateTime after,
    String? reason,
  }) => _fenced(job, now, {
    'next_due_ms': after.toUtc().millisecondsSinceEpoch,
    'last_error': reason,
    'owner': null,
    'lease_until_ms': 0,
  });

  /// Insert a row that is already terminal (`abandoned`/`expired`), used by the
  /// ACK-time join when the challenge cannot or need not be worked. Keeps the
  /// ACK so a later replay finds the id (`AlreadyEnqueued`). Ignored when the
  /// id exists.
  Future<EnqueueResult> enqueueDisposed({
    required String uploadRequestId,
    required Map<String, Object?> ack,
    required IssuedChallenge challenge,
    required ChallengeQueueState state,
    required String reason,
    required DateTime now,
  }) async {
    assert(
      state == ChallengeQueueState.abandoned ||
          state == ChallengeQueueState.expired,
    );
    final ms = now.toUtc().millisecondsSinceEpoch;
    await ex.insert(_table, {
      'scope': scope,
      'challenge_id': challenge.id,
      'upload_request_id': uploadRequestId,
      'challenge': jsonEncode(challenge.toJson()),
      'ack': jsonEncode(ack),
      'state': state.name,
      'next_due_ms': ms,
      'expires_ms': challenge.expiresAt.millisecondsSinceEpoch,
      'last_error': reason,
      'created_ms': ms,
      'updated_ms': ms,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    return Enqueued((await get(challenge.id))!);
  }

  /// Rows past their deadline move to `expired` (nothing is sent for them).
  Future<int> expireOverdue(DateTime now) => ex.update(
    _table,
    {
      'state': ChallengeQueueState.expired.name,
      'owner': null,
      'lease_until_ms': 0,
      'updated_ms': now.toUtc().millisecondsSinceEpoch,
    },
    where: 'scope=? AND state IN (?,?) AND expires_ms<=?',
    whereArgs: [
      scope,
      ChallengeQueueState.receivedPending.name,
      ChallengeQueueState.responsePending.name,
      now.toUtc().millisecondsSinceEpoch,
    ],
  );

  /// Claim the oldest due, unleased row for [owner]. The epoch fence is a
  /// compare-and-set on the previous epoch, so two owners can never both win.
  /// Returns the job with the new epoch, or null.
  Future<ChallengeJob?> claim({
    required String owner,
    required DateTime now,
    Duration lease = challengeLeaseDuration,
    Set<ChallengeQueueState> states = const {
      ChallengeQueueState.receivedPending,
      ChallengeQueueState.responsePending,
    },
  }) async {
    final ms = now.toUtc().millisecondsSinceEpoch;
    final names = [for (final s in states) s.name];
    final marks = List.filled(names.length, '?').join(',');
    await expireOverdue(now);
    final rows = await ex.query(
      _table,
      where:
          'scope=? AND state IN ($marks) AND next_due_ms<=? AND lease_until_ms<=?',
      whereArgs: [scope, ...names, ms, ms],
      orderBy: 'next_due_ms,challenge_id',
      limit: 5,
    );
    for (final r in rows) {
      final won = await ex.update(
        _table,
        {
          'owner': owner,
          'epoch': (r['epoch'] as int) + 1,
          'lease_until_ms': ms + lease.inMilliseconds,
          'updated_ms': ms,
        },
        where:
            'scope=? AND challenge_id=? AND epoch=? AND lease_until_ms<=? '
            'AND state IN ($marks)',
        whereArgs: [scope, r['challenge_id'], r['epoch'], ms, ...names],
      );
      if (won == 1) return get(r['challenge_id'] as String);
    }
    return null;
  }

  /// Fix the request id of the `received` call before it is sent. Idempotent:
  /// returns the stored id on every later call. Fenced like every writer.
  Future<String?> ensureReceivedRequestId(ChallengeJob job) async {
    final current = await get(job.id);
    if (current == null || !_holds(current, job)) return null;
    final existing = current.receivedRequestId;
    if (existing != null) return existing;
    final fresh = newUuidV4();
    final n = await ex.update(
      _table,
      {'received_request_id': fresh},
      where:
          'scope=? AND challenge_id=? AND owner=? AND epoch=? '
          'AND received_request_id IS NULL',
      whereArgs: [scope, job.id, job.owner, job.epoch],
    );
    if (n == 1) return fresh;
    return (await get(job.id))?.receivedRequestId;
  }

  /// `received` confirmed by the server ACK. [finalized]/[outcome] come from
  /// `challenge-ack.schema.json`. Returns false when the fence rejected it.
  Future<bool> markReceived(
    ChallengeJob job, {
    required bool finalized,
    required String? outcome,
    required DateTime now,
  }) => _fenced(job, now, {
    'state':
        (finalized
                ? ChallengeQueueState.finalized
                : ChallengeQueueState.responsePending)
            .name,
    'finalized': finalized ? 1 : 0,
    'outcome': outcome,
    'next_due_ms': now.toUtc().millisecondsSinceEpoch,
    'last_error': null,
    'owner': null,
    'lease_until_ms': 0,
  });

  /// Retryable failure: release the lease and try again at [after] (default
  /// now + [challengeReceivedBackoff] for the failures so far).
  Future<bool> retryLater(
    ChallengeJob job, {
    required DateTime now,
    DateTime? after,
    String? reason,
    bool newRequest = false,
  }) => _fenced(job, now, {
    if (newRequest) 'received_request_id': null,
    'received_failures': job.receivedFailures + 1,
    if (newRequest) 'request_resets': job.requestResets + 1,
    'next_due_ms':
        (after ?? now.add(challengeReceivedBackoff(job.receivedFailures)))
            .toUtc()
            .millisecondsSinceEpoch,
    'last_error': reason,
    'owner': null,
    'lease_until_ms': 0,
  });

  /// Terminal refusal or finalization without a usable response.
  Future<bool> close(
    ChallengeJob job, {
    required ChallengeQueueState state,
    required DateTime now,
    String? reason,
  }) {
    assert(
      state == ChallengeQueueState.finalized ||
          state == ChallengeQueueState.expired ||
          state == ChallengeQueueState.abandoned,
    );
    return _fenced(job, now, {
      'state': state.name,
      'last_error': reason,
      'owner': null,
      'lease_until_ms': 0,
    });
  }

  Future<bool> _fenced(
    ChallengeJob job,
    DateTime now,
    Map<String, Object?> values,
  ) async {
    final n = await ex.update(
      _table,
      {...values, 'updated_ms': now.toUtc().millisecondsSinceEpoch},
      where: 'scope=? AND challenge_id=? AND owner=? AND epoch=?',
      whereArgs: [scope, job.id, job.owner, job.epoch],
    );
    return n == 1;
  }

  bool _holds(ChallengeJob current, ChallengeJob job) =>
      current.owner == job.owner && current.epoch == job.epoch;

  ChallengeJob _job(Map<String, Object?> r) {
    final parsed = parseAckChallenge({
      'challenge': jsonDecode(r['challenge'] as String),
    });
    return ChallengeJob(
      scope: r['scope'] as String,
      challenge: (parsed as ChallengeAckIssued).challenge,
      uploadRequestId: r['upload_request_id'] as String,
      ack: (jsonDecode(r['ack'] as String) as Map).cast<String, Object?>(),
      state: _state(r['state'] as String),
      receivedRequestId: r['received_request_id'] as String?,
      attempt: r['attempt'] as int,
      nextDue: DateTime.fromMillisecondsSinceEpoch(
        r['next_due_ms'] as int,
        isUtc: true,
      ),
      owner: r['owner'] as String?,
      epoch: r['epoch'] as int,
      finalized: (r['finalized'] as int) == 1,
      outcome: r['outcome'] as String?,
      lastError: r['last_error'] as String?,
      receivedFailures: r['received_failures'] as int,
      requestResets: r['request_resets'] as int,
    );
  }
}
