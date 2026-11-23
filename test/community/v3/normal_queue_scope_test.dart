import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'upload_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final context = <String, Object?>{
    'dataset_key': 'd',
    'consent_grant_id': 'g',
    'connection_id': 'c',
    'writer_epoch': 7,
  };
  String scope({
    String namespace = 'n',
    String owner = 'o',
    String local = 'l',
    Map<String, Object?>? ctx,
  }) => v3NormalQueueScope(
    namespace: namespace,
    owner: owner,
    local: local,
    context: ctx ?? context,
  );
  test(
    'queue identity includes namespace/owner/local/grant/binding but not session',
    () {
      final original = scope();
      expect(scope(ctx: {...context, 'session_id': 'renewed'}), original);
      for (final different in [
        scope(namespace: 'n2'),
        scope(owner: 'o2'),
        scope(local: 'l2'),
        scope(ctx: {...context, 'dataset_key': 'd2'}),
        scope(ctx: {...context, 'consent_grant_id': 'g2'}),
        scope(ctx: {...context, 'connection_id': 'c2'}),
        scope(ctx: {...context, 'writer_epoch': 8}),
      ]) {
        expect(different, isNot(original));
      }
    },
  );
  late Directory dir;
  late CommunityStore store;
  late V3SourceQueue queue;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('normal-queue-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    queue = V3SourceQueue(
      store.db,
      scope(),
      current: (_) async => true,
      writeExecutor: store.transaction,
    );
    await queue.initialize();
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  Future<String> add(String id, int priority) => store.transaction(
    (tx) async => (await queue.enqueueIn(
      tx,
      V3SourceItem(id, 'ready', fixture.input(id)),
      priority: priority,
    )).itemId,
  );
  test(
    'twenty budget reserves history and preserves same-identity backoff',
    () async {
      for (var i = 1; i <= 25; i++) {
        await add('fresh-$i', i);
      }
      await add('history', 0);
      final window = await queue.selectionWindow(1000);
      expect(window.take(19).map((r) => r['source_id']), [
        for (var i = 25; i >= 7; i--) 'fresh-$i',
      ]);
      expect(window[19]['source_id'], 'history');
      final item = (await queue.pending(limit: 1)).single;
      await queue.defer(
        item['item_id'] as String,
        retryCount: 4,
        nextRetryMs: 5000,
      );
      expect(await add('fresh-25', 100), item['item_id']);
      final row = (await store.db.query(
        'v3_source_queue',
        where: 'item_id=?',
        whereArgs: [item['item_id']],
      )).single;
      expect(row['priority'], 100);
      expect(row['retry_count'], 4);
      expect(row['next_retry_ms'], 5000);
      expect(
        (await queue.selectionWindow(1000)).map((r) => r['source_id']),
        isNot(contains('fresh-25')),
      );
    },
  );
  test(
    'without history one slot reaches the oldest waiting fresh source',
    () async {
      for (var i = 1; i <= 25; i++) {
        await add('fresh-$i', i);
      }
      expect((await queue.selectionWindow(0))[19]['source_id'], 'fresh-1');
    },
  );
  test(
    'an incomplete cursor cannot be reset; actual EOF permits another pass',
    () async {
      await store.db.execute('CREATE TABLE reports(ID TEXT PRIMARY KEY)');
      final batch = store.db.batch();
      for (var i = 1; i <= 41; i++) {
        batch.insert('reports', {'ID': i.toString().padLeft(4, '0')});
      }
      await batch.commit(noResult: true);
      final source = V3StoredSource(
        db: store.db,
        current: () async => true,
        load: (id) async =>
            RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id)),
      );
      await queue.captureNext(source);
      final before = await queue.cursor();
      await expectLater(queue.beginNextPass(), throwsStateError);
      expect(await queue.cursor(), before);
      await queue.captureNext(source);
      expect((await queue.cursor())!['after_id'], '0040');
      await queue.captureNext(source);
      expect((await queue.cursor())!['complete'], 1);
      await queue.beginNextPass();
      expect(await queue.cursor(), isNull);
    },
  );
  test(
    'priority migration is idempotent and keeps legacy rows/state intact',
    () async {
      await store.db.execute('DROP TABLE v3_source_queue');
      await store.db.execute(
        "CREATE TABLE v3_source_queue(position INTEGER PRIMARY KEY AUTOINCREMENT,scope TEXT NOT NULL,item_id TEXT NOT NULL UNIQUE,source_id TEXT NOT NULL,identity TEXT NOT NULL,source_state TEXT NOT NULL,input_json TEXT,supersedes_id TEXT,delivery TEXT NOT NULL DEFAULT 'pending',retry_count INTEGER NOT NULL DEFAULT 0,next_retry_ms INTEGER)",
      );
      await store.db.insert('v3_source_queue', {
        'scope': 'old-scope',
        'item_id': 'old-item',
        'source_id': 'old-source',
        'identity': 'old-hash',
        'source_state': 'ready',
        'retry_count': 3,
        'next_retry_ms': 1234,
        'delivery': 'delivered',
      });
      final original = (await store.db.query('v3_source_queue')).single;
      await queue.initialize();
      await queue.initialize();
      final migrated = (await store.db.query('v3_source_queue')).single;
      for (final key in original.keys) {
        expect(migrated[key], original[key]);
      }
      expect(migrated['priority'], 0);
      final plan = await store.db.rawQuery(
        "EXPLAIN QUERY PLAN SELECT * FROM v3_source_queue WHERE scope=? AND delivery='pending' AND priority>0 ORDER BY priority DESC,position LIMIT 100",
        [scope()],
      );
      expect(plan.toString(), contains('v3_source_queue_priority'));
    },
  );
}
