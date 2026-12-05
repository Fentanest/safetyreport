import 'dart:async';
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
import 'package:safetyreport/community/v3/wire.dart';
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
  void Function(Map row)? reviseAck;
  http.Response? Function(Map<String, Object?> body)? writeResponse;
  Future<void> Function()? duringToken;
  late SliceSendBudget budget;
  int sequences = 0, forcedBearerRefreshes = 0;
  String first401Code = 'needs_auth';
  String? accessToken = 'synthetic';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('normal-http-resume-');
    store = await CommunityStore.open(
      scopeRoot: '${'${dir.path}/normal.db'}.scope',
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
    reviseAck = null;
    writeResponse = null;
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
    store = await CommunityStore.open(
      scopeRoot: '${'${dir.path}/normal.db'}.scope',
      path: '${dir.path}/normal.db',
      factory: databaseFactoryFfiNoIsolate,
    );
    db = store.db;
    state = SqlV3State(db, 'normal');
    queue = V3SourceQueue(db, 'normal-queue', current: (_) async => true);
  }

  Future<bool> current({String owner = 'normal-owner'}) async =>
      valid &&
      await v3QueueFence(
        store: store,
        local: 'normal-local',
        context: context,
        leaseOwner: owner,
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
    Map<String, Object?>? binding,
    String owner = 'normal-owner',
    Future<void> Function(Map<String, Object?> body, Map<String, Object?> ack)?
    beforeAck,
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
      final synthetic = receipts ? null : writeResponse?.call(body);
      if (synthetic != null) return synthetic;
      final result = await server.post(
        receipts ? 'community-ingest-v3/receipts' : 'community-ingest-v3',
        body,
        compressed: !receipts,
      );
      if (!receipts) {
        reviseAck?.call((result['results'] as List).single as Map);
        if (beforeAck != null) await beforeAck(body, result);
      }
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
      current: () => current(owner: owner),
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
        current: () => current(owner: owner),
        runId: () async => 'normal-run',
        now: () => now,
      ).run(
        inputs: inputs,
        observations: observations,
        version: '2.7.6',
        trigger: 'realtime',
        datasetKey: 'a' * 64,
        binding: binding ?? evidence.binding,
      );
    } finally {
      client.close();
    }
  }

  void supersede(Map row) {
    row['status'] = 'superseded';
    row['attested'] = false;
    row['receipt_id'] = null;
    row['parse_status'] = 'not_applicable';
  }

  List<V3QueueObservation> queueObservations(
    List<Map<String, Object?>> pending, {
    String? scope,
  }) => pending
      .map(
        (row) => V3QueueObservation(
          scope: scope ?? queue.scope,
          itemId: row['item_id'] as String,
          identity: row['identity'] as String,
          sourceId: row['source_id'] as String,
          state: 'ready',
        ),
      )
      .toList();

  Future<void> queued({int maxTotal = 4}) async {
    final pending = await queue.pending(limit: 20);
    final obs = queueObservations(pending);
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

  http.Response refusal(int status, String code, {bool? retryable = false}) =>
      http.Response(
        jsonEncode({
          'error': {'code': code, 'retryable': ?retryable},
        }),
        status,
      );

  test('an invalid ingest response keeps the exact request pending', () async {
    writeResponse = (body) {
      final event = (body['events'] as List).single as Map;
      return event['source_report_id'] == 'invalid-response'
          ? http.Response('invalid JSON', 200)
          : null;
    };

    final result = await run([f.input('invalid-response'), f.input('valid')]);
    final request = wire.first;
    final event = (request['events'] as List).single as Map;
    final id = event['event_id'] as String;
    expect(result['waiting'], 1);
    expect(result['acked'], 1);
    expect(await state.read('protocol_wait:$id'), {
      'code': 'response_invalid',
      'request_id': request['request_id'],
    });
    expect(await state.read('batch:$id'), request);
  });

  test(
    'a definitive schema rejection reopens with its original evidence',
    () async {
      final inputs = [
        f.input('reject'),
        f.input('store-1'),
        f.input('store-2'),
      ];
      Map<String, Object?>? rejected;
      writeResponse = (body) {
        final event = (body['events'] as List).single as Map;
        if (event['source_report_id'] != 'reject') return null;
        rejected = body;
        return refusal(422, 'schema_invalid');
      };
      await seedQueue(inputs);
      await reopen();
      await queued(maxTotal: 10);
      final body = rejected!;
      final id = ((body['events'] as List).single as Map)['event_id'] as String;
      expect(server.sent, hasLength(2));
      expect(await queue.pending(limit: 20), isEmpty);
      expect(await state.read('batch:$id'), body);
      expect(await state.read('qbatch:$id'), body);
      expect(await state.read('tracking:$id'), isNull);
      expect(await v3NextDue(state, now: now), isNull);
      await reopen();
      final count = wire.length;
      await queued(maxTotal: 10);
      expect(wire, hasLength(count));
      expect(await state.read('qbatch:$id'), body);
    },
  );

  test(
    'a schema rejection holds later revisions of that source for this pass',
    () async {
      final original = f.input('same');
      final newer = f.input('same', 21);
      final unrelated = f.input('unrelated');
      writeResponse = (body) {
        final event = (body['events'] as List).single as Map;
        return event['source_report_id'] == 'same' &&
                event['source_revision'] == 1
            ? refusal(422, 'schema_invalid')
            : null;
      };
      final result = await run([original, newer, unrelated], maxTotal: 10);
      expect(result['schema_rejected'], 1);
      expect(result['waiting'], 1);
      expect(result['acked'], 1);
      final posts = wire.where((body) => body['events'] is List);
      expect(
        posts.map((body) {
          final event = (body['events'] as List).single as Map;
          return (event['source_report_id'], event['source_revision']);
        }),
        [('same', 1), ('unrelated', 1)],
      );
    },
  );

  for (final (status, code, retryable, priorAttempt) in [
    (422, 'schema_invalid', false, true),
    (422, 'schema_invalid', null, false),
    (422, 'client_account_mismatch', false, false),
  ]) {
    test(
      'keeps the queue held for $code with retryable=$retryable and priorAttempt=$priorAttempt',
      () async {
        final original = f.input('first');
        if (priorAttempt) {
          writeResponse = (_) =>
              refusal(503, 'service_unavailable', retryable: true);
          await expectLater(run([original]), throwsA(isA<V3ServerFailure>()));
          await reopen();
          now = now.add(const Duration(hours: 1));
          wire.clear();
        }
        writeResponse = (_) => refusal(status, code, retryable: retryable);
        await expectLater(
          run([original, f.input('second')]),
          throwsA(isA<V3ServerFailure>()),
        );
        expect(wire, hasLength(1));
        expect(server.sent, isEmpty);
        expect(await state.entries('quarantined:'), isEmpty);
        expect(await state.entries('batch:'), hasLength(1));
      },
    );
  }

  Future<void> observeSettlementWrites() async {
    await db.execute('CREATE TABLE settlement_writes (key TEXT NOT NULL)');
    await db.execute('''
      CREATE TRIGGER observe_settlement_write AFTER INSERT ON v3_client_state
      WHEN new.scope='normal' AND
        (new.key LIKE 'handoff:%' OR new.key LIKE 'settlement:%')
      BEGIN INSERT INTO settlement_writes VALUES (new.key); END
    ''');
  }

  Future<int> settlementWrites(V3QueueObservation item, String kind) async =>
      (await db.query(
        'settlement_writes',
        where: 'key LIKE ?',
        whereArgs: ['$kind:%:${item.itemId}'],
      )).length;

  test('fresh ACK settlement writes once and resumes cached aliases', () async {
    final input = f.input('fresh');
    await seedQueue([input]);
    await observeSettlementWrites();
    server.receiptState = 'parse_pending';
    final original = queueObservations(await queue.pending(limit: 20)).single;
    final result = await run([input], observations: [original]);

    expect(result['sent'], 1);
    expect(result['acked'], 1);
    expect(server.sent, hasLength(1));
    final packet = server.sent.single;
    final saved = result.settlements.single;
    final id = saved.eventId;
    expect(saved.itemId, original.itemId);
    expect(saved.kind, 'delivered');
    expect(await state.read('ack:$id'), isNotNull);
    expect(
      (await state.read('tracking:$id'))?['request_id'],
      packet['request_id'],
    );
    expect(await state.read('receipt_due:$id'), isNotNull);
    expect(await state.read('batch:$id'), isNull);
    expect(await settlementWrites(original, 'handoff'), 1);
    expect(await settlementWrites(original, 'settlement'), 1);

    await reopen();
    final resumed = await run([input], observations: [original]);
    expect(resumed.settlements.single.toJson(), saved.toJson());
    expect(await settlementWrites(original, 'settlement'), 1);
    expect(
      await queue.acknowledgeSettlements(resumed.settlements, state: state),
      {original.itemId: 'acknowledged'},
    );
    final inserted = await db.transaction(
      (tx) => queue.enqueueIn(
        tx,
        V3SourceItem(original.sourceId, 'ready', input),
        retryDelivered: true,
      ),
    );
    final alias = queueObservations(await queue.pending(limit: 20)).single;
    expect(alias.itemId, inserted.itemId);
    expect(alias.itemId, isNot(original.itemId));
    await reopen();
    final cached = await run([input], observations: [alias]);
    expect(cached.settlements.single.eventId, id);
    expect(cached.settlements.single.itemId, alias.itemId);
    expect(await settlementWrites(alias, 'handoff'), 1);
    expect(await settlementWrites(alias, 'settlement'), 1);
    expect(
      await queue.acknowledgeSettlements(cached.settlements, state: state),
      {alias.itemId: 'acknowledged'},
    );
    expect(await queue.pending(limit: 20), isEmpty);
    expect(server.sent, [packet]);
  });

  test(
    'fresh ACK settlement retains fallback for a partial link set',
    () async {
      final input = f.input('partial');
      await seedQueue([input]);
      await observeSettlementWrites();
      final original = queueObservations(await queue.pending(limit: 20)).single;
      final aliasQueue = V3SourceQueue(
        db,
        'other-queue',
        current: (_) async => true,
      );
      await db.transaction(
        (tx) => aliasQueue.enqueueIn(
          tx,
          V3SourceItem(original.sourceId, 'ready', input),
        ),
      );
      final alias = queueObservations(
        await aliasQueue.pending(limit: 20),
        scope: aliasQueue.scope,
      ).single;
      final key = 'intent_item:${v3Hash(alias.scope)}:${alias.itemId}';

      final result = await run(
        [input],
        observations: [original, alias],
        beforeAck: (_, _) async {
          final old = (await state.read(key))!;
          await state.write(key, {...old, 'identity': 'other-observation'});
        },
      );
      expect(result.settlements.single.itemId, original.itemId);
      expect(result.unsettled, {alias.itemId: 'waiting'});
      expect(await settlementWrites(original, 'settlement'), 2);
      expect(await settlementWrites(alias, 'handoff'), 0);
      expect(await settlementWrites(alias, 'settlement'), 0);
      expect((await state.read(key))?['identity'], 'other-observation');

      await state.remove(key);
      final cached = await run([input], observations: [alias]);
      expect(cached.settlements.single.itemId, alias.itemId);
      expect(
        cached.settlements.single.eventId,
        result.settlements.single.eventId,
      );
      expect(
        await aliasQueue.acknowledgeSettlements(
          cached.settlements,
          state: state,
        ),
        {alias.itemId: 'acknowledged'},
      );
      expect(server.sent, hasLength(1));
    },
  );

  test('fresh ACK settlement CAS preserves a competing ACK', () async {
    final input = f.input('race');
    await seedQueue([input]);
    final observations = queueObservations(await queue.pending(limit: 20));
    late String id;
    late Map<String, Object?> winner;
    final result = await run(
      [input],
      observations: observations,
      beforeAck: (body, ack) async {
        id = ((body['events'] as List).single as Map)['event_id'] as String;
        winner = {...ack, 'fixture_winner': true};
        await state.write('ack:$id', winner);
      },
    );
    expect(server.sent, hasLength(1));
    expect(result['acked'], 0);
    expect(result.settlements, isEmpty);
    expect(await state.read('ack:$id'), winner);
    expect(await state.read('batch:$id'), server.sent.single);
    expect(
      (await state.entries('late_ack:$id:')).values.single['request_id'],
      winner['request_id'],
    );
    expect(await state.read('tracking:$id'), isNull);
    expect(await state.entries('handoff:'), isEmpty);
    expect(await state.entries('settlement:'), isEmpty);
    expect(await queue.pending(limit: 20), hasLength(1));
  });

  test('fresh ACK settlement keeps fallback for a reopened batch', () async {
    final input = f.input('reopened-batch');
    await seedQueue([input]);
    await observeSettlementWrites();
    final item = queueObservations(await queue.pending(limit: 20)).single;
    accessToken = null;
    await expectLater(
      run([input], observations: [item]),
      throwsA(isA<V3Failure>()),
    );
    expect(server.sent, isEmpty);
    final packet = (await state.entries('batch:')).values.single;

    await reopen();
    accessToken = 'synthetic';
    now = now.add(const Duration(minutes: 16));
    final result = await run([input], observations: [item]);
    expect(server.sent, [packet]);
    expect(result.settlements.single.itemId, item.itemId);
    expect(await settlementWrites(item, 'handoff'), 2);
    expect(await settlementWrites(item, 'settlement'), 2);
    expect(
      await queue.acknowledgeSettlements(result.settlements, state: state),
      {item.itemId: 'acknowledged'},
    );
  });

  test('fresh ACK settlement rollback discards the first write set', () async {
    final input = f.input('rollback');
    await seedQueue([input]);
    await observeSettlementWrites();
    final item = queueObservations(await queue.pending(limit: 20)).single;
    await db.execute('''
      CREATE TRIGGER reject_ack_commit BEFORE DELETE ON v3_client_state
      WHEN old.scope='normal' AND old.key LIKE 'batch:%'
      BEGIN SELECT RAISE(ABORT,'synthetic ACK rollback after settlement'); END
    ''');
    await expectLater(
      run([input], observations: [item]),
      throwsA(isA<V3StorageWait>()),
    );
    expect(server.sent, hasLength(1));
    final packet = server.sent.single;
    final id = ((packet['events'] as List).single as Map)['event_id'] as String;
    await reopen();
    expect(await state.read('batch:$id'), packet);
    expect(await state.read('ack:$id'), isNull);
    expect(await state.read('tracking:$id'), isNull);
    expect(await state.read('receipt_due:$id'), isNull);
    expect(await state.entries('handoff:'), isEmpty);
    expect(await state.entries('settlement:'), isEmpty);
    expect(await settlementWrites(item, 'handoff'), 0);
    expect(await settlementWrites(item, 'settlement'), 0);
    expect(await queue.pending(limit: 20), hasLength(1));
  });

  for (final status in ['superseded', 'rejected', 'stale_ignored', 'quarantined']) {
    test('validated $status receipt stops polling across restart', () async {
      server.receiptState = status;
      final input = f.input('terminal-receipt');
      await run([input]);
      final id = server.originals.keys.single;
      final receipt = (await state.read('receipt:$id'))!;
      expect(receipt, containsPair('_validated', true));
      expect(receipt['state'], status);
      expect(await state.read('receipt_due:$id'), isNull);

      now = now.add(const Duration(minutes: 16));
      // A schedule written by an older release is ignored and cleaned up.
      await state.write('receipt_due:$id', {'ms': now.millisecondsSinceEpoch});
      await reopen();
      final memory = f.Memory();
      for (final row in (await state.entries('')).entries) {
        await memory.write(row.key, row.value);
      }
      expect(await v3NextDue(state, now: now), isNull);
      expect(await v3NextDue(memory, now: now), isNull);
      await memory.write('receipt:$id', {...receipt, '_validated': false});
      expect(await v3NextDue(memory, now: now), now);
      await run([]);
      expect(await state.read('receipt_due:$id'), isNull);
      await run([]);
      expect(await state.read('receipt_due:$id'), isNull);
      expect(server.receiptCalls, 1);
      expect(server.sent, hasLength(1));
    });
  }

  for (final (status, interval) in [
    ('received', const Duration(minutes: 15)),
    ('parse_pending', const Duration(minutes: 15)),
    ('parse_failed', const Duration(hours: 24)),
    ('hidden', const Duration(hours: 24)),
    ('unknown', const Duration(hours: 24)),
    ('not_public', const Duration(hours: 24)),
  ]) {
    test('$status receipt waits $interval before polling again', () async {
      server.receiptState = status;
      final input = f.input('receipt-interval');
      await run([input]);
      final due = now.add(interval);
      expect(await v3NextDue(state, now: now), due);
      now = due.subtract(const Duration(milliseconds: 1));
      await reopen();
      // Replay of immutable non-progressing content keeps its long interval.
      await run(interval.inHours == 24 ? [input] : []);
      expect(server.receiptCalls, 1);
      now = due;
      await run([]);
      expect(server.receiptCalls, 2);
      expect(server.sent, hasLength(1));
    });
  }

  test(
    'server superseded closes the exact original without saving a receipt',
    () async {
      final input = f.input('older');
      await seedQueue([input]);
      reviseAck = supersede;
      final observations = queueObservations(await queue.pending(limit: 20));
      final result = await run([input], observations: observations);
      expect(result['superseded'], 1);
      for (final key in [
        'sent',
        'acked',
        'waiting',
        'published',
        'not_public',
        'quarantined',
      ]) {
        expect(result[key], 0, reason: key);
      }
      final id = result.settlements.single.eventId;
      expect(result.settlements.single.kind, 'serverSuperseded');
      expect(
        (await state.read('ack:$id'))!['request_id'],
        server.sent.single['request_id'],
      );
      expect(await state.read('batch:$id'), isNull);
      expect(await state.entries('receipt_due:'), isEmpty);
      expect(server.receiptCalls, 0);

      // Simulate a stop after the uploader commits and before the queue CAS.
      await reopen();
      now = now.add(const Duration(minutes: 16));
      await state.write('receipt_due:$id', {'ms': now.millisecondsSinceEpoch});
      final memory = f.Memory();
      for (final row in (await state.entries('')).entries) {
        await memory.write(row.key, row.value);
      }
      expect(await v3NextDue(state, now: now), isNull);
      expect(await v3NextDue(memory, now: now), isNull);
      final resumed = await run([input], observations: observations);
      expect(resumed.settlements.single.kind, 'serverSuperseded');
      await queue.acknowledgeSettlements(resumed.settlements, state: state);
      expect(await queue.pending(limit: 20), isEmpty);
      expect(server.sent, hasLength(1));
      expect(server.receiptCalls, 0);
      expect(await state.entries('receipt_due:'), isEmpty);
    },
  );

  test(
    'cached original superseded ACK finalizes across a binding change without HTTP',
    () async {
      final input = f.input('old-binding');
      await seedQueue([input]);
      final observations = queueObservations(await queue.pending(limit: 20));
      accessToken = null;
      await expectLater(
        run([input], observations: observations),
        throwsA(isA<V3Failure>()),
      );
      expect(wire, isEmpty);
      final batch = (await state.entries('batch:')).values.single;
      final event = (batch['events'] as List).single as Map;
      final id = event['event_id'];
      final ack = await server.post(
        'community-ingest-v3',
        batch,
        compressed: true,
      );
      supersede((ack['results'] as List).single as Map);
      await state.write('ack:$id', ack);
      await state.remove('head:old-binding');
      await reopen();
      accessToken = 'synthetic';
      now = now.add(const Duration(minutes: 16));
      final result = await run(
        [input],
        observations: observations,
        binding: {...evidence.binding, 'writer_epoch': 2},
      );
      expect(result['superseded'], 1);
      expect(result['acked'], 0);
      expect(wire, isEmpty);
      expect(await state.read('ack:$id'), ack);
      expect(await state.read('batch:$id'), isNull);
      expect(
        await queue.acknowledgeSettlements(result.settlements, state: state),
        {observations.single.itemId: 'acknowledged'},
      );
    },
  );

  test(
    'original body replay closes with saved ACK; bad local ACK cannot consume the queue',
    () async {
      final input = f.input('replay');
      await seedQueue([input]);
      final observations = queueObservations(await queue.pending(limit: 20));
      accessToken = null;
      await expectLater(
        run([input], observations: observations),
        throwsA(isA<V3Failure>()),
      );
      final batch = (await state.entries('batch:')).values.single;
      accessToken = 'synthetic';
      now = now.add(const Duration(minutes: 16));
      reviseAck = supersede;
      final result = await run([input], observations: observations);
      expect(result['superseded'], 1);
      expect(server.sent.single, batch);
      final id = result.settlements.single.eventId;
      final original = (await state.read('ack:$id'))!;
      await state.remove('ack:$id');
      await reopen();
      expect(
        await queue.acknowledgeSettlements(result.settlements, state: state),
        {observations.single.itemId: 'not_durable'},
      );
      final held = await run([input], observations: observations);
      expect(held.settlements, isEmpty);
      expect(held['waiting'], 1);
      expect(server.sent, hasLength(1));
      expect(server.receiptCalls, 0);
      await state.write('ack:$id', original);
      expect(
        await queue.acknowledgeSettlements(result.settlements, state: state),
        {observations.single.itemId: 'acknowledged'},
      );
    },
  );

  test(
    'expired upload lease takeover replays the same signed request',
    () async {
      final input = f.input('takeover');
      await seedQueue([input]);
      final observations = queueObservations(await queue.pending(limit: 20));
      server.lose = true;
      await expectLater(
        run([input], observations: observations),
        throwsA(isA<TimeoutException>()),
      );
      final first = server.sent.single;
      final event = (first['events'] as List).single as Map;
      final id = event['event_id'] as String;

      // The frozen owner's lease expired before this takeover.
      await db.update(
        'leases',
        {'until': isoUtc(DateTime.utc(2000))},
        where: 'name=?',
        whereArgs: ['upload'],
      );
      const newOwner = 'p1:new-owner:1:11111111-1111-4111-8111-111111111111';
      expect(
        await store.acquireLease(
          'upload',
          newOwner,
          const Duration(minutes: 2),
        ),
        isTrue,
      );

      final result = await run(
        [input],
        observations: observations,
        owner: newOwner,
      );
      expect(server.sent, hasLength(2));
      final second = server.sent.last;
      expect(second['request_id'], first['request_id']);
      expect(v3HashForRequest(second), v3HashForRequest(first));
      expect(second['events'], first['events']);
      // The fake server keys originals by event_id: two sends, one stored event.
      expect(server.originals, hasLength(1));
      expect(await state.read('ack:$id'), isNotNull);
      expect(result.settlements.single.eventId, id);
    },
  );

  test(
    'mixed run counts only the real stored ACK and keeps a separate waiting request',
    () async {
      final old = f.input('mixed-old');
      final saved = f.input('mixed-stored');
      final wait = f.input('mixed-wait');
      final inputs = [old, saved, wait];
      reviseAck = (row) {
        final source = server.originals[row['event_id']]!['source_report_id'];
        if (source == 'mixed-old') supersede(row);
        if (source == 'mixed-wait') row['status'] = 'future_status';
      };
      await seedQueue(inputs);
      final result = await run(
        inputs,
        maxTotal: 6,
        observations: queueObservations(await queue.pending(limit: 20)),
      );
      expect(result['sent'], 1);
      expect(result['acked'], 1);
      expect(result['published'], 1);
      expect(result['not_public'], 0);
      expect(result['superseded'], 1);
      expect(result['waiting'], 1);
      expect(server.sent, hasLength(3));
      expect(server.receiptBatchSizes, [1]);
      await queue.acknowledgeSettlements(result.settlements, state: state);
      expect(
        (await queue.pending(limit: 20)).single['source_id'],
        'mixed-wait',
      );
    },
  );

  test('multi-row ACK binds every event and rejects duplicate rows', () async {
    await run([f.input('wire-one'), f.input('wire-two')], maxTotal: 6);
    final one = server.sent.first;
    final two = server.sent.last;
    final body = {
      ...one,
      'events': [
        (one['events'] as List).single,
        (two['events'] as List).single,
      ],
    };
    final events = body['events'] as List;
    final digest = v3HashForRequest(body);
    Map<String, Object?> row(Map e) => {
      'event_id': e['event_id'],
      'status': 'superseded',
      'durable': true,
      'attested': false,
      'receipt_id': null,
      'parse_status': 'not_applicable',
      'publication_status': 'pending',
      'not_public_reason': null,
      'content': server.content(e, false),
    };
    final first = row(events[0] as Map), second = row(events[1] as Map);
    final response = <String, Object?>{
      'protocol': 3,
      'request_id': body['request_id'],
      'request_digest': digest,
      'dataset_revision': '1',
      'eligibility_revision': '1',
      'challenge': null,
      'results': [first, second],
    };
    expect(() => validateV3Ack(response, body, digest), returnsNormally);
    expect(
      () => validateV3Ack(
        {
          ...response,
          'results': [first, first],
        },
        body,
        digest,
      ),
      throwsFormatException,
    );
    expect(
      () => validateV3Ack({...response, 'protocol': 3.0}, body, digest),
      throwsFormatException,
    );
    expect(
      () => validateV3Ack(
        {...response, 'request_digest': '0' * 64},
        body,
        digest,
      ),
      throwsFormatException,
    );
  });

  test(
    'an unrelated UUID or mutable head does not inherit the original queue disposition',
    () async {
      final input = f.input('wrong-uuid');
      await seedQueue([input]);
      reviseAck = supersede;
      final observations = queueObservations(await queue.pending(limit: 20));
      final original = await run([input], observations: observations);
      final witness = original.settlements.single;
      final unrelated = V3QueueObservation(
        scope: witness.scope,
        itemId: 'unrelated-uuid',
        identity: witness.identity,
        sourceId: witness.observation.sourceId,
        state: 'ready',
      );
      final rejected = await run([input], observations: [unrelated]);
      expect(rejected.settlements, isEmpty);
      expect(wire, hasLength(1));
      final head = (await state.read('head:wrong-uuid'))!;
      final originalEvent = head['event'] as Map;
      await state.write('head:wrong-uuid', {
        ...head,
        'event': {...originalEvent, 'event_id': 'replacement'},
      });
      await state.remove('ack:${witness.eventId}');
      final wrongHead = await run([input], observations: observations);
      expect(wrongHead.settlements, isEmpty);
      expect(wrongHead['superseded'], 0);
      expect(await state.read('ack:replacement'), isNull);
    },
  );

  for (final conflict in [false, true]) {
    test(
      'old ack_batch_mismatch quarantine reclassifies only exact evidence; conflict=$conflict',
      () async {
        final input = f.input('quarantine');
        await seedQueue([input]);
        final observations = queueObservations(await queue.pending(limit: 20));
        accessToken = null;
        await expectLater(
          run([input], observations: observations),
          throwsA(isA<V3Failure>()),
        );
        final body = (await state.entries('batch:')).values.single;
        final e = (body['events'] as List).single as Map;
        final id = e['event_id'] as String;
        final witness = (await state.read('observation:$id'))!;
        final ack = await server.post(
          'community-ingest-v3',
          body,
          compressed: true,
        );
        supersede((ack['results'] as List).single as Map);
        Future<void> quarantine(
          String eventId,
          String reason, {
          bool original = false,
        }) => quarantineEntry(
          state,
          keyId: eventId,
          body: original ? body : null,
          cachedAck: original ? ack : null,
          reason: reason,
          sourceReportId: e['source_report_id'] as String,
          rawSha256: (e['raw'] as Map)['sha256'],
          supplementSha256: e['supplement_sha256'],
          connectionId: body['connection_id'],
          consentGrantId: body['consent_grant_id'],
          writerEpoch: body['writer_epoch'],
          observation: witness,
        );
        await quarantine(id, 'ack_batch_mismatch', original: true);
        await quarantine('other-member', 'other_reason');
        final guards = (await state.entries('qguard:')).keys.single;
        final marker = await state.read('quarantined:$id');
        if (conflict) {
          await state.write('receipt:$id', {'receipt_id': 'real-receipt'});
        }
        await reopen();
        accessToken = 'synthetic';
        now = now.add(const Duration(minutes: 16));
        final result = await run([input], observations: observations);
        expect(result['superseded'], conflict ? 0 : 1);
        expect(result['acked'], 0);
        expect(server.receiptCalls, 0);
        expect(wire, isEmpty);
        expect(await state.read('qbatch:$id'), body);
        expect(await state.read('qack:$id'), ack);
        expect(await state.read('quarantined:$id'), marker);
        if (!conflict) {
          await queue.acknowledgeSettlements(result.settlements, state: state);
          expect(await queue.pending(limit: 20), isEmpty);
          expect(await state.read('batch:$id'), isNull);
        }
        await reopen();
        await run([], maxTotal: 1);
        expect(
          (await v3UnresolvedIntents(state, guards)).keys,
          unorderedEquals([if (conflict) id, 'other-member']),
        );
      },
    );
  }

  for (final invalid in <String, void Function(Map)>{
    'missing receipt key': (row) => row.remove('receipt_id'),
    'missing public reason': (row) => row.remove('not_public_reason'),
    'wrong revision': (row) =>
        (row['content'] as Map)['content_revision'] = 100,
    'unrelated raw': (row) => (row['content'] as Map)['raw_sha256'] = 'f' * 64,
    'mixed boolean': (row) => row['attested'] = 0,
    'contradictory error': (row) =>
        row['error'] = {'code': 'ownership_excluded'},
    'stored with null receipt': (row) => row['status'] = 'stored',
  }.entries) {
    test(
      'invalid superseded fixture remains quarantined: ${invalid.key}',
      () async {
        reviseAck = (row) {
          supersede(row);
          invalid.value(row);
        };
        final result = await run([f.input('invalid')]);
        expect(result['quarantined'], 1);
        expect(result['superseded'], 0);
        expect(result['acked'], 0);
        expect(await state.entries('tracking:'), isEmpty);
        expect(server.receiptCalls, 0);
      },
    );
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
