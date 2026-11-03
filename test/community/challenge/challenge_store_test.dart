// 합성 corpus 기준. 실제 포털 golden corpus가 아니다.
import '../../support/algorithm_sql_runner.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/challenge/challenge_models.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const cid = '11111111-1111-4111-8111-111111111111';
final t0 = DateTime.utc(2026, 11, 1, 3);

Map<String, Object?> challengeJson({String id = cid, String nonce = 'n1'}) => {
  'id': id,
  'account_id': '22222222-2222-4222-8222-222222222222',
  'dataset_key': 'a' * 64,
  'connection_id': '33333333-3333-4333-8333-333333333333',
  'key_id': '44444444-4444-4444-8444-444444444444',
  'targets': [
    {'source_report_key': 'b' * 64, 'baseline_revision': 2},
  ],
  'comparator_version': 'community-v3-comparator-1',
  'issued_at': '2026-11-01T03:00:00Z',
  'expires_at': '2026-11-01T04:00:00Z',
  'nonce': nonce,
  'policy_epoch': 1,
  'mode': 'observe',
  'score_generation': 1,
};

Map<String, Object?> ackWith(Object? challenge) => {
  'protocol': 3,
  'request_id': '55555555-5555-4555-8555-555555555555',
  'results': <Object?>[],
  'challenge': challenge,
};

void main() {
  sqfliteFfiInit();
  late Directory dir;
  late Database db;
  late ChallengeStore store;
  late String path;

  Future<void> open() async {
    db = await databaseFactoryFfi.openDatabase(path);
    await ChallengeStore.initialize(db);
    store = ChallengeStore(db, 's');
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('challenge_store_');
    path = '${dir.path}/c.db';
    await open();
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  Future<EnqueueResult> enqueue({Map<String, Object?>? c}) =>
      store.enqueueFromAck(
        uploadRequestId: 'up1',
        ack: ackWith(c ?? challengeJson()),
        now: t0,
      );

  group('ACK parsing', () {
    test('null, absent and broken challenge blocks', () {
      expect(parseAckChallenge(ackWith(null)), isA<ChallengeAckNone>());
      expect(parseAckChallenge({}), isA<ChallengeAckMalformed>());
      expect(parseAckChallenge(ackWith('x')), isA<ChallengeAckMalformed>());
      final bad = challengeJson()..['targets'] = <Object?>[];
      expect(parseAckChallenge(ackWith(bad)), isA<ChallengeAckMalformed>());
      final dup = challengeJson()
        ..['targets'] = [
          {'source_report_key': 'b' * 64, 'baseline_revision': 1},
          {'source_report_key': 'b' * 64, 'baseline_revision': 1},
        ];
      expect(parseAckChallenge(ackWith(dup)), isA<ChallengeAckMalformed>());
      final badTime = challengeJson()..['expires_at'] = '2026-11-01 04:00';
      expect(parseAckChallenge(ackWith(badTime)), isA<ChallengeAckMalformed>());
    });
  });

  group('store', () {
    test(
      'ACK and challenge survive closing and reopening the database',
      () async {
        expect(await enqueue(), isA<Enqueued>());
        await db.close();
        await open();
        final job = (await store.get(cid))!;
        expect(job.state, ChallengeQueueState.receivedPending);
        expect(job.uploadRequestId, 'up1');
        expect(job.ack['request_id'], '55555555-5555-4555-8555-555555555555');
        expect(job.challenge.targets.single.baselineRevision, 2);
        expect(job.challenge.expiresAt, DateTime.utc(2026, 11, 1, 4));
      },
    );

    test('ACK replay is idempotent; changed content is a conflict', () async {
      await enqueue();
      expect(await enqueue(), isA<AlreadyEnqueued>());
      final r = await enqueue(c: challengeJson(nonce: 'other'));
      expect(r, isA<EnqueueConflict>());
      expect((await store.all()).single.challenge.nonce, 'n1');
    });

    test('no-challenge and unusable ACKs store nothing', () async {
      expect(
        await store.enqueueFromAck(
          uploadRequestId: 'u',
          ack: ackWith(null),
          now: t0,
        ),
        isA<NoChallenge>(),
      );
      expect(await enqueue(c: {'id': 'x'}), isA<UnusableChallenge>());
      expect(await store.all(), isEmpty);
    });

    test('scopes do not see each other', () async {
      await enqueue();
      final other = ChallengeStore(db, 'other');
      expect(await other.all(), isEmpty);
      expect(await other.claim(owner: 'w', now: t0), isNull);
    });

    test('enqueue joins an outer transaction and rolls back with it', () async {
      await expectLater(
        db.transaction((txn) async {
          final inTxn = ChallengeStore(txn, 's');
          await inTxn.enqueueFromAck(
            uploadRequestId: 'up1',
            ack: ackWith(challengeJson()),
            now: t0,
          );
          expect(await inTxn.get(cid), isNotNull); // visible inside
          throw StateError('upload failed after challenge write');
        }),
        throwsStateError,
      );
      expect(await store.all(), isEmpty);
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('committed transaction keeps the row (no ffi deadlock)', () async {
      await db.transaction((txn) async {
        final inTxn = ChallengeStore(txn, 's');
        await inTxn.enqueueFromAck(
          uploadRequestId: 'up1',
          ack: ackWith(challengeJson()),
          now: t0,
        );
        final job = await inTxn.claim(owner: 'a', now: t0);
        expect(job!.epoch, 1);
        expect(await inTxn.nextDue(), isNotNull);
      });
      expect((await store.all()).single.owner, 'a');
    }, timeout: const Timeout(Duration(seconds: 10)));

    test(
      'claim: one owner wins, leases expire, epoch fences the loser',
      () async {
        await enqueue();
        final a = (await store.claim(owner: 'a', now: t0))!;
        expect(a.epoch, 1);
        expect(await store.claim(owner: 'b', now: t0), isNull); // leased
        final later = t0.add(
          challengeLeaseDuration + const Duration(seconds: 1),
        );
        final b = (await store.claim(owner: 'b', now: later))!;
        expect(b.epoch, 2);
        expect(b.owner, 'b');
        // The stale owner can no longer change anything.
        expect(
          await store.markReceived(
            a,
            finalized: false,
            outcome: null,
            now: later,
          ),
          isFalse,
        );
        expect(await store.retryLater(a, now: later), isFalse);
        expect(
          await store.close(
            a,
            state: ChallengeQueueState.abandoned,
            now: later,
          ),
          isFalse,
        );
        expect(await store.ensureReceivedRequestId(a), isNull);
        expect(
          (await store.get(cid))!.state,
          ChallengeQueueState.receivedPending,
        );
        expect(
          await store.markReceived(
            b,
            finalized: false,
            outcome: null,
            now: later,
          ),
          isTrue,
        );
      },
    );

    test('same owner re-claiming also bumps the epoch', () async {
      await enqueue();
      final a1 = (await store.claim(owner: 'a', now: t0))!;
      final a2 = (await store.claim(
        owner: 'a',
        now: t0.add(const Duration(minutes: 3)),
      ))!;
      expect(a2.epoch, a1.epoch + 1);
      expect(
        await store.markReceived(a1, finalized: false, outcome: null, now: t0),
        isFalse,
      );
    });

    test('received request id is fixed once and survives reopen', () async {
      await enqueue();
      final a = (await store.claim(owner: 'a', now: t0))!;
      final id1 = (await store.ensureReceivedRequestId(a))!;
      expect(await store.ensureReceivedRequestId(a), id1);
      await store.retryLater(a, now: t0);
      await db.close();
      await open();
      final b = (await store.claim(
        owner: 'b',
        now: t0.add(challengeRetryInterval),
      ))!;
      expect(await store.ensureReceivedRequestId(b), id1);
    });

    test(
      'received backoff is 1,2,4,8 then 15 minutes, never earlier',
      () async {
        expect(
          [for (var n = 0; n < 7; n++) challengeReceivedBackoff(n).inMinutes],
          [1, 2, 4, 8, 15, 15, 15],
        );
        await enqueue();
        var now = t0;
        for (final wait in [1, 2, 4]) {
          final a = (await store.claim(owner: 'a', now: now))!;
          await store.retryLater(a, now: now, reason: 'network');
          expect(
            await store.claim(
              owner: 'a',
              now: now.add(
                Duration(minutes: wait) - const Duration(seconds: 1),
              ),
            ),
            isNull,
          );
          now = now.add(Duration(minutes: wait));
        }
        final again = await store.claim(owner: 'a', now: now);
        expect(again!.lastError, 'network');
        expect(again.receivedFailures, 3);
        expect(await store.nextDue(), isNotNull);
      },
    );

    test('attempt schedule is issue + 0/15/30/45 minutes', () async {
      await enqueue();
      final c = (await store.get(cid))!.challenge;
      expect(challengeAttemptNotBefore(c, 0), c.issuedAt);
      expect(
        challengeAttemptNotBefore(c, 3),
        c.issuedAt.add(const Duration(minutes: 45)),
      );
      expect(() => challengeAttemptNotBefore(c, 4), throwsRangeError);
    });

    test('rows past the deadline expire and are never claimed', () async {
      await enqueue();
      final late = DateTime.utc(2026, 11, 1, 4, 0, 1);
      expect(await store.claim(owner: 'a', now: late), isNull);
      expect((await store.get(cid))!.state, ChallengeQueueState.expired);
      expect(await store.nextDue(), isNull);
    });
  });

  group('worker', () {
    final clock = [t0];
    DateTime now() => clock.single;
    setUp(() => clock[0] = t0);

    ChallengeQueueWorker worker(ChallengeTransport t, [String owner = 'w']) =>
        ChallengeQueueWorker(
          writeRunner: algorithmSqlRunner((store).ex),
          store: store,
          transport: t,
          owner: owner,
          clock: now,
        );

    test('lost response: the retry resends the same request id', () async {
      await enqueue();
      final seen = <String>[];
      final lost = _Transport((job, id) {
        seen.add(id);
        return seen.length == 1
            ? const ReceivedRetry('network')
            : const ReceivedAck(finalized: false, outcome: null);
      });
      expect(await worker(lost).runDue(), 1);
      clock[0] = t0.add(challengeRetryInterval);
      expect(await worker(lost).runDue(), 1);
      expect(seen.length, 2);
      expect(seen[0], seen[1]);
      final job = (await store.get(cid))!;
      expect(job.state, ChallengeQueueState.responsePending);
      expect(job.finalized, isFalse);
    });

    test('a crash between send and bookkeeping replays the same id', () async {
      await enqueue();
      final seen = <String>[];
      // Owner A sends, then dies (lease never released).
      final a = (await store.claim(owner: 'a', now: now()))!;
      seen.add((await store.ensureReceivedRequestId(a))!);
      clock[0] = t0.add(challengeLeaseDuration + const Duration(seconds: 1));
      await worker(
        _Transport((j, id) {
          seen.add(id);
          return const ReceivedAck(finalized: false, outcome: null);
        }),
        'b',
      ).runDue();
      expect(seen.toSet().length, 1);
    });

    test('finalized ACK closes the row with the server outcome', () async {
      await enqueue();
      await worker(
        _Transport(
          (j, i) => const ReceivedAck(finalized: true, outcome: 'passed'),
        ),
      ).runDue();
      final job = (await store.get(cid))!;
      expect(job.state, ChallengeQueueState.finalized);
      expect(job.outcome, 'passed');
    });

    test(
      'every failure stays neutral: retry or abandon, never an outcome',
      () async {
        await enqueue();
        final reasons = ['404', 'login'];
        for (final reason in reasons) {
          await worker(_Transport((j, i) => ReceivedRetry(reason))).runDue();
          clock[0] = clock.single.add(challengeRetryInterval);
          final job = (await store.get(cid))!;
          expect(job.state, ChallengeQueueState.receivedPending);
          expect(job.outcome, isNull);
          expect(job.lastError, reason);
        }
        await worker(_Transport((j, i) => throw StateError('boom'))).runDue();
        expect((await store.get(cid))!.lastError, 'transport_exception');
        clock[0] = clock.single.add(challengeRetryInterval);
        await worker(
          _Transport((j, i) => const ReceivedRefused('challenge_unknown')),
        ).runDue();
        final job = (await store.get(cid))!;
        expect(job.state, ChallengeQueueState.abandoned);
        expect(job.outcome, isNull);
        expect(job.lastError, 'challenge_unknown');
        expect(job.finalized, isFalse);
      },
    );

    test('server retry-after only lengthens the backoff', () async {
      await enqueue();
      await worker(
        _Transport(
          (j, i) => const ReceivedRetry('x', retryAfter: Duration(minutes: 40)),
        ),
      ).runDue();
      expect(
        (await store.get(cid))!.nextDue,
        t0.add(const Duration(minutes: 40)),
      );
      clock[0] = t0.add(const Duration(minutes: 41));
      await worker(
        _Transport(
          (j, i) => const ReceivedRetry('x', retryAfter: Duration(seconds: 5)),
        ),
      ).runDue();
      // backoff for the 2nd failure is 2 minutes, longer than 5 seconds
      expect(
        (await store.get(cid))!.nextDue,
        clock.single.add(const Duration(minutes: 2)),
      );
    });

    test(
      'retry_too_early is followed exactly, with no 15 minute floor',
      () async {
        await enqueue();
        await worker(
          _Transport(
            (j, i) => const ReceivedRetry(
              'retry_too_early',
              retryAfter: Duration(seconds: 10),
              exactRetryAfter: true,
            ),
          ),
        ).runDue();
        expect(
          (await store.get(cid))!.nextDue,
          t0.add(const Duration(seconds: 10)),
        );
      },
    );

    test(
      'new-request restarts are capped, then the row closes neutral',
      () async {
        await enqueue();
        var now = t0;
        final reset = _Transport(
          (j, i) =>
              const ReceivedRetry('context_receipt_invalid', newRequest: true),
        );
        for (var n = 0; n < challengeMaxRequestResets; n++) {
          await ChallengeQueueWorker(
            writeRunner: algorithmSqlRunner((store).ex),
            store: store,
            transport: reset,
            owner: 'w',
            clock: () => now,
          ).runDue();
          now = now.add(const Duration(minutes: 15));
          expect((await store.get(cid))!.requestResets, n + 1);
        }
        await ChallengeQueueWorker(
          writeRunner: algorithmSqlRunner((store).ex),
          store: store,
          transport: reset,
          owner: 'w',
          clock: () => now,
        ).runDue();
        final job = (await store.get(cid))!;
        expect(job.state, ChallengeQueueState.abandoned);
        expect(job.lastError, startsWith('request_reset_limit'));
        expect(job.outcome, isNull);
      },
    );

    test('already-final error closes as finalized without a receipt', () async {
      await enqueue();
      await worker(
        _Transport((j, i) => const ReceivedAlreadyFinal('challenge_finalized')),
      ).runDue();
      final job = (await store.get(cid))!;
      expect(job.state, ChallengeQueueState.finalized);
      expect(job.finalized, isFalse); // we never saw a server outcome
      expect(job.outcome, isNull);
      expect(job.lastError, 'challenge_finalized');
    });

    test('a worker cannot be built over a transaction', () async {
      await db.transaction((txn) async {
        expect(
          () => ChallengeQueueWorker(
            writeRunner: algorithmSqlRunner((ChallengeStore(txn, 's')).ex),
            store: ChallengeStore(txn, 's'),
            transport: _Transport((j, i) => const ReceivedRetry('x')),
            owner: 'w',
          ),
          throwsArgumentError,
        );
      });
    });

    test('a second runDue while one is running does nothing', () async {
      await enqueue();
      final gate = Completer<ReceivedOutcome>();
      final slow = _Transport.async((j, i) => gate.future);
      final w = worker(slow);
      final first = w.runDue();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await w.runDue(), 0);
      gate.complete(const ReceivedAck(finalized: false, outcome: null));
      expect(await first, 1);
    });

    test('the worker never reaches the uploader (source guard)', () {
      for (final f in Directory('lib/community/challenge').listSync()) {
        if (f is! File) continue;
        final src = f.readAsStringSync();
        expect(src, isNot(contains('upload.dart')), reason: f.path);
        expect(src, isNot(contains('app_runtime.dart')), reason: f.path);
      }
    });
  });
}

class _Transport implements ChallengeTransport {
  _Transport(ReceivedOutcome Function(ChallengeJob, String) f)
    : _f = ((j, i) async => f(j, i));
  _Transport.async(this._f);
  final Future<ReceivedOutcome> Function(ChallengeJob, String) _f;
  @override
  Future<ReceivedOutcome> sendReceived(ChallengeJob job, String requestId) =>
      _f(job, requestId);
}
