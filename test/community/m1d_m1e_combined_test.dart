// M1d + M1e pre-integration (real SQLite, the real M1d reconcile/GC code and the
// real M1e challenge code on one database):
//   * M1d's GC accepts M1e's `chdisp:qack` gate and deletes only when BOTH sides
//     agree (I-E11/I-E19),
//   * M1e's sweep writes the `chdisp:qack` record that M1d's GC waits for,
//   * the three owner due functions M1f consumes coexist on one connection
//     (no lock/deadlock when called interleaved or concurrently).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_cert.dart';
import 'package:safetyreport/community/campaign/reconcile_due.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/challenge/challenge_coordinator.dart';
import 'package:safetyreport/community/challenge/challenge_disposition.dart';
import 'package:safetyreport/community/challenge/challenge_gate.dart';
import 'package:safetyreport/community/challenge/challenge_gc_gate.dart';
import 'package:safetyreport/community/challenge/challenge_join.dart';
import 'package:safetyreport/community/challenge/challenge_recovery.dart' show chsweepInvalidate;
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3SourceKey;

import 'campaign/reconcile_test_support.dart' as m1d;
import 'challenge/m1e_support.dart' as m1e;

// M1d's GR-C accepts evidence only for the run's own scope (owner check).
final scope = v3StateScope(
  owner: m1d.accountId,
  dataset: 'd' * 64,
  local: 'local-1',
);
const k1 = 'evt-1';

class _NoNet implements ChallengeTransport {
  @override
  Future<ReceivedOutcome> sendReceived(ChallengeJob job, String requestId) async =>
      const ReceivedAck(finalized: false, outcome: null);
}

void main() {
  late m1d.Harness h;
  late DateTime now;
  late List<CampaignItem> items;

  Future<void> put(String key, Map<String, Object?> v) => h.db
      .insert('v3_client_state', {'scope': scope, 'key': key, 'value': jsonEncode(v)});

  Future<void> quarantine(String k, Map<String, Object?> ack) async {
    await put('quarantined:$k', {'reason': 'x'});
    await put('qbatch:$k', {
      'request_id': 'r',
      'account_id': m1d.accountId,
      'dataset_key': 'd' * 64,
      'connection_id': 'conn',
      'consent_grant_id': 'grant',
      'writer_epoch': 1,
      'events': [
        {
          'source_report_id': 'rep-1',
          'source_revision': 1,
          'raw': {'sha256': 'a' * 64},
          'supplement_sha256': 'b' * 64,
        },
      ],
    });
    await put('qack:$k', ack);
    await put('qguard:g', {'quarantined_event_id': k});
  }

  ReconcileGc gc({bool withGate = true}) => ReconcileGc(
    store: h.store,
    clock: () => now,
    chdispGate: withGate ? m1eChdispGateForGc : null,
  );

  Future<bool> has(String key) async => (await h.db.query('v3_client_state',
          where: 'scope=? AND key=?', whereArgs: [scope, key]))
      .isNotEmpty;

  ChallengeCoordinator coordinator() => ChallengeCoordinator(
    db: h.db,
    scope: scope,
    transport: _NoNet(),
    workerOwner: 'w',
    state: SqlV3State(h.db, scope),
    join: V3ChallengeJoin(
      owner: m1e.account,
      liveContext: (ex) async => m1e.liveContext(),
      now: () => now,
    ),
    currentAccount: () async => m1e.account,
    appVersion: 'v',
    clock: () => now,
    gate: ChallengeStorageGate(),
  );

  setUp(() async {
    h = await m1d.Harness.create();
    now = m1d.t0;
    await SqlV3State(h.db, scope).initialize();
    await ChallengeStore.initialize(h.db);
    items = [
      CampaignItem(
        sourceReportKey: v3SourceKey('rep-1'),
        rawSha256: 'a' * 64,
        supplementSha256: 'b' * 64,
        contentRevision: 1,
        state: 'candidate',
        exclusionReason: null,
      ),
    ];
    await h.start(items: items);
    // GR-C evidence: the device certificate for the frozen board.
    await RecStore(h.db).put(m1d.keyOf().stableId, 1, 'cert:device', {
      'certificate_id': '99999999-9999-4999-8999-999999999999',
      'status': 'complete',
      'target_sha256': deviceTargetSha256(items),
      'manifest_version': 'v1',
    }, now);
  });
  tearDown(() => h.dispose());

  Future<int> runGcToDeletion(ReconcileGc g) async {
    await g.recordReopen();
    await g.gcStep(); // records gcres
    await g.recordReopen();
    now = now.add(const Duration(days: 15));
    return (await g.gcStep()).deleted;
  }

  test('GC waits for M1e: no chdisp:qack → deleted 0 although M1d evidence is complete',
      () async {
    await quarantine(k1, {'protocol': 3, 'challenge': m1e.challengeJson()});
    expect(await runGcToDeletion(gc()), 0);
    expect(await has('qack:$k1'), isTrue);
    expect(await has('qbatch:$k1'), isTrue);
    expect(await has('gcres:$k1'), isTrue, reason: "M1d's own record is kept");
  });

  test('control: without the M1e gate the same evidence deletes (gate is what binds)',
      () async {
    await quarantine(k1, {'protocol': 3, 'challenge': m1e.challengeJson()});
    expect(await runGcToDeletion(gc(withGate: false)), 1);
  });

  test('real M1e record (recordQuarantined) lets M1d delete, and only then', () async {
    await quarantine(k1, {'protocol': 3, 'challenge': m1e.challengeJson()});
    final g = gc();
    await g.recordReopen();
    await g.gcStep();
    await g.recordReopen();
    now = now.add(const Duration(days: 15));
    expect((await g.gcStep()).deleted, 0);
    // M1e records the disposition of the quarantined copy (real join code).
    await h.db.transaction((tx) async {
      await V3ChallengeJoin(
        owner: m1e.account,
        liveContext: (ex) async => null,
      ).recordQuarantined(
        SqlV3State(tx, scope),
        k1,
        {'challenge': m1e.challengeJson()},
      );
    });
    expect((await readChdisp(SqlV3State(h.db, scope), 'qack:$k1'))!.kind,
        ChdispKind.untrusted);
    expect((await g.gcStep()).deleted, 1);
    expect(await has('qack:$k1'), isFalse);
    // nothing M1e owns is touched by the GC
    expect(await has('chdisp:qack:$k1'), isTrue);
    expect(await has('quarantined:$k1'), isTrue);
  });

  test('M1e sweep writes the disposition M1d waits for; no queue row is created',
      () async {
    await quarantine(k1, {'protocol': 3, 'challenge': m1e.challengeJson()});
    final c = coordinator();
    await c.sweep();
    expect((await readChdisp(SqlV3State(h.db, scope), 'qack:$k1'))!.kind,
        ChdispKind.untrusted);
    expect(await c.store.all(), isEmpty);
    expect(await runGcToDeletion(gc()), 1);
  });

  test('an undecodable disposition never opens the GC gate', () async {
    await quarantine(k1, {'protocol': 3});
    await h.db.transaction((tx) => writeChdisp(
      SqlV3State(tx, scope),
      'qack:$k1',
      const Chdisp(ChdispKind.undecodable),
    ));
    expect(await runGcToDeletion(gc()), 0);
  });

  test('owner due functions M1f consumes coexist on one connection', () async {
    final c = coordinator();
    await c.sweep(); // scanning → done on an empty store
    // sequential
    final r = await nextReconcileDue(h.store, m1d.keyOf(), now: now, uploadPause: false);
    final g = await nextGcDue(h.store, now: now);
    final ch = await c.challengeNextRun();
    expect(r, isA<Due>());
    expect(g, isA<RunnableAt>());
    expect(ch, isNull);
    // concurrent: GC step, sweep, due reads and a challenge-queue write at once
    await quarantine(k1, {'protocol': 3, 'challenge': m1e.challengeJson()});
    // A writer that brings a copy into the store outside the normal ACK path must
    // invalidate the finished scan in the same transaction (M1e design I-E24).
    await h.db.transaction((tx) => chsweepInvalidate(SqlV3State(tx, scope)));
    await Future.wait([
      gc().gcStep(),
      c.sweep(),
      nextReconcileDue(h.store, m1d.keyOf(), now: now, uploadPause: true),
      nextGcDue(h.store, now: now),
      c.challengeNextRun(),
      h.store.transaction((tx) async =>
          ChallengeStore(tx, scope).enqueueFromAck(
            uploadRequestId: 'r',
            ack: {'challenge': m1e.challengeJson()},
            now: now,
          )),
    ]).timeout(const Duration(seconds: 20));
    expect((await c.store.all()).length, 1);
    expect(await has('chdisp:qack:$k1'), isTrue);
  });

  test('typed due values: M1d Due and M1e DateTime? map onto the same three classes',
      () async {
    final c = coordinator();
    await c.sweep();
    await h.db.transaction((tx) => ChallengeStore(tx, scope).enqueueFromAck(
      uploadRequestId: 'r',
      ack: {'challenge': m1e.challengeJson()},
      now: now,
    ));
    final challenge = await c.challengeNextRun();
    expect(challenge, isNotNull);
    // M1f maps owner values: at <= sampleNow → Ready, else At(t)
    final sample = now.add(const Duration(seconds: 1));
    final asReady = !challenge!.isAfter(sample);
    expect(asReady, isTrue);
    final recon = await nextReconcileDue(h.store, m1d.keyOf(),
        now: sample, uploadPause: false);
    final gcd = await nextGcDue(h.store, now: sample);
    for (final d in [recon, gcd]) {
      expect(d is RunnableAt || d is WaitExternalDue || d is NoDue || d is BlockedDue,
          isTrue, reason: '$d');
    }
  });
}
