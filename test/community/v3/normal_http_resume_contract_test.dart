import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/app_runtime.dart' show v3QueueFence;
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'upload_test.dart' as f;
import 'resume_review_regression_test.dart' as evidence;

class _HeadFloorFault implements V3State {
  _HeadFloorFault(this.base);
  final V3State base;
  bool failed = false;
  @override
  Future<Map<String, Object?>?> read(String key) => base.read(key);
  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) =>
      base.entries(prefix);
  @override
  Future<void> remove(String key) => base.remove(key);
  @override
  Future<void> write(String key, Map<String, Object?> value) async {
    if (key.startsWith('rev:') && !failed) {
      failed = true;
      throw StateError('head saved, floor not saved');
    }
    await base.write(key, value);
  }
}

void main() {
  sqfliteFfiInit();
  late Directory dir;
  late Database db;
  late CommunityStore store;
  late V3SourceQueue queue;
  final context = <String, Object?>{
    ...evidence.binding,
    'dataset_key': 'a' * 64,
    'contributor_fingerprint': 'normal-owner',
  };
  final inputsBySource = <String, Map<String, Object?>>{};
  late SqlV3State state;
  late f.Api server;
  late DateTime now;
  late List<Map<String, Object?>> wire;
  bool valid = true, cancelAfterSend = false, rejectOnce = false, mixed = false;
  Future<void> Function()? duringToken;
  late SliceSendBudget budget;
  int sequences = 0, forcedBearerRefreshes = 0;
  String first401Code = 'needs_auth';
  String? accessToken = 'synthetic';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('normal-http-resume-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/normal.db'}.scope',
      path: '${dir.path}/normal.db',
      factory: databaseFactoryFfiNoIsolate,
    );
    db = store.db;
    await store.setContext(context);
    await store.setMeta('local_dataset_id', 'normal-local');
    await store.acquireLease(
      'upload',
      'normal-owner',
      const Duration(hours: 1),
    );
    queue = V3SourceQueue(db, 'normal-queue', current: (_) async => true);
    await queue.initialize();
    inputsBySource.clear();
    state = SqlV3State(db, 'normal');
    await state.initialize();
    server = f.Api()..receiptState = 'published';
    now = DateTime.utc(2026, 11, 2);
    wire = [];
    valid = true;
    cancelAfterSend = rejectOnce = mixed = false;
    duringToken = null;
    sequences = forcedBearerRefreshes = 0;
    first401Code = 'needs_auth';
    accessToken = 'synthetic';
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  Future<void> reopen() async {
    await CommunityStore.closeForTest(store.path);
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/normal.db'}.scope',
      path: '${dir.path}/normal.db',
      factory: databaseFactoryFfiNoIsolate,
    );
    db = store.db;
    state = SqlV3State(db, 'normal');
    queue = V3SourceQueue(db, 'normal-queue', current: (_) async => true);
  }

  Future<bool> current() async =>
      valid &&
      await v3QueueFence(
        store: store,
        local: 'normal-local',
        context: context,
        leaseOwner: 'normal-owner',
      )(store.db);
  Future<void> seedQueue(List<Map<String, Object?>> inputs) async {
    await db.transaction((tx) async {
      for (final input in inputs) {
        final id = input['source_report_id'] as String;
        inputsBySource[id] = input;
        await queue.enqueueIn(tx, V3SourceItem(id, 'ready', input));
      }
    });
  }

  Future<V3UploadResult> run(
    List<Map<String, Object?>> inputs, {
    int maxTotal = 4,
    List<V3QueueObservation> observations = const [],
  }) async {
    budget = SliceSendBudget(
      maxRequests: maxTotal,
      maxControl: maxTotal,
      maxTotal: maxTotal,
      deadline: now.add(const Duration(minutes: 2)),
      clock: () => now,
    );
    final client = MockClient((request) async {
      final bytes = request.headers['Content-Encoding'] == 'gzip'
          ? gzip.decode(request.bodyBytes)
          : request.bodyBytes;
      final body = (jsonDecode(utf8.decode(bytes)) as Map)
          .cast<String, Object?>();
      wire.add(body);
      if (rejectOnce) {
        rejectOnce = false;
        return http.Response(jsonEncode({'error': {'code': first401Code}}), 401);
      }
      final receipts = request.url.path.endsWith('/receipts');
      final result = await server.post(
        receipts ? 'community-ingest-v3/receipts' : 'community-ingest-v3',
        body,
        compressed: !receipts,
      );
      if (mixed && receipts) {
        for (final row in result['results'] as List) {
          final event = server.originals[(row as Map)['event_id']]!;
          final n = int.parse(
            (event['source_report_id'] as String).split('-').last,
          );
          row['state'] = [
            'unknown',
            'published',
            'parse_pending',
            'parse_failed',
          ][n % 4];
        }
      }
      if (cancelAfterSend) valid = false;
      return http.Response(jsonEncode(result), 200);
    });
    final api = V3Http(
      origin: 'https://normal.invalid',
      publicKey: 'synthetic',
      client: client,
      current: current,
      sendBudget: budget,
      token: ({rejected}) async {
        if (rejected != null) forcedBearerRefreshes++;
        await duringToken?.call();
        return accessToken;
      },
    );
    try {
      return await V3Upload(
        api: api,
        state: state,
        session: () async => f.issued(),
        sequence: (_) async => ++sequences,
        sign: (_) async => evidence.der(),
        current: current,
        runId: () async => 'normal-run',
        now: () => now,
      ).run(
        inputs: inputs,
        observations: observations,
        version: '2.7.6',
        trigger: 'realtime',
        datasetKey: 'a' * 64,
        binding: evidence.binding,
      );
    } finally {
      client.close();
    }
  }

  Future<void> queued({int maxTotal = 4}) async {
    final pending = await queue.pending(limit: 20);
    final obs = pending
        .map(
          (row) => V3QueueObservation(
            scope: queue.scope,
            itemId: row['item_id'] as String,
            identity: row['identity'] as String,
            sourceId: row['source_id'] as String,
            state: 'ready',
          ),
        )
        .toList();
    final before = wire.length;
    try {
      final result = await run(
        [for (final row in pending) inputsBySource[row['source_id']]!],
        maxTotal: maxTotal,
        observations: obs,
      );
      await queue.acknowledgeSettlements(result.settlements, state: state);
    } on V3Failure catch (error) {
      if (error.code != 'budget_exhausted') rethrow;
    }
    expect(wire.length - before, lessThanOrEqualTo(maxTotal));
    expect(budget.committed + budget.controlCommitted, wire.length - before);
    expect(budget.outstanding, 0);
  }

  Future<void> bounded(
    List<Map<String, Object?>> inputs, {
    int maxTotal = 4,
  }) async {
    final before = wire.length;
    try {
      await run(inputs, maxTotal: maxTotal);
    } on V3Failure catch (error) {
      if (error.code != 'budget_exhausted') rethrow;
    }
    expect(wire.length - before, lessThanOrEqualTo(maxTotal));
    expect(budget.committed + budget.controlCommitted, wire.length - before);
    expect(budget.outstanding, 0);
  }

  test(
    'normal start refusal and missing token consume no HTTP; same original resumes after permission',
    () async {
      valid = false;
      await expectLater(run([f.input('gate')]), throwsA(isA<V3Failure>()));
      expect(wire, isEmpty);
      expect(sequences, 0);
      expect(budget.committed + budget.controlCommitted, 0);
      valid = true;
      accessToken = null;
      await expectLater(run([f.input('gate')]), throwsA(isA<V3Failure>()));
      expect(wire, isEmpty);
      expect(budget.committed + budget.controlCommitted, 0);
      final original = (await state.entries('batch:')).values.single;
      accessToken = 'synthetic';
      now = now.add(const Duration(minutes: 16));
      await bounded([f.input('gate')]);
      expect(server.sent.single, original);
      final before = wire.length;
      await bounded([f.input('gate')]);
      expect(wire.length, before);
    },
  );
  test(
    'normal total budget one retains exact original and resume polls once without another ingest',
    () async {
      final input = f.input('one');
      await bounded([input], maxTotal: 1);
      expect(wire, hasLength(1));
      expect(server.sent, hasLength(1));
      final event = (server.sent.single['events'] as List).single as Map;
      final id = event['event_id'];
      expect(await state.read('ack:$id'), isNotNull);
      expect(await state.read('tracking:$id'), isNotNull);
      await reopen();
      now = now.add(const Duration(minutes: 16));
      await bounded([input], maxTotal: 1);
      expect(server.sent, hasLength(1));
      expect(server.receiptCalls, 1);
      expect((await state.read('receipt:$id'))!['state'], 'published');
      expect((await state.read('receipt:$id'))!['_head_namespace'], '');
      await bounded([input], maxTotal: 1);
      expect(wire, hasLength(2));
    },
  );
  test(
    'normal 401 consumes two actual attempts and retry keeps original signed bytes',
    () async {
      rejectOnce = true;
      await bounded([f.input('auth')], maxTotal: 2);
      expect(wire, hasLength(2));
      expect(wire[1], wire[0]);
      expect(forcedBearerRefreshes, 1);
      expect(server.sent, hasLength(1));
      expect(budget.committed, 2);
      await reopen();
      now = now.add(const Duration(minutes: 16));
      await bounded([f.input('auth')], maxTotal: 1);
      expect(server.sent, hasLength(1));
      expect(server.receiptCalls, 1);
    },
  );
  test('upload session 401 preserves the rejected envelope without refreshing bearer', () async {
    rejectOnce = true;
    first401Code = 'upload_session_expired';
    await expectLater(
      run([f.input('expired-session')], maxTotal: 2),
      throwsA(isA<V3Failure>().having((e) => e.code, 'code', first401Code)),
    );
    expect(wire, hasLength(1));
    expect(budget.committed, 1);
    expect(forcedBearerRefreshes, 0);
    final event = (wire.single['events'] as List).single as Map;
    expect((await state.read('renewal:${event['event_id']}'))?['body'], wire.single);
    expect(server.sent, isEmpty);
  });

  test(
    'caller cancellation after actual raw sends no following envelope and preserves original batch',
    () async {
      cancelAfterSend = true;
      await expectLater(
        run([f.input('cancel-a'), f.input('cancel-b')]),
        throwsA(isA<V3Failure>()),
      );
      expect(wire, hasLength(1));
      expect(budget.committed, 1);
      final id = ((wire.single['events'] as List).single as Map)['event_id'];
      expect(await state.read('batch:$id'), wire.single);
      expect(await state.read('ack:$id'), isNull);
    },
  );
  for (final change in ['caller', 'grant', 'epoch', 'lease']) {
    test(
      'normal $change change while JWT is awaited stops raw and budget consumption',
      () async {
        duringToken = () async {
          if (change == 'caller') {
            valid = false;
          } else if (change == 'lease') {
            await store.releaseLease('upload', 'normal-owner');
          } else {
            await store.setContext({
              ...context,
              if (change == 'grant') 'consent_grant_id': 'new-grant',
              if (change == 'epoch') 'writer_epoch': 8,
            });
          }
        };
        await expectLater(
          run([f.input('jwt-$change')]),
          throwsA(isA<V3Failure>()),
        );
        expect(wire, isEmpty);
        expect(budget.committed + budget.controlCommitted, 0);
        expect(budget.outstanding, 0);
        expect(await state.entries('ack:'), isEmpty);
        expect(await state.entries('batch:'), hasLength(1));
      },
    );
  }
  test(
    'normal interrupted head-floor write recovers same ID then A-B-A strictly raises revision',
    () async {
      V3Upload worker(V3State saved) => V3Upload(
        api: server,
        state: saved,
        session: () async => f.issued(),
        sequence: (_) async => 1,
        sign: (_) async => evidence.der(),
        current: () async => true,
        runId: () async => 'normal',
      );
      final a = f.input('floor');
      await expectLater(
        worker(_HeadFloorFault(state)).event(a, binding: evidence.binding),
        throwsStateError,
      );
      final original = (await state.read('head:floor'))!;
      expect(await state.read('rev:floor'), isNull);
      await reopen();
      final recovered = await worker(state).event(a, binding: evidence.binding);
      expect(recovered, original['event']);
      expect((await state.read('rev:floor'))!['max'], 1);
      final b = await worker(
        state,
      ).event(f.input('floor', 30), binding: evidence.binding);
      final returned = await worker(state).event(a, binding: evidence.binding);
      expect(b['source_revision'], 2);
      expect(returned['source_revision'], 3);
      expect(returned['event_id'], isNot(recovered['event_id']));
      expect((await state.read('rev:floor'))!['max'], 3);
    },
  );
  test(
    '100 normal sources complete across total-four resumes without duplicate ingests or receipts',
    () async {
      final inputs = [for (var i = 1; i <= 100; i++) f.input('source-$i')];
      await seedQueue(inputs);
      for (var pass = 0; pass < 100; pass++) {
        now = now.add(const Duration(minutes: 16));
        await queued();
        await reopen();
        if ((await state.entries('receipt:')).length == 100) break;
      }
      expect(await queue.pendingCount(), 0);
      expect(server.sent, hasLength(100));
      expect(
        server.sent
            .map(
              (b) => ((b['events'] as List).single as Map)['source_report_id'],
            )
            .toSet(),
        hasLength(100),
      );
      expect(await state.entries('receipt:'), hasLength(100));
      expect(
        server.receiptBatchSizes.fold<int>(0, (sum, count) => sum + count),
        100,
        reason: 'each already published source is queried exactly once',
      );
      expect(
        (await state.entries(
          'receipt:',
        )).values.every((r) => r['state'] == 'published'),
        true,
      );
      final previous = wire.length;
      await queued();
      expect(wire.length, previous);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    '100 mixed historical receipts do not monopolize bounded fresh normal progress',
    () async {
      mixed = true;
      final old = [for (var i = 1; i <= 100; i++) f.input('mixed-$i')];
      await seedQueue(old);
      for (var page = 0; page < 5; page++) {
        await queued(maxTotal: 1000);
      }
      expect(await queue.pendingCount(), 0);
      expect(server.sent, hasLength(100));
      final receipts = await state.entries('receipt:');
      for (final kind in [
        'published',
        'parse_pending',
        'parse_failed',
        'unknown',
      ]) {
        expect(receipts.values.where((r) => r['state'] == kind), hasLength(25));
      }
      final fresh = [for (var i = 101; i <= 105; i++) f.input('mixed-$i')];
      await seedQueue(fresh);
      for (var pass = 0; pass < 4; pass++) {
        now = now.add(const Duration(minutes: 16));
        await reopen();
        await queued();
      }
      expect(server.sent, hasLength(105));
      expect(
        server.sent
            .map(
              (b) => ((b['events'] as List).single as Map)['source_report_id'],
            )
            .toSet(),
        hasLength(105),
      );
      for (final entry in receipts.entries) {
        expect((await state.read(entry.key))!['state'], entry.value['state']);
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
