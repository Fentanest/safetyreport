import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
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
    'requeueForReupload writes its provenance in the same transaction',
    () async {
      expect(
        await queue.requeueForReupload(
          '0001',
          'reupload:req-1:3',
          (tx) async {},
          attribution: {
            'project_namespace': 'ns',
            'owner': 'owner',
            'contributor_fingerprint': 'fp',
            'local_dataset_id': 'local',
            'dataset_key': 'dataset',
            'consent_grant_id': 'grant',
            'connection_id': 'connection',
            'writer_epoch': 7,
          },
        ),
        isTrue,
      );
      final row = (await queue.pending()).single;
      final itemId = row['item_id'] as String;
      final stored = await queueDb.query(
        'meta',
        where: 'key=?',
        whereArgs: [v3ReuploadSourceKey(queue.scope, itemId)],
      );
      expect(stored, hasLength(1));
      expect(jsonDecode(stored.single['value'] as String), {
        'source_id': '0001',
        'initial_identity': 'reupload:req-1:3',
        'resolved_identity': null,
        'project_namespace': 'ns',
        'owner': 'owner',
        'contributor_fingerprint': 'fp',
        'local_dataset_id': 'local',
        'dataset_key': 'dataset',
        'consent_grant_id': 'grant',
        'connection_id': 'connection',
        'writer_epoch': 7,
      });
      await queue.setIdentity(itemId, 'resolved-hash', 'ready');
      final updated = jsonDecode(
        (await queueDb.query(
              'meta',
              where: 'key=?',
              whereArgs: [v3ReuploadSourceKey(queue.scope, itemId)],
            )).single['value']
            as String,
      );
      expect(updated['resolved_identity'], 'resolved-hash');
      expect(updated['initial_identity'], 'reupload:req-1:3');
      expect((await queue.pending()).single['identity'], 'resolved-hash');
    },
  );

  test(
    'a failing requeue bookkeeping callback rolls back the row and provenance',
    () async {
      await expectLater(
        queue.requeueForReupload('0001', 'reupload:req-2:4', (tx) async {
          throw StateError('bookkeeping failed');
        }, attribution: const {}),
        throwsStateError,
      );
      expect(await count(), 0);
      expect(
        await queueDb.query(
          'meta',
          where: 'key LIKE ?',
          whereArgs: ['$v3ReuploadSourcePrefix%'],
        ),
        isEmpty,
      );
    },
  );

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
    'A -> B -> A keeps one pending observation with a replacement chain',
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
      final pending = await queue.pending();
      expect(pending, hasLength(1));
      final all = await queueDb.query('v3_source_queue', orderBy: 'position');
      expect(all, hasLength(3));
      expect(all.map((r) => r['delivery']), [
        'superseded',
        'superseded',
        'pending',
      ]);
      expect(all[1]['supersedes_id'], all[0]['item_id']);
      expect(all[2]['supersedes_id'], all[1]['item_id']);
      // Queue rows carry no payload; same content means same identity.
      expect(all[0]['identity'], all[2]['identity']);
      expect(all[0]['identity'], isNot(all[1]['identity']));
    },
  );
  test('ABA across acknowledge keeps the supersede chain', () async {
    await rows(1);
    V3StoredSource sized(int size) => source(
      load: (id) async =>
          RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id, size)),
    );
    expect(await queue.captureNext(sized(20)), 1);
    final first = (await queue.pending()).single['item_id'] as String;
    await queue.acknowledge([first]);
    await queue.beginNextPass();
    expect(await queue.captureNext(sized(21)), 1);
    final second = await queue.pending();
    expect(second.single['supersedes_id'], first);
    await queue.acknowledge([second.single['item_id'] as String]);
    await queue.beginNextPass();
    expect(await queue.captureNext(sized(20)), 1);
    final third = await queue.pending();
    expect(third.single['supersedes_id'], second.single['item_id']);
  });
  test(
    '20000 rows stay bounded across pages with a fixed upper snapshot',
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
    },
  );
  test('acknowledge marks delivered and the cursor keeps going', () async {
    await rows(45);
    expect(await queue.captureNext(source()), 20);
    final drained = await queue.pending(limit: 20);
    expect(drained, hasLength(20));
    expect(
      await queue.acknowledge(drained.map((r) => r['item_id'] as String)),
      20,
    );
    expect(await queue.pending(), isEmpty);
    expect(await queue.captureNext(source()), 20);
    expect((await queue.pending()).first['source_id'], '0021');
  });
  test('delivered rows are not requeued in the next pass', () async {
    await rows(3);
    expect(await queue.captureNext(source()), 3);
    final drained = await queue.pending();
    expect(
      await queue.acknowledge(drained.map((r) => r['item_id'] as String)),
      3,
    );
    await queue.beginNextPass();
    expect(await queue.captureNext(source()), 0);
    expect(await queue.pending(), isEmpty);
  });
  test('changed content is requeued once with a supersede link', () async {
    await rows(1);
    expect(
      await queue.captureNext(
        source(
          load: (id) async =>
              RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id, 20)),
        ),
      ),
      1,
    );
    await queue.acknowledge(
      (await queue.pending()).map((r) => r['item_id'] as String),
    );
    await queue.beginNextPass();
    expect(
      await queue.captureNext(
        source(
          load: (id) async =>
              RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id, 21)),
        ),
      ),
      1,
    );
    final items = await queue.pending();
    expect(items, hasLength(1));
    expect(items.single['supersedes_id'], isNotNull);
    // Unchanged third pass adds nothing.
    final head = items.single['item_id'];
    await queue.acknowledge([head as String]);
    await queue.beginNextPass();
    expect(
      await queue.captureNext(
        source(
          load: (id) async =>
              RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id, 21)),
        ),
      ),
      0,
    );
  });
  test(
    'unavailable stays pending and is retried, final states are delivered',
    () async {
      await rows(4);
      await queue.captureNext(
        source(
          load: (id) async {
            final n = int.parse(id);
            if (n == 1) {
              return const RawSnapshotLoad(RawSnapshotState.unavailable);
            }
            if (n == 2) {
              return const RawSnapshotLoad(RawSnapshotState.missing);
            }
            return RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id));
          },
        ),
      );
      final drained = await queue.pending();
      expect(drained, hasLength(4));
      final byState = {
        for (final r in drained) r['source_id']: r['source_state'],
      };
      expect(byState, {
        '0001': 'unavailable',
        '0002': 'missing',
        '0003': 'ready',
        '0004': 'ready',
      });
      // Only final states are marked delivered; unavailable is retried.
      final finalIds = drained
          .where((r) => v3FinalSourceStates.contains(r['source_state']))
          .map((r) => r['item_id'] as String);
      expect(await queue.acknowledge(finalIds), 1);
      final rest = await queue.pending();
      expect(rest.map((r) => r['source_id']), ['0001', '0003', '0004']);
      await queue.beginNextPass();
      // 0001(unavailable→ready)과 0002(missing→ready)가 바뀌어 각각 1건씩
      // 다시 들어간다. 0003·0004는 그대로라 0건이다.
      expect(await queue.captureNext(source()), 2);
      // The recovered row is requeued exactly once; the stale unavailable
      // observation is superseded at insert so it never stalls the queue.
      final recovered = (await queue.pending()).where(
        (r) => r['source_id'] == '0001',
      );
      expect(recovered, hasLength(1));
      expect(recovered.single['source_state'], 'ready');
    },
  );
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
  test('superseded rows do not block rediscovery of live content', () async {
    await rows(1);
    expect(await queue.captureNext(source()), 1);
    final id = (await queue.pending()).single['item_id'] as String;
    expect(await queue.markSuperseded([id]), 1);
    await queue.beginNextPass();
    // 같은 내용이어도 superseded는 중복 판단에서 빠지므로 다시 들어간다.
    // 살아 있는 head가 없으므로 supersedes_id는 비어 있다.
    expect(await queue.captureNext(source()), 1);
    final again = await queue.pending();
    expect(again, hasLength(1));
    expect(again.single['supersedes_id'], isNull);
  });
  test(
    'P2-B(1) transient reload failure is deferred, then sent next pass',
    () async {
      await rows(1);
      var tick = DateTime.utc(2026, 10, 28);
      var calls = 0;
      V3StoredSource flaky() => V3StoredSource(
        db: personal,
        current: () async => true,
        load: (id) async {
          calls++;
          if (calls == 2) {
            return const RawSnapshotLoad(RawSnapshotState.unavailable);
          }
          return RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id));
        },
      );
      Future<V3OutboxDrain> collect() =>
          collectV3OutboxInputs(source: flaky(), queue: queue, now: () => tick);
      // capture는 ready, drain 재조회는 일시 실패 → supersede가 아니라 defer.
      var drain = await collect();
      expect(drain.inputs, isEmpty);
      var row = (await queueDb.query('v3_source_queue')).single;
      expect(row['delivery'], 'pending');
      expect(row['retry_count'], 1);
      // backoff(retry 1 → 30m)가 지나면 다음 pass에서 전송된다.
      // superseded가 아니다.
      tick = tick.add(const Duration(minutes: 31));
      drain = await collect();
      expect(drain.inputs.map((i) => i['source_report_id']), ['0001']);
      expect(await queue.acknowledge(drain.deliveredIds), 1);
      row = (await queueDb.query('v3_source_queue')).single;
      expect(row['delivery'], 'delivered');
    },
  );
  test('P2-B(2) ABA reverts to the final content and sends it', () async {
    await rows(1);
    // capture A → drain B(stale) → capture B → drain A(stale) → capture A →
    // drain A(전송). collect 한 번에 pass가 이어진다.
    final sizes = [20, 21, 21, 20, 20, 20];
    var calls = 0;
    V3StoredSource shifting() => V3StoredSource(
      db: personal,
      current: () async => true,
      load: (id) async => RawSnapshotLoad(
        RawSnapshotState.ready,
        fixture.input(id, sizes[calls++ % sizes.length]),
      ),
    );
    final drain = await collectV3OutboxInputs(source: shifting(), queue: queue);
    expect(drain.inputs.map((i) => i['source_report_id']), ['0001']);
    expect(await queue.acknowledge(drain.deliveredIds), 1);
    // 최종 A가 전송됐고, 중간 상태는 superseded로만 남는다.
    final states = await queueDb.query(
      'v3_source_queue',
      columns: ['source_state', 'delivery'],
      orderBy: 'position',
    );
    expect(states.last['delivery'], 'delivered');
    expect(states.where((r) => r['delivery'] == 'pending'), isEmpty);
  });
  test('P2-B(3) a real replacement keeps the old row delivered', () async {
    await rows(1);
    var drain = await collectV3OutboxInputs(source: source(), queue: queue);
    expect(drain.inputs, hasLength(1));
    expect(await queue.acknowledge(drain.deliveredIds), 1);
    // 내용이 바뀌면 새 identity 행이 들고, 옛 delivered 행은 그대로 둔다.
    await queue.beginNextPass();
    expect(
      await queue.captureNext(
        source(
          load: (id) async =>
              RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id, 21)),
        ),
      ),
      1,
    );
    final rowsNow = await queueDb.query('v3_source_queue', orderBy: 'position');
    expect(rowsNow, hasLength(2));
    expect(rowsNow[0]['delivery'], 'delivered');
    expect(rowsNow[1]['supersedes_id'], rowsNow[0]['item_id']);
    drain = await collectV3OutboxInputs(
      source: source(
        load: (id) async =>
            RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id, 21)),
      ),
      queue: queue,
    );
    expect(drain.inputs.map((i) => i['source_report_id']), ['0001']);
  });
  test('exhausted rows stop retrying and leave a terminal state', () async {
    await rows(1);
    var tick = DateTime.utc(2026, 10, 28);
    V3StoredSource down() => V3StoredSource(
      db: personal,
      current: () async => true,
      load: (id) async => const RawSnapshotLoad(RawSnapshotState.unavailable),
    );
    Future<V3OutboxDrain> collect() =>
        collectV3OutboxInputs(source: down(), queue: queue, now: () => tick);
    V3OutboxDrain? found;
    for (var i = 0; i < 12 && found == null; i++) {
      tick = tick.add(const Duration(hours: 3));
      final d = await collect();
      if (d.exhausted.isNotEmpty) found = d;
    }
    expect(found, isNotNull);
    expect(found!.exhausted.single.retries, v3MaxDeferRetries);
    final row = (await queueDb.query('v3_source_queue')).single;
    expect(row['source_state'], 'unavailable_exhausted');
    // pass·cap 계산에서 빠진다.
    expect(await queue.pendingActionableCount(tick.millisecondsSinceEpoch), 0);
  });
  test('recovered rows refresh their identity and do not requeue', () async {
    await rows(1);
    var ready = false;
    V3StoredSource flap() => V3StoredSource(
      db: personal,
      current: () async => true,
      load: (id) async => ready
          ? RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id))
          : const RawSnapshotLoad(RawSnapshotState.unavailable),
    );
    expect(await queue.captureNext(flap()), 1);
    ready = true;
    final drain = await collectV3OutboxInputs(source: flap(), queue: queue);
    expect(drain.inputs, hasLength(1));
    expect(await queue.acknowledge(drain.deliveredIds), 1);
    await queue.beginNextPass();
    // identity가 ready로 고쳐졌으므로 같은 내용은 다시 들어가지 않는다.
    expect(await queue.captureNext(flap()), 0);
  });
  test('pending() can exclude backoff rows from the scan window', () async {
    await rows(2);
    expect(await queue.captureNext(source()), 2);
    final ids = (await queue.pending())
        .map((r) => r['item_id'] as String)
        .toList();
    await queue.defer(
      ids.first,
      retryCount: 1,
      nextRetryMs: DateTime.now().millisecondsSinceEpoch + 3600000,
    );
    expect(await queue.pending(), hasLength(2));
    expect(
      await queue.pending(
        actionableNowMs: DateTime.now().millisecondsSinceEpoch,
      ),
      hasLength(1),
    );
  });
  test(
    'P2-C outage ends mid-pass: expired exhausted rows send again',
    () async {
      await rows(6);
      var tick = DateTime.utc(2026, 10, 28);
      var outage = true;
      final seen = <String>{};
      V3StoredSource flaky() => V3StoredSource(
        db: personal,
        current: () async => true,
        load: (id) async {
          // capture(첫 관찰)는 항상 ready, drain 재조회만 장애.
          if (seen.add(id)) {
            return RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id));
          }
          if (outage) {
            return const RawSnapshotLoad(RawSnapshotState.unavailable);
          }
          return RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id));
        },
      );
      Future<V3OutboxDrain> collect() =>
          collectV3OutboxInputs(source: flaky(), queue: queue, now: () => tick);
      // 장애 12회 → 소진. seen 집합은 유지되므로 drain 재조회만 실패한다.
      V3OutboxDrain? exhausted;
      for (var i = 0; i < 12 && exhausted == null; i++) {
        tick = tick.add(const Duration(hours: 3));
        final drain = await collect();
        // 성공 분은 그때그때 ack한다(실행 순서 그대로).
        await queue.acknowledge(drain.deliveredIds);
        if (drain.exhausted.isNotEmpty) exhausted = drain;
      }
      expect(exhausted, isNotNull);
      expect(
        await queue.pendingActionableCount(tick.millisecondsSinceEpoch),
        0,
      );
      // 장애가 끝나고 1일이 지나면 소진 행이 다시 actionable이 되어 전송된다.
      outage = false;
      tick = tick.add(const Duration(hours: 25));
      final redelivered = <String>[];
      for (
        var i = 0;
        i < 6 &&
            await queue.pendingActionableCount(tick.millisecondsSinceEpoch) > 0;
        i++
      ) {
        final drain = await collect();
        redelivered.addAll(
          drain.inputs.map((e) => e['source_report_id'] as String),
        );
        await queue.acknowledge(drain.deliveredIds);
      }
      expect(redelivered.toSet(), hasLength(6));
      expect(
        await queue.pendingActionableCount(tick.millisecondsSinceEpoch),
        0,
      );
    },
  );
  test('P3-1 missing at send time does not stall; restore resends', () async {
    await rows(1);
    var tick = DateTime.utc(2026, 10, 28);
    var missing = true;
    // Fix the actual cut: discovery succeeds, then send-time reads are missing.
    // Odd/even callback counts are not a source state; bounded pass scheduling
    // must not accidentally make the fake report a successful restoration.
    await queue.captureNext(source());
    V3StoredSource flap() => source(
      load: (id) async => missing
          ? const RawSnapshotLoad(RawSnapshotState.missing)
          : RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id)),
    );
    Future<V3OutboxDrain> collect() => collectV3OutboxInputs(
      source: flap(),
      queue: queue,
      now: () => tick,
      discoverStored: false,
    );
    for (var i = 0; i < 6; i++) {
      tick = tick.add(const Duration(hours: 3));
      final drain = await collect();
      expect(drain.inputs, isEmpty);
      await queue.acknowledge(drain.deliveredIds);
    }
    final pending = (await queue.pending()).single;
    expect(pending['source_state'], 'unavailable_exhausted');
    expect(pending['retry_count'], 3);
    // Restoration respects the persisted retry time, rather than forcing reset.
    missing = false;
    final due = DateTime.fromMillisecondsSinceEpoch(
      pending['next_retry_ms'] as int,
    );
    if (tick.isBefore(due)) tick = due;
    final drain = await collect();
    expect(drain.inputs.map((e) => e['source_report_id']), ['0001']);
    await queue.acknowledge(drain.deliveredIds);
    expect(await queue.pendingCount(), 0);
  });

  test('resume_settles_only_durable_queue_observations', () async {
    await rows(3);
    final state = SqlV3State(queueDb, 'v3scope');
    await state.initialize();
    final api = _MixedApi();
    V3Upload worker() => V3Upload(
      api: api,
      state: state,
      session: () async => fixture.issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => current,
      runId: () async => 'run',
    );
    final drain = await collectV3OutboxInputs(source: source(), queue: queue);
    final result = await worker().run(
      inputs: drain.inputs,
      observations: drain.observations,
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(
      result.settlements.map((s) => s.kind),
      unorderedEquals(['quarantinedDurable', 'delivered']),
    );
    expect(result.unsettled.keys, [drain.observations[1].itemId]);
    final outcomes = await queue.acknowledgeSettlements(
      result.settlements,
      state: state,
    );
    expect(outcomes.values, everyElement('acknowledged'));
    expect((await queue.pending()).single['source_id'], '0002');
    final again = await queue.acknowledgeSettlements(
      result.settlements,
      state: state,
    );
    expect(again.values, everyElement('already_settled'));
    // The exact item ID may remain while its identity changes. Never acknowledge
    // a newer observation using the old settlement, even for the same source.
    final saved = result.settlements.last;
    await queueDb.update(
      'v3_source_queue',
      {'delivery': 'pending', 'identity': 'new-identity'},
      where: 'item_id=?',
      whereArgs: [saved.itemId],
    );
    expect(
      (await queue.acknowledgeSettlements([saved], state: state))[saved.itemId],
      'observation_changed',
    );
    current = false;
    await expectLater(
      queue.acknowledgeSettlements(result.settlements, state: state),
      throwsStateError,
    );
  });

  test('resume_settlement_replay_and_repair_handoff', () async {
    await rows(3);
    var state = SqlV3State(queueDb, 'v3scope');
    await state.initialize();
    final api = _MixedApi();
    V3Upload worker() => V3Upload(
      api: api,
      state: state,
      session: () async => fixture.issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => current,
      runId: () async => 'run',
    );
    final drain = await collectV3OutboxInputs(source: source(), queue: queue);
    final committed = await worker().run(
      inputs: drain.inputs,
      observations: drain.observations,
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    final sends = api.sent.length;
    await queueDb.close();
    await openQueue();
    state = SqlV3State(queueDb, 'v3scope');
    final replay = await worker().run(
      inputs: drain.inputs,
      observations: drain.observations,
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(
      replay.settlements.map((s) => s.toJson()),
      committed.settlements.map((s) => s.toJson()),
    );
    expect(
      api.sent.length,
      sends,
      reason: 'settlement commit before return/ack: no HTTP replay',
    );
    await queue.acknowledgeSettlements(replay.settlements, state: state);
    final quarantined = replay.settlements.firstWhere(
      (s) => s.kind == 'quarantinedDurable',
    );
    // Queue pruning removes the old item; producer handoff must survive it.
    await queue.beginNextPass();
    await queue.captureNext(
      source(
        load: (id) async => RawSnapshotLoad(
          RawSnapshotState.ready,
          fixture.input(id, id == '0001' ? 30 : 20),
        ),
      ),
    );
    final replacement = (await queue.pending()).firstWhere(
      (r) => r['source_id'] == '0001',
    );
    await queue.acknowledge([replacement['item_id'] as String]);
    expect(
      await queueDb.query(
        'v3_source_queue',
        where: 'item_id=?',
        whereArgs: [quarantined.itemId],
      ),
      isEmpty,
    );
    expect(
      (await state.entries('handoff:${quarantined.eventId}:')).values,
      isNotEmpty,
    );
    expect(await repairQuarantined(state, quarantined.eventId), true);
    expect(await queue.reawakenRepair(state, quarantined.eventId), 1);
    expect(
      await queue.reawakenRepair(state, quarantined.eventId),
      0,
      reason: 'repair handoff is idempotent',
    );
    expect(
      (await queue.pending()).any((r) => r['identity'] == quarantined.identity),
      true,
    );
    expect(
      await state.read('quarantined:${quarantined.eventId}'),
      isNotNull,
      reason: 'old event never reactivates',
    );
  });
}

class _MixedApi extends fixture.Api {
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route.endsWith('/receipts')) {
      return super.post(route, body, compressed: compressed);
    }
    final e = (body['events'] as List).single as Map;
    if (e['source_report_id'] == '0001') {
      sent.add(body);
      throw const V3Failure(
        'signature_invalid',
        retryable: false,
        httpStatus: 403,
      );
    }
    final ack = await super.post(route, body, compressed: compressed);
    if (e['source_report_id'] == '0002') {
      ((ack['results'] as List).single as Map)['status'] = 'future_status';
    }
    return ack;
  }
}
