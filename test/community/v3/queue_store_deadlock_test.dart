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
    store = await CommunityStore.open(scopeRoot: '$path.scope', 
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

  test('an unsendable row never stalls the queue; new reports still go out',
      () async {
    await rows(5);
    final sizes = <String, int>{};
    V3StoredSource flaky() => V3StoredSource(
          db: personal,
          current: () async => true,
          load: (id) async {
            if (id == '0001') {
              return const RawSnapshotLoad(RawSnapshotState.unavailable);
            }
            return RawSnapshotLoad(RawSnapshotState.ready,
                fixture.input(id, sizes[id] ?? 20));
          },
        );
    final queue = V3SourceQueue(
      store.db,
      'owner-1/d/local-1',
      current: v3QueueFence(
          store: store, local: 'local-1', context: ctx()),
    );
    await queue.initialize();
    Future<V3OutboxDrain> collect() => collectV3OutboxInputs(
          source: flaky(),
          queue: queue,
        ).timeout(const Duration(seconds: 15));
    // run 1: 0001은 재시도 예약, 0002~0005가 나간다.
    var drain = await collect();
    expect(drain.inputs.map((i) => i['source_report_id']),
        ['0002', '0003', '0004', '0005']);
    expect(await queue.acknowledge(drain.deliveredIds), 4);
    // run 2: 0001은 backoff라 건너뛰고, 새 pass가 시작된다.
    drain = await collect();
    expect(drain.inputs, isEmpty);
    // 새 신고가 들어오면 다음 수집에서 전송된다(큐 정지 없음).
    final batch = personal.batch();
    batch.insert('reports', {'ID': '0006'});
    batch.insert('reports', {'ID': '0007'});
    await batch.commit(noResult: true);
    drain = await collect();
    expect(drain.inputs.map((i) => i['source_report_id']),
        ['0006', '0007']);
    expect(await queue.acknowledge(drain.deliveredIds), 2);
    // 0001은 pending으로 남아 있고, 전송 대상에는 한 번도 없었다.
    final rest = await queue.pending();
    expect(rest.map((r) => r['source_id']), ['0001']);
  });
  test('a row that changes between capture and send is superseded at once',
      () async {
    await rows(2);
    var secondCall = false;
    V3StoredSource shifting() => V3StoredSource(
          db: personal,
          current: () async => true,
          load: (id) async {
            if (id == '0001' && secondCall) {
              return RawSnapshotLoad(RawSnapshotState.ready,
                  fixture.input(id, 21));
            }
            return RawSnapshotLoad(RawSnapshotState.ready,
                fixture.input(id));
          },
        );
    final queue = V3SourceQueue(
      store.db,
      'owner-1/d/local-1',
      current: v3QueueFence(
          store: store, local: 'local-1', context: ctx()),
    );
    await queue.initialize();
    // capture는 size 20으로 찾는다.
    expect(await queue.captureNext(shifting()), 2);
    // drain 때는 0001이 바뀌어 있다 → 즉시 superseded, 보내지 않는다.
    secondCall = true;
    final drain = await collectV3OutboxInputs(
      source: shifting(),
      queue: queue,
    ).timeout(const Duration(seconds: 15));
    expect(drain.inputs.map((i) => i['source_report_id']), ['0002']);
    final all = await store.db.query('v3_source_queue',
        where: 'scope=? AND source_id=?',
        whereArgs: ['owner-1/d/local-1', '0001']);
    expect(all.single['delivery'], 'superseded');
    // 다음 pass에서 현재 상태로 다시 찾는다.
    await queue.beginNextPass();
    expect(await queue.captureNext(shifting()), 1);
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
