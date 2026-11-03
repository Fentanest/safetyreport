// M1e gate, store additions, worker additions, HTTP transport, due.
import '../../support/algorithm_sql_runner.dart';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/challenge/challenge_coordinator.dart';
import 'package:safetyreport/community/challenge/challenge_gate.dart';
import 'package:safetyreport/community/challenge/challenge_http.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';

import 'm1e_support.dart';

void main() {
  group('storage-wait gate', () {
    test('exponential from failures, never shrinks, read success does not lift',
        () {
      final g = ChallengeStorageGate();
      var now = t0;
      final gaps = <int>[];
      for (var i = 0; i < 6; i++) {
        final until = g.recordFailure(now);
        expect(until.isAfter(now), isTrue);
        gaps.add(until.difference(now).inMinutes);
        now = until; // the window ended
      }
      expect(gaps, [1, 2, 4, 8, 15, 15]);
      final held = g.recordFailure(t0);
      // an active future bound is never shortened by a smaller candidate
      expect(g.recordFailure(t0).isBefore(held), isFalse);
      expect(g.activeNotBefore(t0), isNotNull);
    });
    test('only a write success lifts it', () {
      final g = ChallengeStorageGate()..recordFailure(t0);
      expect(g.activeNotBefore(t0), isNotNull);
      g.recordWriteSuccess(g.writeToken());
      expect(g.activeNotBefore(t0), isNull);
      expect(g.failures, 0);
    });
  });

  group('store additions', () {
    late Harness h;
    setUp(() async => h = await Harness.open());
    tearDown(() => h.close());
    Map<String, Object?> ack() => {'challenge': challengeJson()};

    test('nextReceivedDue ignores responsePending and respects lease', () async {
      await h.store.enqueueFromAck(uploadRequestId: 'r', ack: ack(), now: t0);
      expect(await h.store.nextReceivedDue(t0), t0);
      final job = (await h.store.claim(owner: 'w', now: t0))!;
      expect(
        await h.store.nextReceivedDue(t0),
        t0.add(challengeLeaseDuration),
      );
      await h.store.markReceived(job,
          finalized: false, outcome: null, now: t0);
      expect((await h.store.get(challengeId))!.state,
          ChallengeQueueState.responsePending);
      expect(await h.store.nextReceivedDue(t0), isNull);
      expect(await h.store.nextDue(), isNotNull); // legacy value would loop
    });

    test('yieldRow keeps failure counters and request id', () async {
      await h.store.enqueueFromAck(uploadRequestId: 'r', ack: ack(), now: t0);
      var job = (await h.store.claim(owner: 'w', now: t0))!;
      final rid = await h.store.ensureReceivedRequestId(job);
      expect(
        await h.store.yieldRow(job,
            now: t0, after: t0.add(const Duration(minutes: 1)), reason: 'x'),
        isTrue,
      );
      job = (await h.store.get(challengeId))!;
      expect(job.receivedFailures, 0);
      expect(job.requestResets, 0);
      expect(job.receivedRequestId, rid);
      expect(job.owner, isNull);
    });

    test('enqueueDisposed is ignored when the id exists', () async {
      await h.store.enqueueFromAck(uploadRequestId: 'r', ack: ack(), now: t0);
      final ch = (await h.store.get(challengeId))!.challenge;
      await h.store.enqueueDisposed(
        uploadRequestId: 'r2',
        ack: ack(),
        challenge: ch,
        state: ChallengeQueueState.abandoned,
        reason: 'x',
        now: t0,
      );
      expect((await h.store.get(challengeId))!.state,
          ChallengeQueueState.receivedPending);
    });
  });

  group('worker additions', () {
    late Harness h;
    setUp(() async => h = await Harness.open());
    tearDown(() => h.close());
    Future<void> queue() => h.store.enqueueFromAck(
      uploadRequestId: 'r',
      ack: {'challenge': challengeJson()},
      now: t0,
    );

    ChallengeQueueWorker worker(
      ChallengeTransport t, {
      String? who = account,
      ChallengeStorageGate? gate,
      DateTime? at,
    }) => ChallengeQueueWorker(
      writeRunner: algorithmSqlRunner((h.store).ex),
      store: h.store,
      transport: t,
      owner: 'w1',
      clock: () => at ?? t0,
      gate: gate,
      currentAccount: () async => who,
    );

    test('another account\'s row is yielded without sending', () async {
      await queue();
      final t = _Counting();
      await worker(t, who: '88888888-8888-4888-8888-888888888888').run();
      expect(t.calls, 0);
      final job = (await h.store.get(challengeId))!;
      expect(job.receivedFailures, 0);
      expect(job.state, ChallengeQueueState.receivedPending);
      expect(job.nextDue.isAfter(t0), isTrue);
    });

    test('past the deadline nothing is sent', () async {
      await queue();
      final t = _Counting();
      await worker(t, at: t0.add(const Duration(hours: 2))).run();
      expect(t.calls, 0);
      expect((await h.store.get(challengeId))!.state, ChallengeQueueState.expired);
    });

    test('transport Yield/Expired do not count as server failures', () async {
      await queue();
      await worker(_Fixed(const ReceivedYield('account_changed'))).run();
      var job = (await h.store.get(challengeId))!;
      expect((job.receivedFailures, job.requestResets), (0, 0));
      await h.db.update('v3_challenge_queue',
          {'next_due_ms': t0.millisecondsSinceEpoch}); // due again
      await worker(_Fixed(const ReceivedExpired())).run();
      expect((await h.store.get(challengeId))!.state, ChallengeQueueState.expired);
    });

    test('entry inside the gate does no DB work', () async {
      await queue();
      final g = ChallengeStorageGate()..recordFailure(t0);
      await h.db.close(); // any DB access would now throw
      final r = await worker(_Counting(), gate: g).run();
      expect(r.handled, 0);
      expect(r.gatedUntil, isNotNull);
      expect(r.storageWait, isFalse);
      h = await Harness.open(); // for tearDown
    });

    test('a storage failure raises the gate and reports storageWait', () async {
      await queue();
      final g = ChallengeStorageGate();
      await h.db.close();
      final r = await worker(_Counting(), gate: g).run();
      expect(r.storageWait, isTrue);
      expect(g.activeNotBefore(t0), isNotNull);
      h = await Harness.open();
    });

    test('worker never claims responsePending', () async {
      await queue();
      final job = (await h.store.claim(owner: 'x', now: t0))!;
      await h.store.markReceived(job, finalized: false, outcome: null, now: t0);
      final t = _Counting();
      await worker(t).run();
      expect(t.calls, 0);
    });
  });

  group('http transport', () {
    late Harness h;
    setUp(() async => h = await Harness.open());
    tearDown(() => h.close());

    Future<ChallengeJob> job() async {
      await h.store.enqueueFromAck(
        uploadRequestId: 'r',
        ack: {'challenge': challengeJson()},
        now: t0,
      );
      return (await h.store.get(challengeId))!;
    }

    ChallengeHttpTransport transport(
      http.Client c, {
      ChallengeIdentity? Function()? ident,
      DateTime? at,
      Future<String?> Function({String? rejected})? token,
    }) => ChallengeHttpTransport(
      origin: 'https://o.example',
      publicKey: 'pk',
      client: c,
      identity: () async =>
          (ident ?? () => (owner: account, loginEpoch: 'e1'))(),
      token: token ?? ({String? rejected}) async => 'tok',
      clock: () => at ?? t0,
    );

    String okBody() => jsonEncode({
      'protocol': 3,
      'challenge_id': challengeId,
      'received_at': '2026-10-28T00:00:01Z',
      'outcome': null,
      'finalized': false,
    });

    test('posts the received route with digits in the id (GE3)', () async {
      Uri? seen;
      Map? body;
      String? auth;
      final t = transport(MockClient((r) async {
        seen = r.url;
        body = jsonDecode(r.body) as Map;
        auth = r.headers['authorization'];
        return http.Response(okBody(), 200);
      }));
      final out = await t.sendReceived(await job(), 'req-1');
      expect(out, isA<ReceivedAck>());
      expect(seen!.path,
          '/functions/v1/community-ingest-v3/challenge/$challengeId/received');
      // D90 (server contract 7736318e): the authenticated received body also
      // carries account_control_revision ('0' = no applied ownership state).
      expect(body, {
        'protocol': 3,
        'request_id': 'req-1',
        'challenge_id': challengeId,
        'account_control_revision': '0',
      });
      expect(auth, 'Bearer tok');
    });

    test('account mismatch → Yield, no request', () async {
      var calls = 0;
      final t = transport(
        MockClient((r) async { calls++; return http.Response(okBody(), 200); }),
        ident: () => (owner: '88888888-8888-4888-8888-888888888888', loginEpoch: 'e'),
      );
      expect(await t.sendReceived(await job(), 'r'), isA<ReceivedYield>());
      expect(calls, 0);
    });

    test('identity changes while the token is obtained → Yield', () async {
      var n = 0;
      final t = ChallengeHttpTransport(
        origin: 'https://o.example',
        publicKey: 'pk',
        client: MockClient((r) async => http.Response(okBody(), 200)),
        identity: () async =>
            (owner: account, loginEpoch: (n++ == 0) ? 'e1' : 'e2'),
        token: ({String? rejected}) async => 'tok',
        clock: () => t0,
      );
      expect(await t.sendReceived(await job(), 'r'), isA<ReceivedYield>());
    });

    test('deadline passed → Expired before any send', () async {
      var calls = 0;
      final t = transport(
        MockClient((r) async { calls++; return http.Response(okBody(), 200); }),
        at: t0.add(const Duration(hours: 3)),
      );
      expect(await t.sendReceived(await job(), 'r'), isA<ReceivedExpired>());
      expect(calls, 0);
    });

    test('401 refreshes the token once and re-checks identity before the retry',
        () async {
      var calls = 0;
      var identityReads = 0;
      final t = ChallengeHttpTransport(
        origin: 'https://o.example',
        publicKey: 'pk',
        client: MockClient((r) async {
          calls++;
          return calls == 1
              ? http.Response('{}', 401)
              : http.Response(okBody(), 200);
        }),
        identity: () async {
          identityReads++;
          return (owner: account, loginEpoch: 'e1');
        },
        token: ({String? rejected}) async => rejected == null ? 'a' : 'b',
        clock: () => t0,
      );
      expect(await t.sendReceived(await job(), 'r'), isA<ReceivedAck>());
      expect(calls, 2);
      // before(1) + after token(1) + before send ×2
      expect(identityReads, 4);
    });

    test('200 with the wrong shape is a retry with the same request', () async {
      for (final bad in [
        {'protocol': 2},
        {'protocol': 3, 'challenge_id': 'other', 'received_at': '2026-10-28T00:00:01Z', 'finalized': false},
        {'protocol': 3, 'challenge_id': challengeId, 'received_at': 'yesterday', 'finalized': false},
        {'protocol': 3, 'challenge_id': challengeId, 'received_at': '2026-10-28T00:00:01Z', 'finalized': false, 'outcome': 'weird'},
      ]) {
        final t = transport(MockClient((r) async => http.Response(jsonEncode(bad), 200)));
        final out = await t.sendReceived(await job(), 'r');
        expect(out, isA<ReceivedRetry>());
        expect((out as ReceivedRetry).reason, 'ack_invalid');
        expect(out.newRequest, isFalse);
      }
    });

    test('typed errors map through the existing table; network is a retry',
        () async {
      final t = transport(MockClient((r) async => http.Response(
            jsonEncode({'error': {'code': 'challenge_finalized'}}), 409)));
      expect(await t.sendReceived(await job(), 'r'), isA<ReceivedAlreadyFinal>());
      final n = transport(MockClient((r) async => throw Exception('down')));
      expect((await n.sendReceived(await job(), 'r') as ReceivedRetry).reason, 'network');
    });
  });

  group('challengeNextRun', () {
    late Harness h;
    setUp(() async => h = await Harness.open());
    tearDown(() => h.close());

    ChallengeCoordinator coordinator({DateTime? at}) => ChallengeCoordinator(
      writeRunner: algorithmSqlRunner(h.db),
      db: h.db,
      scope: 'scope-1',
      transport: _Counting(),
      workerOwner: 'w',
      state: h.state,
      join: h.join,
      currentAccount: () async => account,
      appVersion: 'v',
      clock: () => at ?? t0,
      gate: ChallengeStorageGate(),
    );

    test('null when nothing to do; responsePending alone yields nothing',
        () async {
      final c = coordinator();
      // recovery starts as scanning → "now" until a sweep marks done
      await c.sweep();
      expect(await c.challengeNextRun(), isNull);
      await h.store.enqueueFromAck(
        uploadRequestId: 'r',
        ack: {'challenge': challengeJson()},
        now: t0,
      );
      final job = (await h.store.claim(owner: 'x', now: t0))!;
      await h.store.markReceived(job, finalized: false, outcome: null, now: t0);
      expect(await c.challengeNextRun(), isNull);
    });

    test('gate lower bound; storage failure never returns null or now',
        () async {
      final c = coordinator();
      await c.sweep();
      await h.store.enqueueFromAck(
        uploadRequestId: 'r',
        ack: {'challenge': challengeJson()},
        now: t0,
      );
      expect(await c.challengeNextRun(), t0);
      final bound = c.gate.recordFailure(t0);
      expect(await c.challengeNextRun(), bound);
      final c2 = coordinator();
      await h.db.close();
      final r = await c2.challengeNextRun();
      expect(r, isNotNull);
      expect(r!.isAfter(t0), isTrue);
      h = await Harness.open();
    });
  });
}

class _Counting implements ChallengeTransport {
  int calls = 0;
  @override
  Future<ReceivedOutcome> sendReceived(ChallengeJob job, String requestId) async {
    calls++;
    return const ReceivedAck(finalized: false, outcome: null);
  }
}

class _Fixed implements ChallengeTransport {
  _Fixed(this.out);
  final ReceivedOutcome out;
  @override
  Future<ReceivedOutcome> sendReceived(ChallengeJob job, String requestId) async => out;
}
