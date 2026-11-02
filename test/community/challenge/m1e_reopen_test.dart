// M1e: durability across closing and reopening a file-backed database.
// (A forced process kill is NOT exercised here; this covers commit-then-reopen
// and rollback-then-reopen with the real SQLite file.)
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/challenge/challenge_disposition.dart';
import 'package:safetyreport/community/challenge/challenge_join.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'm1e_support.dart';

void main() {
  sqfliteFfiInit();
  test('ACK + chdisp + queue row survive reopen; a rolled-back join leaves none',
      () async {
    final dir = await Directory.systemTemp.createTemp('m1e-reopen-');
    final path = '${dir.path}/c.db';
    try {
      var db = await databaseFactoryFfi.openDatabase(path);
      await SqlV3State(db, 's').initialize();
      await ChallengeStore.initialize(db);
      final join = V3ChallengeJoin(
        owner: account,
        liveContext: (ex) async => liveContext(),
        now: () => t0,
      );
      final body = {
        'request_id': 'r',
        'account_id': account,
        'dataset_key': dataset,
        'connection_id': connection,
        'consent_grant_id': grant,
        'writer_epoch': 7,
      };
      // rolled back: nothing is left
      try {
        await db.transaction((txn) async {
          await join.applyAtAckTx(SqlV3State(txn, 's'),
              ack: {'challenge': challengeJson()}, body: body, ackKey: 'ack:a');
          throw StateError('crash before commit');
        });
      } catch (_) {}
      expect(await ChallengeStore(db, 's').all(), isEmpty);
      // committed
      await db.transaction((txn) async {
        final tx = SqlV3State(txn, 's');
        await tx.write('ack:a', {'challenge': challengeJson()});
        await join.applyAtAckTx(tx,
            ack: {'challenge': challengeJson()}, body: body, ackKey: 'ack:a');
      });
      await db.close();
      db = await databaseFactoryFfi.openDatabase(path);
      final s = SqlV3State(db, 's');
      expect((await readChdisp(s, 'ack:a'))!.kind, ChdispKind.queued);
      final job = (await ChallengeStore(db, 's').all()).single;
      expect(job.state, ChallengeQueueState.receivedPending);
      expect(await ChallengeStore(db, 's').nextReceivedDue(t0), t0);
      await db.close();
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
