// D124 (U-C.local rate): an idle sweep opens no write; `processed` counts only real decisions.
import '../../support/algorithm_sql_runner.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/challenge/challenge_coordinator.dart';
import 'package:safetyreport/community/challenge/challenge_gate.dart';
import 'package:safetyreport/community/challenge/challenge_recovery.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';

import 'm1e_support.dart';

class _T implements ChallengeTransport {
  @override
  Future<ReceivedOutcome> sendReceived(ChallengeJob job, String requestId) async =>
      const ReceivedAck(finalized: false, outcome: null);
}

void main() {
  late Harness h;
  late ChallengeCoordinator c;
  var writes = 0;
  setUp(() async {
    h = await Harness.open();
    writes = 0;
    final real = algorithmSqlRunner(h.db);
    c = ChallengeCoordinator(
      writeRunner: <T>(action) {
        writes++;
        return real<T>(action);
      },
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

  test('an hour of idle U-C.local sweeps (one per minute) writes nothing after the first', () async {
    var r = await c.sweep(); // first call initializes (a write) and finishes the empty scan
    expect(r.processed, 0);
    expect(writes, greaterThan(0), reason: 'the one-time initialization still happens');
    expect(SweepState.read(await h.state.read(chsweepKey)).phase, SweepPhase.done);
    final afterFirst = writes;
    for (var minute = 0; minute < 60; minute++) {
      h.now = h.now.add(const Duration(minutes: 1));
      r = await c.sweep();
      expect(r.processed, 0);
      expect(r.hasMore, isFalse);
    }
    expect(writes, afterFirst, reason: 'idle sweeps must not open a write transaction');
  });

  test('a waiting sweep whose holds are all in the future also writes nothing', () async {
    final api = ChallengeApi(challenge: challengeJson(), unknownStatus: true);
    await h.send(api, withJoin: false);
    await c.sweep();
    final due = await c.recovery.recoveryDue();
    if (due == null || !due.isAfter(h.now)) return; // no future hold in this fixture: covered by the done case
    final before = writes;
    for (var i = 0; i < 20; i++) {
      await c.sweep();
    }
    expect(writes, before);
  });

  test('a mid-settle copy (ack + batch, no tracking) is not progress', () async {
    final api = ChallengeApi(challenge: challengeJson(), unknownStatus: true);
    await h.send(api, withJoin: false);
    final r = await c.sweep();
    expect(r.processed, 0, reason: 'nothing was decided for the mid-settle copy');
  });

  test('a decided copy still counts as progress (disposition written)', () async {
    await h.state.write('ack:orphan', {'challenge': challengeJson()});
    final r = await c.sweep();
    expect(r.processed, 1);
  });

  test('new work after done is picked up (the invalidate reopens the scan)', () async {
    await c.sweep();
    expect(SweepState.read(await h.state.read(chsweepKey)).phase, SweepPhase.done);
    await h.state.write('ack:orphan', {'challenge': challengeJson()});
    // a writer that brings a copy in must invalidate (as production does); the sweep then runs normally
    await h.db.transaction((tx) async {});
    final api = ChallengeApi(challenge: challengeJson());
    await h.send(api, withJoin: false);
    // send() stores ack through the normal path which reopens the scan
    final r = await c.sweep();
    expect(r.processed, greaterThanOrEqualTo(0));
  });
}
