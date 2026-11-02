// M1e table A: ACK-time join of a challenge with the stored ACK (real SQLite).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/challenge/challenge_disposition.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';

import 'm1e_support.dart';

class _NoSql implements V3State {
  final rows = <String, Map<String, Object?>>{};
  @override
  Future<Map<String, Object?>?> read(String key) async => rows[key];
  @override
  Future<void> write(String key, Map<String, Object?> value) async =>
      rows[key] = value;
  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) async => {
    for (final e in rows.entries)
      if (e.key.startsWith(prefix)) e.key: e.value,
  };
  @override
  Future<void> remove(String key) async => rows.remove(key);
}

void main() {
  late Harness h;
  setUp(() async => h = await Harness.open());
  tearDown(() => h.close());

  Future<String?> disp(String ackId) async {
    final d = await readChdisp(h.state, 'ack:$ackId');
    return d?.kind.code;
  }

  Future<String> sendOne(ChallengeApi api) async {
    await h.send(api);
    final ack = (await h.state.entries('ack:')).keys.single;
    return ack.substring('ack:'.length);
  }

  test('A7: open challenge + matching fence queues and records chdisp=queued',
      () async {
    final id = await sendOne(ChallengeApi(challenge: challengeJson()));
    expect(await disp(id), 'queued');
    final job = await h.store.get(challengeId);
    expect(job!.state, ChallengeQueueState.receivedPending);
    expect(job.challenge.accountId, account);
    expect(h.join.takeWake(), isTrue);
    expect(h.join.takeWake(), isFalse);
  });

  test('A1: no challenge → chdisp none, queue empty, ACK still stored',
      () async {
    final id = await sendOne(ChallengeApi());
    expect(await disp(id), 'none');
    expect(await h.store.all(), isEmpty);
    expect(await h.state.read('tracking:$id'), isNotNull);
  });

  test('A2: malformed challenge never blocks the ACK', () async {
    final id = await sendOne(ChallengeApi(challenge: {'id': 'bad'}));
    expect(await disp(id), 'bad');
    expect(await h.store.all(), isEmpty);
    expect(await h.state.read('tracking:$id'), isNotNull);
    expect(await h.state.read('batch:$id'), isNull); // settled
  });

  test('A3/A4: replay same is a no-op; different content is a recorded conflict',
      () async {
    await sendOne(ChallengeApi(challenge: challengeJson()));
    final before = jsonEncode((await h.store.all()).map((j) => j.challenge.toJson()).toList());
    // Same id, different nonce, through the join directly (a second copy).
    final other = challengeJson()..['nonce'] = 'n2';
    final body = (await h.state.entries('batch:')).values.isEmpty
        ? <String, Object?>{
            'request_id': 'r2',
            'account_id': account,
            'dataset_key': dataset,
            'connection_id': connection,
            'consent_grant_id': grant,
            'writer_epoch': 7,
          }
        : <String, Object?>{};
    final kind = await h.db.transaction((txn) async {
      final tx = SqlV3State(txn, 'scope-1');
      return (await h.join.applyAtAckTx(
        tx,
        ack: {'challenge': other},
        body: body,
        ackKey: 'late_ack:x:y',
      )).kind;
    });
    expect(kind, ChdispKind.conflict);
    expect(
      jsonEncode((await h.store.all()).map((j) => j.challenge.toJson()).toList()),
      before,
    );
    expect(await h.state.read('chfault:$challengeId'), isNotNull);
    final same = await h.db.transaction((txn) async => (await h.join.applyAtAckTx(
          SqlV3State(txn, 'scope-1'),
          ack: {'challenge': challengeJson()},
          body: body,
          ackKey: 'late_ack:x:z',
        )).kind);
    expect(same, ChdispKind.same);
  });

  for (final c in [
    ('account', () => challengeJson(acct: '88888888-8888-4888-8888-888888888888')),
    ('dataset', () => challengeJson(data: 'c' * 64)),
    ('connection', () => challengeJson(conn: '99999999-9999-4999-8999-999999999999')),
  ]) {
    test('A5: fence ${c.$1} mismatch → abandoned row, chdisp=fence, ACK settles',
        () async {
      final id = await sendOne(ChallengeApi(challenge: c.$2()));
      expect(await disp(id), 'fence');
      final job = (await h.store.all()).single;
      expect(job.state, ChallengeQueueState.abandoned);
      expect(job.lastError, 'fence:${c.$1}');
      expect(await h.state.read('tracking:$id'), isNotNull);
    });
  }

  test('A5: live grant/epoch changed after the request was fixed → fence',
      () async {
    h.ctx = liveContext(epoch: 8); // request carries epoch 7
    final id = await sendOne(ChallengeApi(challenge: challengeJson()));
    expect(await disp(id), 'fence');
    expect((await h.store.all()).single.lastError, 'fence:epoch');
    h.ctx = liveContext();
  });

  test('A5: no live context fails closed', () async {
    h.ctx = null;
    final id = await sendOne(ChallengeApi(challenge: challengeJson()));
    expect(await disp(id), 'fence');
  });

  test('A6: expired at ACK → expired row, chdisp=expired', () async {
    final id = await sendOne(
      ChallengeApi(
        challenge: challengeJson(
          issued: t0.subtract(const Duration(hours: 2)),
          expires: t0.subtract(const Duration(hours: 1)),
        ),
      ),
    );
    expect(await disp(id), 'expired');
    expect((await h.store.all()).single.state, ChallengeQueueState.expired);
  });

  test('I-E2/3: ACK, chdisp and queue row are one transaction (rollback)',
      () async {
    await expectLater(
      h.db.transaction((txn) async {
        final tx = SqlV3State(txn, 'scope-1');
        await h.join.applyAtAckTx(
          tx,
          ack: {'challenge': challengeJson()},
          body: {
            'request_id': 'r',
            'account_id': account,
            'dataset_key': dataset,
            'connection_id': connection,
            'consent_grant_id': grant,
            'writer_epoch': 7,
          },
          ackKey: 'ack:rb',
        );
        throw StateError('abort after join');
      }),
      throwsA(isA<StateError>()),
    );
    expect(await h.store.all(), isEmpty);
    expect(await readChdisp(h.state, 'ack:rb'), isNull);
  });

  test('I-E2: a non-SQL state cannot store an ACK with a challenge', () async {
    final s = _NoSql();
    await expectLater(
      h.join.applyAtAckTx(
        s,
        ack: {'challenge': challengeJson()},
        body: const {},
        ackKey: 'ack:z',
      ),
      throwsA(isA<V3StorageWait>()),
    );
    expect(s.rows, isEmpty);
    // No-challenge and malformed ACKs still record their disposition.
    expect(
      (await h.join.applyAtAckTx(s, ack: {'challenge': null}, body: const {}, ackKey: 'ack:n')).kind,
      ChdispKind.none,
    );
  });

  test('chdisp is write-once', () async {
    await writeChdisp(h.state, 'ack:w', const Chdisp(ChdispKind.queued));
    expect(await writeChdisp(h.state, 'ack:w', const Chdisp(ChdispKind.none)), isFalse);
    expect((await readChdisp(h.state, 'ack:w'))!.kind, ChdispKind.queued);
  });

  test('S4\': unverified late copy is held or untrusted, never queued', () async {
    final api = ChallengeApi(challenge: challengeJson(), unknownStatus: true);
    await h.send(api); // ack_unknown → waits; challenge must not queue
    expect(await h.store.all(), isEmpty);
    final id = (await h.state.entries('ack:')).keys.single.substring(4);
    expect(await readChdisp(h.state, 'ack:$id'), isNull); // not verified yet
  });

  test('quarantined copy records chdisp:qack and queues nothing', () async {
    // A copy-level GC gate needs an actual stored copy before its disposition.
    await h.state.write('qack:e1', {'challenge': challengeJson()});
    await h.db.transaction((txn) async {
      await h.join.recordQuarantined(
        SqlV3State(txn, 'scope-1'),
        'e1',
        {'challenge': challengeJson()},
      );
    });
    expect((await readChdisp(h.state, 'qack:e1'))!.reason, 'had_challenge');
    expect(await h.store.all(), isEmpty);
    expect(await const StoredChdispGate().qackDisposed(h.state, 'e1'), isTrue);
    expect(await const StoredChdispGate().qackDisposed(h.state, 'nope'), isFalse);
  });
}
