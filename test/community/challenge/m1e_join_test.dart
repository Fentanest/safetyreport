// M1e table A: ACK-time join of a challenge with the stored ACK (real SQLite).

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/challenge/challenge_disposition.dart';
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
