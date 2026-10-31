import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'upload_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Database personal, queueDb;
  late V3SourceQueue queue;
  bool current = true;
  Future<void> openQueue() async {
    queueDb = await databaseFactoryFfi.openDatabase('${dir.path}/queue.db');
    queue = V3SourceQueue(
      queueDb,
      'owner/dataset/local/binding',
      current: (_) async => current,
    );
    await queue.initialize();
  }

  setUp(() async {
    sqfliteFfiInit();
    current = true;
    dir = await Directory.systemTemp.createTemp('v3-source-');
    personal = await databaseFactoryFfi.openDatabase('${dir.path}/personal.db');
    await personal.execute('CREATE TABLE reports(ID TEXT PRIMARY KEY)');
    await openQueue();
  });
  tearDown(() async {
    await personal.close();
    await queueDb.close();
    await dir.delete(recursive: true);
  });
  Future<void> rows(int n) async {
    final batch = personal.batch();
    for (var i = 1; i <= n; i++) {
      batch.insert('reports', {'ID': i.toString().padLeft(4, '0')});
    }
    await batch.commit(noResult: true);
  }

  V3StoredSource source({Future<RawSnapshotLoad> Function(String)? load}) =>
      V3StoredSource(
        db: personal,
        current: () async => current,
        load:
            load ??
            (id) async =>
                RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id)),
      );
  Future<int> count() async =>
      (await queueDb.rawQuery(
            'SELECT COUNT(*) n FROM v3_source_queue',
          )).single['n']
          as int;

  test(
    'all 45 sources are captured in bounded pages across DB reopen; no fabricated ACK',
    () async {
      await rows(45);
      expect(await queue.captureNext(source()), 20);
      await queueDb.close();
      await openQueue();
      expect(await queue.captureNext(source()), 20);
      expect(await queue.captureNext(source()), 5);
      expect(await queue.captureNext(source()), 0);
      expect(await count(), 45);
      expect(await queue.pending(), hasLength(20));
      final states = await queueDb.rawQuery(
        'SELECT DISTINCT delivery FROM v3_source_queue',
      );
      expect(states, [
        {'delivery': 'pending'},
      ]);
      expect((await queue.pending()).first['source_id'], '0001');
    },
  );
  test(
    'missing/corrupt/unsupported/unavailable/large remain distinct, following ready row survives',
    () async {
      await rows(6);
      await queue.captureNext(
        source(
          load: (id) async {
            final n = int.parse(id);
            if (n <= 4) {
              return RawSnapshotLoad(
                [
                  RawSnapshotState.missing,
                  RawSnapshotState.corrupt,
                  RawSnapshotState.unsupported,
                  RawSnapshotState.unavailable,
                ][n - 1],
              );
            }
            return RawSnapshotLoad(
              RawSnapshotState.ready,
              fixture.input(id, n == 5 ? 1048576 : 20),
            );
          },
        ),
      );
      expect((await queue.pending()).map((r) => r['source_state']), [
        'missing',
        'corrupt',
        'unsupported',
        'unavailable',
        'raw_too_large',
        'ready',
      ]);
    },
  );
  test(
    'A -> B -> A preserves three immutable queued observations and replacement links',
    () async {
      await rows(1);
      for (final size in [20, 21, 20, 20]) {
        await queue.beginNextPass();
        await queue.captureNext(
          source(
            load: (id) async => RawSnapshotLoad(
              RawSnapshotState.ready,
              fixture.input(id, size),
            ),
          ),
        );
      }
      final items = await queue.pending();
      expect(items, hasLength(3));
      expect(items.map((i) => i['item_id']).toSet(), hasLength(3));
      expect(items[1]['supersedes_id'], items[0]['item_id']);
      expect(items[2]['supersedes_id'], items[1]['item_id']);
      expect(
        jsonDecode(items[0]['input_json'] as String)['raw'],
        jsonDecode(items[2]['input_json'] as String)['raw'],
      );
    },
  );
  test('20000 rows stay bounded across pages with a fixed upper snapshot',
      () async {
    final batch = personal.batch();
    for (var i = 1; i <= 20000; i++) {
      batch.insert('reports', {'ID': i.toString().padLeft(5, '0')});
    }
    await batch.commit(noResult: true);
    expect(await queue.captureNext(source()), 20);
    expect(await queue.captureNext(source()), 20);
    expect(await count(), 40);
    final cursor = await queueDb.query('v3_source_cursor');
    expect(cursor.single['after_id'], '00040');
    expect(cursor.single['upper_id'], '20000');
    expect(cursor.single['complete'], 0);
    final drained = await queue.pending(limit: 20);
    expect(drained.first['source_id'], '00001');
  });
  test('acknowledge removes drained items and the cursor keeps going',
      () async {
    await rows(45);
    expect(await queue.captureNext(source()), 20);
    final drained = await queue.pending(limit: 20);
    expect(drained, hasLength(20));
    final split = splitPendingDrain(drained, limit: 20);
    expect(split.inputs, hasLength(20));
    expect(await queue.acknowledge(split.ackIds), 20);
    expect(await queue.pending(), isEmpty);
    expect(await queue.captureNext(source()), 20);
    expect((await queue.pending()).first['source_id'], '0021');
  });
  test('drain skips rows without input but still acks them as observed',
      () async {
    await rows(3);
    await queue.captureNext(
      source(
          load: (id) async =>
              const RawSnapshotLoad(RawSnapshotState.missing)),
    );
    final drained = await queue.pending();
    expect(drained, hasLength(3));
    final split = splitPendingDrain(drained);
    expect(split.inputs, isEmpty);
    expect(split.ackIds, hasLength(3));
    expect(await queue.acknowledge(split.ackIds), 3);
    expect(await queue.pending(), isEmpty);
  });
  test(
    'transaction failure rolls back items and cursor, retry loses no row',
    () async {
      await rows(10);
      await queueDb.execute(
        "CREATE TRIGGER fail_source BEFORE INSERT ON v3_source_queue WHEN NEW.source_id='0005' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END",
      );
      await expectLater(
        queue.captureNext(source()),
        throwsA(isA<DatabaseException>()),
      );
      expect(await count(), 0);
      expect(await queueDb.query('v3_source_cursor'), isEmpty);
      await queueDb.execute('DROP TRIGGER fail_source');
      expect(await queue.captureNext(source()), 10);
    },
  );
  test('concurrent stale capture cannot rewind the durable cursor', () async {
    await rows(25);
    final entered = Completer<void>(), release = Completer<void>();
    var first = true;
    final slow = queue.captureNext(
      source(
        load: (id) async {
          if (first) {
            first = false;
            entered.complete();
            await release.future;
          }
          return RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id));
        },
      ),
    );
    await entered.future;
    expect(await queue.captureNext(source()), 20);
    final rejected = expectLater(slow, throwsStateError);
    release.complete();
    await rejected;
    expect(await count(), 20);
    expect(await queue.captureNext(source()), 5);
  });
  test(
    'scope loss never advances discovery or adopts another scope queue',
    () async {
      await rows(2);
      await expectLater(
        queue.captureNext(
          source(
            load: (id) async {
              current = false;
              return RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id));
            },
          ),
        ),
        throwsStateError,
      );
      expect(await count(), 0);
      expect(await queueDb.query('v3_source_cursor'), isEmpty);
      current = true;
      await queue.captureNext(source());
      final other = V3SourceQueue(
        queueDb,
        'other-owner/dataset/local/binding',
        current: (_) async => true,
      );
      expect(await other.pending(), isEmpty);
    },
  );
  test('source DB failure is not an empty completed pass', () async {
    await personal.execute('DROP TABLE reports');
    await expectLater(
      queue.captureNext(source()),
      throwsA(isA<DatabaseException>()),
    );
    expect(await queueDb.query('v3_source_cursor'), isEmpty);
  });
}
