import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'upload_test.dart' as fixture;

// P1-1: queue 트랜잭션 안의 fence가 store.db를 트랜잭션 밖에서 읽으면
// sqflite가 교착한다. 실제 CommunityStore + 실제 트랜잭션으로 재현한다.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late Database personal;
  late String path;

  Map<String, Object?> ctx() => {
        'contributor_fingerprint': 'f',
        'connection_id': 'c',
        'writer_epoch': 7,
        'dataset_key': 'd',
        'consent_grant_id': 'g',
      };

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('v3-deadlock-');
    path = '${dir.path}/community.db';
    store = await CommunityStore.open(
        path: path, factory: databaseFactoryFfi);
    await store.setMeta('local_dataset_id', 'local-1');
    await store.setContext(ctx());
    await store.acquireLease(
        'upload', 'owner-1', const Duration(minutes: 5));
    personal = await databaseFactoryFfi.openDatabase('${dir.path}/p.db');
    await personal.execute('CREATE TABLE reports(ID TEXT PRIMARY KEY)');
  });

  tearDown(() async {
    await personal.close();
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  Future<void> rows(int n) async {
    final batch = personal.batch();
    for (var i = 1; i <= n; i++) {
      batch.insert('reports', {'ID': i.toString().padLeft(4, '0')});
    }
    await batch.commit(noResult: true);
  }

  V3StoredSource source() => V3StoredSource(
        db: personal,
        current: () async => true,
        load: (id) async => RawSnapshotLoad(
            RawSnapshotState.ready, fixture.input(id)),
      );

  test('executor-aware fence finishes capture inside a store transaction',
      () async {
    await rows(3);
    final queue = V3SourceQueue(
      store.db,
      'owner-1/d/local-1',
      current: v3QueueFence(
          store: store, local: 'local-1', context: ctx()),
    );
    await queue.initialize();
    await queue
        .captureNext(source())
        .timeout(const Duration(seconds: 15));
    expect(await queue.pendingCount(), 3);
    await queue
        .beginNextPass()
        .timeout(const Duration(seconds: 15));
  });

  test('failed uploads do not grow the queue beyond the cap', () async {
    await rows(45);
    final queue = V3SourceQueue(
      store.db,
      'owner-1/d/local-1',
      current: v3QueueFence(
          store: store, local: 'local-1', context: ctx()),
    );
    await queue.initialize();
    for (var i = 0; i < 5; i++) {
      // 업로드 실패를 모사: ack하지 않는다.
      final drain = await collectV3OutboxInputs(
        source: source(),
        queue: queue,
      ).timeout(const Duration(seconds: 15));
      expect(drain.inputs, hasLength(20));
    }
    expect(await queue.pendingCount(), 20);
    // 성공하면 비워지고 다음 20건이 들어간다.
    final drain = await collectV3OutboxInputs(
        source: source(), queue: queue);
    await queue.acknowledge(drain.deliveredIds);
    expect(await queue.pendingCount(), 0);
    final next = await collectV3OutboxInputs(
        source: source(), queue: queue);
    expect(next.inputs, hasLength(20));
    expect((await queue.pending()).first['source_id'], '0021');
  });
}
