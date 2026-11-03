// Reviewer(sol) dce5d9f3 P2-A..F: one counter-example test each, plus the
// same-kind sweep of neighbouring paths.
import '../../support/algorithm_sql_runner.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/challenge/challenge_coordinator.dart';
import 'package:safetyreport/community/challenge/challenge_disposition.dart';
import 'package:safetyreport/community/challenge/challenge_gate.dart';
import 'package:safetyreport/community/challenge/challenge_http.dart';
import 'package:safetyreport/community/challenge/challenge_recovery.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';
import 'package:safetyreport/community/v3/persistence.dart';

import 'm1e_support.dart';

class _NoTransport implements ChallengeTransport {
  @override
  Future<ReceivedOutcome> sendReceived(ChallengeJob job, String requestId) async =>
      const ReceivedAck(finalized: false, outcome: null);
}

/// Reads work, every write transaction fails (a disk that reads but is full).
class _ReadOnlyState implements AtomicV3State {
  _ReadOnlyState(this.inner);
  final SqlV3State inner;
  int atomicCalls = 0;
  @override
  Future<T> atomic<T>(Future<T> Function(V3State tx) action) async {
    atomicCalls++;
    throw StateError('disk full');
  }

  @override
  Future<Map<String, Object?>?> read(String key) => inner.read(key);
  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) =>
      inner.entries(prefix);
  @override
  Future<void> write(String key, Map<String, Object?> value) =>
      inner.write(key, value);
  @override
  Future<void> remove(String key) => inner.remove(key);
}

/// Reads fail, but only after the clock moved on (a slow failing read).
class _SlowFailState implements AtomicV3State {
  _SlowFailState(this.onRead);
  final void Function() onRead;
  @override
  Future<T> atomic<T>(Future<T> Function(V3State tx) action) =>
      throw StateError('x');
  @override
  Future<Map<String, Object?>?> read(String key) async {
    onRead();
    throw StateError('read failed');
  }

  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) async {
    onRead();
    throw StateError('read failed');
  }

  @override
  Future<void> write(String key, Map<String, Object?> value) =>
      throw StateError('x');
  @override
  Future<void> remove(String key) => throw StateError('x');
}

Future<String> _legacy(Harness h) async {
  await h.send(ChallengeApi(challenge: challengeJson()), withJoin: false);
  return (await h.state.entries('ack:')).keys.single.substring(4);
}

/// Real SQLite, but the **return** of the first transaction is held back after
/// it committed (the commit-then-notify gap of a slow event loop).
class _HoldReturnState implements AtomicV3State {
  _HoldReturnState(this.inner);
  final SqlV3State inner;
  final committed = Completer<void>();
  final release = Completer<void>();
  bool _first = true;
  @override
  Future<T> atomic<T>(Future<T> Function(V3State tx) action) async {
    final r = await inner.atomic(action);
    if (_first) {
      _first = false;
      committed.complete();
      await release.future;
    }
    return r;
  }

  @override
  Future<Map<String, Object?>?> read(String key) => inner.read(key);
  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) =>
      inner.entries(prefix);
  @override
  Future<void> write(String key, Map<String, Object?> value) =>
      inner.write(key, value);
  @override
  Future<void> remove(String key) => inner.remove(key);
}

void main() {
  late Harness h;
  setUp(() async => h = await Harness.open());
  tearDown(() => h.close());

  ChallengeCoordinator coord({
    AtomicV3State? state,
    String version = '2.6.0',
    DateTime Function()? clock,
    ChallengeStorageGate? gate,
  }) => ChallengeCoordinator(
    writeRunner: algorithmSqlRunner(h.db),
    db: h.db,
    scope: 'scope-1',
    transport: _NoTransport(),
    workerOwner: 'w',
    state: state ?? h.state,
    join: h.join,
    currentAccount: () async => account,
    appVersion: version,
    clock: clock ?? () => h.now,
    gate: gate ?? ChallengeStorageGate(),
  );

  group('P2-A the gate follows the failure time, not the read start', () {
    test('recoveryDue: slow failing read returns a time after the failure', () async {
      var now = t0;
      final c = coord(
        state: _SlowFailState(() => now = t0.add(const Duration(minutes: 3))),
        clock: () => now,
      );
      final due = await c.recovery.recoveryDue();
      expect(due!.isAfter(now), isTrue, reason: 'due=$due now=$now');
      expect(c.gate.activeNotBefore(now), isNotNull);
    });

    test('challengeNextRun: slow failing queue read returns a time after the failure',
        () async {
      var reads = 0;
      final late = t0.add(const Duration(minutes: 3));
      final c = coord(clock: () => reads++ == 0 ? t0 : late);
      await h.db.close(); // nextReceivedDue now fails
      final due = await c.challengeNextRun();
      expect(due!.isAfter(late), isTrue, reason: 'due=$due');
      h = await Harness.open();
    });

    test('sweep: slow failing read inside the sweep gates after the failure',
        () async {
      var now = t0;
      final c = coord(
        state: _SlowFailState(() => now = t0.add(const Duration(minutes: 3))),
        clock: () => now,
      );
      final r = await c.sweep();
      expect(r.gatedUntil!.isAfter(now), isTrue);
    });
  });

  test('P2-B no-candidate write failures keep the exponential backoff', () async {
    final ro = _ReadOnlyState(h.state);
    final c = coord(state: ro);
    final gaps = <int>[];
    for (var i = 0; i < 3; i++) {
      final r = await c.sweep();
      expect(r.storageWait, isTrue);
      gaps.add(r.gatedUntil!.difference(h.now).inMinutes);
      h.now = r.gatedUntil!;
    }
    expect(gaps, [1, 2, 4]);
  });

  group('P2-C undecodable stored copies are never turned into a plain verdict',
      () {
    Future<void> raw(String key) => h.db.insert('v3_client_state', {
      'scope': 'scope-1',
      'key': key,
      'value': '{broken-json',
    });

    test('qack', () async {
      await raw('qack:broken');
      await coord().sweep();
      expect((await readChdisp(h.state, 'qack:broken'))!.kind,
          ChdispKind.undecodable);
      expect(await const StoredChdispGate().qackDisposed(h.state, 'broken'),
          isFalse);
    });

    test('ack and late_ack', () async {
      await raw('ack:bad1');
      await raw('late_ack:bad2:r');
      await coord().sweep();
      expect((await readChdisp(h.state, 'ack:bad1'))!.kind,
          ChdispKind.undecodable);
      expect((await readChdisp(h.state, 'late_ack:bad2:r'))!.kind,
          ChdispKind.undecodable);
    });

    test('an undecodable batch is no expectation (not a binding conflict)',
        () async {
      final id = await _legacy(h);
      await h.db.update(
        'v3_client_state',
        {'value': '{broken'},
        where: 'scope=? AND key=?',
        whereArgs: ['scope-1', 'batch:$id'],
      );
      await h.state.remove('tracking:$id');
      await h.state.write('late_ack:$id:q', (await h.state.read('ack:$id'))!);
      await coord().sweep();
      expect((await readChdisp(h.state, 'late_ack:$id:q'))!.kind,
          ChdispKind.noExpected);
    });

    test('a readable qack keeps its content-based reason', () async {
      await h.state.write('qack:ok1', {'challenge': {'id': 'x'}});
      await h.state.write('qack:ok2', {'results': []});
      await coord().sweep();
      expect((await readChdisp(h.state, 'qack:ok1'))!.reason, 'had_challenge');
      expect((await readChdisp(h.state, 'qack:ok2'))!.reason, 'no_challenge');
    });
  });

  group('P2-D/E holds', () {
    /// A copy the app cannot verify yet (unknown enum): sweep must hold it.
    Future<void> heldCopy() async {
      final api = ChallengeApi(challenge: challengeJson(), unknownStatus: true);
      await h.send(api, withJoin: false);
      final id = (await h.state.entries('ack:')).keys.single.substring(4);
      final ack = (await h.state.read('ack:$id'))!;
      // The online S4' step: a late copy and its hold in one transaction.
      await v3Atomic(h.state, (tx) async {
        await tx.write('late_ack:$id:zz', ack);
        await h.join.applyUnverified(
          tx,
          ackKey: 'late_ack:$id:zz',
          unknownProtocol: true,
        );
      });
    }

    test('P2-D hold created after the sweep finished reopens the sweep', () async {
      final c = coord();
      expect((await c.sweep()).hasMore, isFalse);
      expect(SweepState.read(await h.state.read(chsweepKey)).phase,
          SweepPhase.done);
      expect(await c.recovery.recoveryDue(), isNull);
      await heldCopy();
      expect((await h.state.entries('chhold:')), isNotEmpty);
      final due = await c.recovery.recoveryDue();
      expect(due, isNotNull);
      expect(due!.isAfter(h.now), isFalse);
      final r = await c.sweep();
      expect(r.processed, greaterThan(0));
    });

    test('P2-D an older hold keeps its due and a live sweep keeps its cursor',
        () async {
      await heldCopy();
      final before = (await h.state.entries('chhold:')).values.single;
      final c = coord();
      await c.sweep();
      final st = SweepState.read(await h.state.read(chsweepKey));
      expect(st.phase, SweepPhase.waiting);
      // Another hold-creating transaction while not done changes nothing.
      await v3Atomic(h.state, (tx) => h.join.applyUnverified(tx,
          ackKey: 'ack:zzz', unknownProtocol: true));
      expect(SweepState.read(await h.state.read(chsweepKey)).gen, st.gen);
      expect(before['next_retry_ms'], isA<int>());
    });

    test('P2-E a newer app pulls a parked hold to now; the same version does not',
        () async {
      await heldCopy();
      final old = coord(version: '2.6.0');
      await old.sweep(); // parks it with app_ver 2.6.0 and a future retry
      final held = Chhold.fromJson((await h.state.entries('chhold:')).values.single)!;
      expect(held.appVersion, '2.6.0');
      expect(held.nextRetryMs, greaterThan(h.now.millisecondsSinceEpoch));
      expect((await old.recovery.recoveryDue())!.isAfter(h.now), isTrue);
      await old.sweep();
      expect(
        Chhold.fromJson((await h.state.entries('chhold:')).values.single)!.tries,
        held.tries,
        reason: 'same version: the hold waits for its retry time',
      );

      final next = coord(version: '2.7.0');
      final due = await next.recovery.recoveryDue();
      expect(due!.isAfter(h.now), isFalse, reason: 'due=$due');
      // The sweep uses the same rule: it works on the hold now.
      await next.sweep();
      final again =
          Chhold.fromJson((await h.state.entries('chhold:')).values.single)!;
      expect(again.appVersion, '2.7.0');
      expect(again.tries, held.tries + 1);
      // A downgrade or unparsable version never pulls.
      expect((await coord(version: '2.5.0').recovery.recoveryDue())!
          .isAfter(h.now), isTrue);
      expect((await coord(version: '').recovery.recoveryDue())!
          .isAfter(h.now), isTrue);
    });
  });

  group('P2-F received 200 needs every contract key', () {
    ChallengeHttpTransport transport(Map<String, Object?> body) =>
        ChallengeHttpTransport(
          origin: 'https://o.example',
          publicKey: 'pk',
          client: MockClient((r) async => http.Response(jsonEncode(body), 200)),
          identity: () async => (owner: account, loginEpoch: 'e1'),
          token: ({String? rejected}) async => 'tok',
          clock: () => t0,
        );
    Future<ChallengeJob> job() async {
      await h.store.enqueueFromAck(
        uploadRequestId: 'r',
        ack: {'challenge': challengeJson()},
        now: t0,
      );
      return (await h.store.get(challengeId))!;
    }

    final full = <String, Object?>{
      'protocol': 3,
      'challenge_id': challengeId,
      'received_at': '2026-10-28T00:00:01Z',
      'outcome': null,
      'finalized': false,
    };

    test('complete body incl. explicit null outcome is a receipt', () async {
      expect(await transport(full).sendReceived(await job(), 'r'),
          isA<ReceivedAck>());
    });

    for (final k in full.keys) {
      test('missing "$k" → ReceivedRetry(ack_invalid)', () async {
        final b = {...full}..remove(k);
        final out = await transport(b).sendReceived(await job(), 'r');
        expect(out, isA<ReceivedRetry>());
        expect((out as ReceivedRetry).reason, 'ack_invalid');
      });
    }
  });

  group('R2-P2-A a late old success never erases a newer failure', () {
    test('gate: success carrying an older token is ignored', () {
      final g = ChallengeStorageGate();
      final token = g.writeToken();
      final until = g.recordFailure(t0);
      g.recordWriteSuccess(token);
      expect(g.activeNotBefore(t0), until);
      expect(g.failures, 1);
      // Control: a write started after the failure lifts it.
      g.recordWriteSuccess(g.writeToken());
      expect(g.activeNotBefore(t0), isNull);
      expect(g.failures, 0);
    });

    test('sweep A commits, B fails, A reports success late → bound stays', () async {
      await h.state.write('qack:z', {'results': []});
      final gate = ChallengeStorageGate();
      final slow = _HoldReturnState(h.state);
      final a = coord(state: slow, gate: gate);
      final sweepA = a.sweep();
      await slow.committed.future;
      // External writer: new copy + invalidate in one transaction (gen 1).
      await v3Atomic(h.state, (tx) async {
        await tx.write('qack:a', {'results': []});
        await chsweepInvalidate(tx);
      });
      // Coordinator B shares the gate; its storage read fails now.
      final b = coord(
        state: _SlowFailState(() {}),
        gate: gate,
      );
      final bound = await b.recovery.recoveryDue();
      expect(bound, t0.add(const Duration(minutes: 1)));
      slow.release.complete();
      final r = await sweepA;
      expect(r.superseded, isTrue, reason: 'no business write after the failure');
      expect(gate.activeNotBefore(t0), bound,
          reason: 'old success must not lift the newer bound');
      expect(gate.failures, 1);
      expect(await a.challengeNextRun(), bound);
    });

    test('worker: a slow older job success cannot lift a newer failure', () async {
      final gate = ChallengeStorageGate();
      final token = gate.writeToken(); // what the worker takes before _handle
      gate.recordFailure(t0); // a storage failure elsewhere, meanwhile
      gate.recordWriteSuccess(token);
      expect(gate.activeNotBefore(t0), isNotNull);
    });
  });

  test('R3-P2-A control: at its retry time a sweep spends exactly one try',
      () async {
    final api = ChallengeApi(challenge: challengeJson(), unknownStatus: true);
    await h.send(api, withJoin: false);
    final id = (await h.state.entries('ack:')).keys.single.substring(4);
    final ack = (await h.state.read('ack:$id'))!;
    await v3Atomic(h.state, (tx) async {
      await tx.write('late_ack:$id:zz', ack);
      await h.join.applyUnverified(tx,
          ackKey: 'late_ack:$id:zz', unknownProtocol: true);
    });
    await coord().sweep();
    h.now = t0.add(const Duration(minutes: 30));
    await coord().sweep();
    final hold = Chhold.fromJson((await h.state.entries('chhold:')).values.single)!;
    expect(hold.tries, 2);
    await coord().sweep(); // same instant again: not due any more
    expect(
      Chhold.fromJson((await h.state.entries('chhold:')).values.single)!.tries,
      2,
    );
  });

  test('R3-P2-A overlapping sweeps cannot spend tries through a later retry time',
      () async {
    final api = ChallengeApi(challenge: challengeJson(), unknownStatus: true);
    await h.send(api, withJoin: false);
    final id = (await h.state.entries('ack:')).keys.single.substring(4);
    final ack = (await h.state.read('ack:$id'))!;
    await v3Atomic(h.state, (tx) async {
      await tx.write('late_ack:$id:zz', ack);
      await h.join.applyUnverified(tx,
          ackKey: 'late_ack:$id:zz', unknownProtocol: true);
    });
    await coord().sweep(); // tries=1, retry at +30 minutes
    h.now = t0.add(const Duration(minutes: 30));
    final parked = Completer<void>();
    final overlapped = [
      for (var i = 0; i < 3; i++)
        coord().sweep(fence: () async {
          await parked.future; // candidates were chosen, nothing written yet
          return true;
        }),
    ];
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await coord().sweep(); // B: the one legitimate retry
    final afterB = Chhold.fromJson(
      (await h.state.entries('chhold:')).values.single,
    )!;
    expect(afterB.tries, 2);
    expect(afterB.nextRetryMs,
        h.now.add(const Duration(minutes: 60)).millisecondsSinceEpoch);
    parked.complete();
    await Future.wait(overlapped);
    final end = Chhold.fromJson((await h.state.entries('chhold:')).values.single)!;
    expect(end.tries, 2, reason: 'the later retry time is not breakable');
    expect(end.nextRetryMs, afterB.nextRetryMs);
    expect(await readChdisp(h.state, 'late_ack:$id:zz'), isNull);
  });
}
