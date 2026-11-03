import '../support/algorithm_sql_runner.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/challenge/challenge_coordinator.dart';
import 'package:safetyreport/community/challenge/challenge_gate.dart';
import 'package:safetyreport/community/challenge/challenge_gc_gate.dart';
import 'package:safetyreport/community/challenge/challenge_join.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'campaign/reconcile_gc_r4_fixture.dart' as f;
import 'campaign/reconcile_test_support.dart' as s;
import 'challenge/m1e_support.dart' as e;

const eventId = f.k;

class NoNetwork implements ChallengeTransport {
  int calls = 0;
  @override
  Future<ReceivedOutcome> sendReceived(
    ChallengeJob job,
    String requestId,
  ) async {
    calls++;
    throw StateError('local combination must not send HTTP');
  }
}

class CombinedScene {
  final source = f.Scene();
  final network = NoNetwork();
  int gateCalls = 0;
  final calledIds = <String>[];
  Future<void> open({bool certified = true}) async {
    await source.open(certified: certified);
    await ChallengeStore.initialize(source.h.db);
    await source.state.write('qack:$eventId', ack);
  }

  Future<void> close() => source.close();
  String get scope => source.scope;
  SqlV3State get state => source.state;
  Map<String, Object?> get challenge => e.challengeJson(
    acct: s.accountId,
    data: 'd' * 64,
    conn: s.bindConn,
    issued: source.now,
    expires: source.now.add(const Duration(hours: 1)),
  );
  Map<String, Object?> get ack => {'protocol': 3, 'challenge': challenge};
  V3ChallengeJoin get join => V3ChallengeJoin(
    owner: s.accountId,
    liveContext: (_) async => null,
    now: () => source.now,
  );
  ChallengeCoordinator get coordinator => ChallengeCoordinator(
    writeRunner: algorithmSqlRunner(source.h.db),
    db: source.h.db,
    scope: scope,
    state: state,
    join: join,
    transport: network,
    workerOwner: 'combination-test',
    currentAccount: () async => s.accountId,
    appVersion: '2.7.0',
    clock: () => source.now,
    gate: ChallengeStorageGate(),
  );
  ReconcileGc gc({
    GcChallengePolicy policy = GcChallengePolicy.requireDisposition,
    ChdispGate? gate,
  }) => ReconcileGc(
      writeRunner: algorithmSqlRunner((source.h.store).db),
    store: source.h.store,
    clock: () => source.now,
    challengePolicy: policy,
    chdispGate:
        gate ??
        (tx, sc, id) async {
          gateCalls++;
          calledIds.add(id);
          return m1eChdispGateForGc(tx, sc, id);
        },
  );
  Future<GcResult> step({
    bool authorized = true,
    ReconcileGc? collector,
    ReconcileUnitGuard? guard,
  }) => (collector ?? gc()).gcStep(
    guard: authorized ? (guard ?? f.AuthorizedGuard(scope)) : null,
    budgetTime: const Duration(minutes: 1),
  );
  Future<void> record({String id = eventId, bool noAck = false}) =>
      source.h.db.transaction((tx) async {
        final st = SqlV3State(tx, scope);
        await join.recordQuarantined(
          st,
          id,
          noAck ? null : await st.read('qack:$id'),
        );
      });
  Future<String> prepare({int candidates = 1}) async {
    await gc().recordReopen(guard: f.AuthorizedGuard(scope));
    final out = await step();
    expect(out.recorded, candidates);
    expect(out.deleted, 0);
    expect(out.decisions.where((d) => d.rule == 'C5').length, candidates);
    expect(gateCalls, 0, reason: 'D7 cannot run in RecordedOnly');
    return source.rawValue('gcres:$eventId');
  }

  Future<void> reopen({bool advance = true}) async {
    if (advance) source.now = source.now.add(const Duration(days: 15));
    await source.h.reopen();
    await gc().recordReopen(guard: f.AuthorizedGuard(scope));
  }

  Future<Map<String, String>> payloads({String id = eventId}) async => {
    for (final prefix in ['qbatch:', 'qack:'])
      '$prefix$id': await source.rawValue('$prefix$id'),
  };
  Future<void> expectKept(Map<String, String> before, String pin) async {
    for (final e in before.entries) {
      expect(await source.rawValue(e.key), e.value);
    }
    expect(await source.rawValue('gcres:$eventId'), pin);
    expect(await state.read('qevidence:$eventId'), isNull);
  }

  Future<void> putRaw(String key, String raw) async {
    await source.h.db.rawInsert(
      'INSERT OR REPLACE INTO v3_client_state(scope,key,value) VALUES(?,?,?)',
      [scope, key, raw],
    );
  }
}

String encode(Object? v) => jsonEncode(v);
