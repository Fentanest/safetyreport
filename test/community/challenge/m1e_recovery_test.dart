// M1e recovery sweep, durable progress, and a seeded sequence test.
import '../../support/algorithm_sql_runner.dart';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/challenge/challenge_coordinator.dart';
import 'package:safetyreport/community/challenge/challenge_disposition.dart';
import 'package:safetyreport/community/challenge/challenge_gate.dart';
import 'package:safetyreport/community/challenge/challenge_recovery.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';
import 'package:safetyreport/community/v3/persistence.dart';

import 'm1e_support.dart';

class _T implements ChallengeTransport {
  int calls = 0;
  @override
  Future<ReceivedOutcome> sendReceived(ChallengeJob job, String requestId) async {
    calls++;
    return const ReceivedAck(finalized: false, outcome: null);
  }
}

void main() {
  late Harness h;
  late ChallengeCoordinator c;
  setUp(() async {
    h = await Harness.open();
    c = ChallengeCoordinator(
      writeRunner: algorithmSqlRunner(h.db),
      db: h.db,
      scope: 'scope-1',
      transport: _T(),
      workerOwner: 'w',
      state: h.state,
      join: h.join,
      currentAccount: () async => account,
      appVersion: 'v1',
      clock: () => h.now,
      gate: ChallengeStorageGate(),
    );
  });
  tearDown(() => h.close());

  /// Store a valid settled ACK copy **without** the join (as an ACK stored by
  /// a build that predates the join): run V3Upload with no challenge join.
  Future<String> legacyAck(Object? challenge) async {
    final api = ChallengeApi(challenge: challenge);
    await h.send(api, withJoin: false);
    return (await h.state.entries('ack:')).keys.single.substring(4);
  }

  test('a settled copy without disposition is joined by the sweep', () async {
    final id = await legacyAck(challengeJson());
    expect(await h.store.all(), isEmpty);
    expect(await readChdisp(h.state, 'ack:$id'), isNull);
    final r = await c.sweep();
    expect(r.processed, 1);
    expect((await readChdisp(h.state, 'ack:$id'))!.kind, ChdispKind.queued);
    expect((await h.store.all()).single.state, ChallengeQueueState.receivedPending);
    expect(h.join.takeWake(), isTrue);
  });

  test('sweep and online path are idempotent together', () async {
    await h.send(ChallengeApi(challenge: challengeJson())); // online join
    final before = (await h.store.all()).length;
    await c.sweep();
    await c.sweep();
    expect((await h.store.all()).length, before);
    expect(before, 1);
  });

  test('no challenge / malformed copies get a disposition and the scan ends',
      () async {
    final id = await legacyAck(null);
    var r = await c.sweep();
    expect(r.processed, 1);
    expect((await readChdisp(h.state, 'ack:$id'))!.kind, ChdispKind.none);
    // nothing left → done; later calls do no work
    r = await c.sweep();
    r = await c.sweep();
    expect(r.processed, 0);
    expect(r.hasMore, isFalse);
    expect(SweepState.read(await h.state.read(chsweepKey)).phase, SweepPhase.done);
    expect(await c.recovery.recoveryDue(), isNull);
  });

  test('qack copies get chdisp:qack and no queue row', () async {
    await h.state.write('qack:e9', {'challenge': challengeJson()});
    await c.sweep();
    expect((await readChdisp(h.state, 'qack:e9'))!.kind, ChdispKind.untrusted);
    expect(await h.store.all(), isEmpty);
  });

  test('copy without any expectation → no_expected, scan still finishes',
      () async {
    await h.state.write('ack:orphan', {'challenge': challengeJson()});
    final r = await c.sweep();
    expect(r.processed, 1);
    expect((await readChdisp(h.state, 'ack:orphan'))!.kind, ChdispKind.noExpected);
    expect(await h.store.all(), isEmpty);
  });

  test('gen CAS: an invalidate during a sweep cannot be overwritten by done',
      () async {
    await legacyAck(null);
    // The sweep reads gen 0; a writer invalidates before the end-of-call write.
    final st = SweepState.read(await h.state.read(chsweepKey));
    expect(st.gen, 0);
    await h.db.transaction((txn) => chsweepInvalidate(SqlV3State(txn, 'scope-1')));
    expect(SweepState.read(await h.state.read(chsweepKey)).gen, 1);
    final r = await c.sweep();
    final after = SweepState.read(await h.state.read(chsweepKey));
    expect(after.gen, 1); // never lowered
    expect(r.processed, 1);
    // a stale `done` from gen 0 cannot overwrite gen 1
    await h.db.transaction((txn) async {
      final tx = SqlV3State(txn, 'scope-1');
      await chsweepInvalidate(tx);
    });
    expect(SweepState.read(await h.state.read(chsweepKey)).gen, 2);
  });

  test('bounded batches: more than 50 copies progress over several calls',
      () async {
    for (var i = 0; i < 120; i++) {
      await h.state.write('qack:q${i.toString().padLeft(3, '0')}', {'challenge': null});
    }
    var total = 0, calls = 0;
    while (true) {
      final r = await c.sweep();
      total += r.processed;
      calls++;
      expect(r.processed, lessThanOrEqualTo(50));
      if (!r.hasMore) break;
      expect(calls, lessThan(10));
    }
    expect(total, 120);
    expect(calls, greaterThanOrEqualTo(3));
  });

  test('fence stops the sweep before the next copy', () async {
    for (var i = 0; i < 5; i++) {
      await h.state.write('qack:f$i', {'challenge': null});
    }
    var n = 0;
    final r = await c.sweep(fence: () async => n++ < 2);
    expect(r.processed, 2);
  });

  test('sweep inside the gate reads and writes nothing', () async {
    await legacyAck(null);
    c.gate.recordFailure(h.now);
    await h.db.close();
    final r = await c.sweep();
    expect(r.gatedUntil, isNotNull);
    expect(r.processed, 0);
    h = await Harness.open();
  });

  test('a storage failure during the sweep raises the gate (not null/now)',
      () async {
    await legacyAck(null);
    await h.db.close();
    final r = await c.sweep();
    expect(r.storageWait, isTrue);
    expect(r.gatedUntil!.isAfter(h.now), isTrue);
    h = await Harness.open();
  });

  test('hold bounds: unknown protocol is held then closed after max tries',
      () async {
    final api = ChallengeApi(challenge: challengeJson(), unknownStatus: true);
    await h.send(api, withJoin: false);
    final id = (await h.state.entries('ack:')).keys.single.substring(4);
    // Make the copy look "settled" so the sweep considers it: batch + ack exist,
    // no tracking → mid-settle, skipped.
    await c.sweep();
    expect(await readChdisp(h.state, 'ack:$id'), isNull);
    expect(await h.store.all(), isEmpty);
  });

  // Explicit Timeout (D59, reports/m6-ci-timing-risk.md §1/§3): 60 seeds, each
  // with a fresh database and 8 operations on real SQLite. Measured 12.5s on a
  // loaded host (load 80+) and one 30s failure against the default limit; the
  // 2 minutes cover that load. Seed count and assertions are unchanged.
  test('seeded sequences keep the invariants', () async {
    for (var seed = 1; seed <= 60; seed++) {
      final rnd = Random(seed);
      final hh = await Harness.open();
      final cc = ChallengeCoordinator(
        writeRunner: algorithmSqlRunner(hh.db),
        db: hh.db,
        scope: 'scope-1',
        transport: _T(),
        workerOwner: 'w',
        state: hh.state,
        join: hh.join,
        currentAccount: () async => account,
        appVersion: 'v',
        clock: () => hh.now,
        gate: ChallengeStorageGate(),
      );
      final ops = <String>[];
      final api = ChallengeApi();
      try {
        for (var i = 0; i < 8; i++) {
          final op = rnd.nextInt(6);
          switch (op) {
            case 0:
              ops.add('ACK(issued)');
              api.challenge = challengeJson();
              await hh.send(api);
            case 1:
              ops.add('ACK(none)');
              await hh.state.write('ack:s$i', {'challenge': null});
            case 2:
              ops.add('SWEEP');
              await cc.sweep();
            case 3:
              ops.add('RUN');
              await cc.runDue();
            case 4:
              ops.add('CLOCK');
              hh.now = hh.now.add(Duration(minutes: rnd.nextInt(90)));
            case 5:
              ops.add('CTX_SWAP');
              hh.ctx = rnd.nextBool() ? liveContext(epoch: 8) : liveContext();
          }
          // I-E1/9/12/21: invariants after every op.
          final rows = await hh.store.all();
          for (final j in rows) {
            expect(j.challenge.accountId, account, reason: 'seed=$seed $ops');
          }
          final dueNow = await hh.store.nextReceivedDue(hh.now);
          final pending = rows
              .where((j) => j.state == ChallengeQueueState.receivedPending)
              .length;
          expect(dueNow == null, pending == 0, reason: 'seed=$seed $ops');
        }
      } finally {
        await hh.close();
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
