import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'upload_test.dart' as f;

const binding = {
  'connection_id': '55555555-5555-4555-8555-555555555555',
  'consent_grant_id': '66666666-6666-4666-8666-666666666666',
  'writer_epoch': 7,
};
Uint8List der() => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);

class ProbeApi extends f.Api {
  bool unknown = false,
      extra = false,
      largeKnown = false,
      receiptExtra = false,
      receiptLarge = false;
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    final r = await super.post(route, body, compressed: compressed);
    if (!route.endsWith('/receipts')) {
      final row = (r['results'] as List).single as Map;
      if (unknown) row['status'] = 'future_status';
      if (largeKnown) row['parse_status'] = 'x' * 17000;
      if (extra) {
        r['future_extension'] = {
          'raw': {'body': 'x' * 17000},
        };
        row['future_extension'] = {'body': 'x' * 17000};
        (row['content'] as Map)['future_extension'] = {'body': 'x' * 17000};
      }
    } else {
      for (final row in r['results'] as List) {
        if (receiptExtra) {
          row['future_extension'] = {
            'raw': {'body': 'x' * 17000},
          };
          (row['content'] as Map)['future_extension'] = {'body': 'x' * 17000};
        }
        if (receiptLarge) row['not_public_reason'] = 'x' * 17000;
      }
    }
    return r;
  }
}

void main() {
  sqfliteFfiInit();
  late Directory dir;
  late Database db;
  late SqlV3State state;
  late ProbeApi api;
  late DateTime tick;
  Map<String, Object?>? journalExtra;
  V3Upload worker() => V3Upload(
    api: api,
    state: state,
    session: () async => f.issued(),
    sequence: (_) async => 1,
    sign: (_) async => der(),
    current: () async => true,
    runId: () async => 'run',
    now: () => tick,
    journalEvidence: (_) async => journalExtra,
  );
  Future<V3UploadResult> run(
    List<Map<String, Object?>> inputs, {
    List<V3QueueObservation> obs = const [],
  }) => worker().run(
    inputs: inputs,
    observations: obs,
    version: '2.7.0',
    trigger: 'manual',
    datasetKey: 'a' * 64,
    binding: binding,
    accountId: '33333333-3333-4333-8333-333333333333',
  );
  Future<void> reopen() async {
    await db.close();
    db = await databaseFactoryFfi.openDatabase('${dir.path}/probe.db');
    state = SqlV3State(db, 'scope');
  }

  Future<void> quarantine(Map<String, Object?> e) async {
    final id = e['event_id'] as String;
    await quarantineEntry(
      state,
      keyId: id,
      body: {
        'request_id': 'q-$id',
        'events': [e],
        ...binding,
      },
      reason: 'definitive_reject_signature_invalid',
      sourceReportId: e['source_report_id'] as String,
      rawSha256: (e['raw'] as Map)['sha256'],
      supplementSha256: e['supplement_sha256'],
      connectionId: binding['connection_id'],
      consentGrantId: binding['consent_grant_id'],
      writerEpoch: 7,
      quarantinedAtMs: tick.millisecondsSinceEpoch,
      observation: await state.read('observation:$id'),
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('astra-m1c12-');
    db = await databaseFactoryFfi.openDatabase('${dir.path}/probe.db');
    state = SqlV3State(db, 'scope');
    await state.initialize();
    api = ProbeApi()..receiptState = 'published';
    tick = DateTime.utc(2026, 11, 2);
    journalExtra = null;
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });
  test('fix1_guard_refreshes_for_second_quarantined_intent', () async {
    final a = f.input('same-source', 20), b = f.input('same-source', 30);
    final a1 = await worker().event(a, binding: binding);
    await quarantine(a1);
    tick = tick.add(const Duration(hours: 1));
    await run([b]);
    tick = tick.add(const Duration(hours: 1));
    final a2 = await worker().event(a, binding: binding);
    await quarantine(a2);
    final expectedAt = tick.millisecondsSinceEpoch;
    final firstEvidence = await state.read('qbatch:${a1['event_id']}');
    await quarantine(a1);
    expect(
      (await state.entries('qguard:')).values.single['quarantined_event_id'],
      a2['event_id'],
    );
    expect(await repairQuarantined(state, a1['event_id'] as String), true);
    expect(
      (await state.entries('qguard:')).values.single['quarantined_event_id'],
      a2['event_id'],
    );
    expect(await state.read('qbatch:${a1['event_id']}'), firstEvidence);
    await state.remove('head:same-source');
    await reopen();
    final before = api.sent.length;
    final result = await run([a]);
    expect(result['sent'], 0);
    final guard = (await state.entries('qguard:')).values.single;
    expect(guard['quarantined_at_ms'], expectedAt);
    expect(guard['quarantined_event_id'], a2['event_id']);
    expect(await state.read('quarantined:${a1['event_id']}'), isNotNull);
    expect(await state.read('quarantined:${a2['event_id']}'), isNotNull);

    expect(
      api.sent.length,
      before,
      reason:
          'same second quarantined intent must not be reissued after head loss/reopen',
    );
  });
  test('fix1_cached_old_ack_cannot_settle_new_aba_observation', () async {
    final a = f.input('same-source', 20), b = f.input('same-source', 30);
    final old = await worker().event(a, binding: binding);
    final id = old['event_id'] as String;
    final signed = await signV3Batch(
      v3Envelope(
        session: f.issued(),
        events: [old],
        sequence: 1,
        runId: 'run',
        version: '2.7.0',
        trigger: 'manual',
      ),
      (_) async => der(),
    );
    final ack = await api.post(
      'community-ingest-v3',
      signed.body,
      compressed: true,
    );
    await state.write('batch:$id', signed.body);
    await state.write('ack:$id', ack);
    tick = tick.add(const Duration(hours: 1));
    await worker().event(b, binding: binding);
    final queue = V3SourceQueue(db, 'queue-scope', current: (_) async => true);
    await queue.initialize();
    final identity = v3SourceIdentity(
      sourceId: 'same-source',
      state: 'ready',
      rawSha256: (a['raw'] as Map)['sha256'],
      supplementSha256: a['supplement_sha256'],
    );
    await db.insert('v3_source_queue', {
      'scope': 'queue-scope',
      'item_id': 'new-A-observation',
      'source_id': 'same-source',
      'identity': identity,
      'source_state': 'ready',
    });
    final obs = V3QueueObservation(
      scope: 'queue-scope',
      itemId: 'new-A-observation',
      identity: identity,
      sourceId: 'same-source',
      state: 'ready',
    );
    tick = tick.add(const Duration(hours: 1));
    api.unknown = true;
    final result = await run([a], obs: [obs]);
    final current =
        ((await state.read('head:same-source'))!['event'] as Map)['event_id'];
    final outcome = await queue.acknowledgeSettlements(
      result.settlements,
      state: state,
    );

    expect(
      result.settlements,
      isEmpty,
      reason:
          'old event content equality cannot prove new queue observation delivery',
    );
    expect(outcome, isEmpty);
    expect(result.unsettled, contains('new-A-observation'));
    expect((await queue.pending()).single['delivery'], 'pending');
    expect(current, isNot(id));
    await reopen();
    api.unknown = false;
    final currentBody = (await state.read('batch:$current'))!;
    await state.write(
      'ack:$current',
      await api.post('community-ingest-v3', currentBody, compressed: true),
    );
    final before = api.sent.length;
    final recovered = await run([a], obs: [obs]);
    expect(recovered.settlements.single.eventId, current);
    expect(
      api.sent.length,
      before,
      reason: 'durable same-item event link survives reopen',
    );
  });
  test('fix1_tracking_projects_unknown_ack_extensions', () async {
    api.extra = true;
    await run([f.input('metadata')]);
    final tracking = (await state.entries('tracking:')).values.single;
    final bytes = utf8.encode(jsonEncode(tracking)).length;

    expect(
      bytes,
      lessThanOrEqualTo(16 * 1024),
      reason: 'D32 handoff metadata must remain bounded and raw-free',
    );
    expect(jsonEncode(tracking), isNot(contains('future_extension')));
    expect(jsonEncode(tracking), isNot(contains('x' * 17000)));
  });
  Future<Map<String, Object?>> pending(String source) async {
    final e = await worker().event(f.input(source), binding: binding);
    return (await signV3Batch(
      v3Envelope(
        session: f.issued(),
        events: [e],
        sequence: 1,
        runId: 'run',
        version: '2.7.0',
        trigger: 'manual',
      ),
      (_) async => der(),
    )).body;
  }

  test('fix1_scope_shape_is_checked_before_http', () async {
    final cases = <Map<String, Object?>>[
      {},
      {'dataset_key': null},
      {'dataset_key': 7},
      {'dataset_key': 'b' * 64},
    ];
    for (var i = 0; i < cases.length; i++) {
      state = SqlV3State(db, 'dataset-case-$i');
      api = ProbeApi()..receiptState = 'published';
      final original = await pending('bad-$i');
      final bad = {...original}..remove('dataset_key');
      bad.addAll(cases[i]);
      final id = ((bad['events'] as List).single as Map)['event_id'] as String;
      await state.write('batch:$id', bad);
      final healthy = await pending('healthy-$i');
      final goodId =
          ((healthy['events'] as List).single as Map)['event_id'] as String;
      await state.write('batch:$goodId', healthy);
      await run([]);
      expect(api.sent, hasLength(1));
      expect(
        ((api.sent.single['events'] as List).single as Map)['event_id'],
        goodId,
      );
      expect(
        (await state.read('quarantined:$id'))!['reason'],
        i == 3 ? 'scope_mismatch' : 'scope_shape',
      );
      expect(
        await state.read('batch:$id'),
        bad,
        reason: 'K-based original preservation without re-signing',
      );
      expect(await state.read('tracking:$goodId'), isNotNull);
    }
  });

  test('fix1_other_scope_and_origin_types_are_not_http_permission', () async {
    final cases = <Map<String, Object?>>[
      {'account_id': null},
      {'account_id': 7},
      {'connection_id': <String, Object?>{}},
      {'consent_grant_id': []},
      {'writer_epoch': '7'},
      {'consent_epoch': '3'},
      {'run_id': {}},
      {'purpose': {}},
      {'protocol': '3'},
      {'sequence': '1'},
      {'signature': 7},
    ];
    for (var i = 0; i < cases.length; i++) {
      state = SqlV3State(db, 'type-case-$i');
      api = ProbeApi();
      final original = await pending('type-bad-$i');
      final id =
          ((original['events'] as List).single as Map)['event_id'] as String;
      final bad = {...original, ...cases[i]};
      await state.write('batch:$id', bad);
      final healthy = await pending('type-healthy-$i');
      final goodId =
          ((healthy['events'] as List).single as Map)['event_id'] as String;
      await state.write('batch:$goodId', healthy);
      await run([]);
      expect(
        api.sent,
        hasLength(1),
        reason: 'only healthy sends: type case $i',
      );
      expect(
        ((api.sent.single['events'] as List).single as Map)['event_id'],
        goodId,
      );
      expect(await state.read('quarantined:$id'), isNotNull);
    }
  });

  test('fix1_minimum_tracking_overflow_rolls_back_finalize', () async {
    api.largeKnown = true;
    await expectLater(
      run([f.input('oversize-known')]),
      throwsA(isA<V3StorageWait>()),
    );
    final body = api.sent.single;
    final id = ((body['events'] as List).single as Map)['event_id'] as String;
    await reopen();
    expect(await state.read('batch:$id'), body);
    expect(await state.read('ack:$id'), isNull);
    expect(await state.read('tracking:$id'), isNull);
    expect(await state.entries('settlement:'), isEmpty);
    expect(await state.read('receipt_due:$id'), isNull);
    state = SqlV3State(db, 'all-writes-fail');
    await db.execute(
      "CREATE TRIGGER all_writes_fail BEFORE INSERT ON v3_client_state BEGIN SELECT RAISE(FAIL,'synthetic'); END",
    );
    await expectLater(
      run([f.input('disk-full')]),
      throwsA(isA<V3StorageWait>()),
    );
    expect(
      await state.entries(''),
      isEmpty,
      reason: 'retry clock failure must not hide typed storage wait',
    );
    await db.execute('DROP TRIGGER all_writes_fail');
  });

  test('fix1_receipt_and_observation_extensions_are_projected', () async {
    journalExtra = {
      'journal_revision': 1,
      'future_extension': {
        'raw': {'body': 'x' * 17000},
      },
    };
    api.receiptExtra = true;
    await run([f.input('projection')]);
    for (final prefix in ['tracking:', 'receipt:', 'observation:']) {
      final row = (await state.entries(prefix)).values.single;
      expect(utf8.encode(jsonEncode(row)).length, lessThan(16 * 1024));
      expect(jsonEncode(row), isNot(contains('future_extension')));
    }
  });

  test('fix1_receipt_metadata_overflow_retains_tracking_and_due', () async {
    api.receiptLarge = true;
    await expectLater(
      run([f.input('receipt-overflow')]),
      throwsA(isA<V3StorageWait>()),
    );
    final body = api.sent.single;
    final id = ((body['events'] as List).single as Map)['event_id'] as String;
    await reopen();
    expect(await state.read('receipt:$id'), isNull);
    expect(await state.read('tracking:$id'), isNotNull);
    expect(await state.read('receipt_due:$id'), isNotNull);
    expect(await state.read('batch:$id'), isNull);
    api.receiptLarge = false;
    await state.remove('retry');
    await run([]);
    expect((await state.read('receipt:$id'))!['state'], 'published');
    expect(api.sent, hasLength(1));
  });

  test('fix1_legacy_tracking_is_compacted_on_cached_finalize', () async {
    await run([f.input('legacy-metadata')]);
    final body = api.sent.single;
    final id = ((body['events'] as List).single as Map)['event_id'] as String;
    final tracking = (await state.read('tracking:$id'))!;
    (tracking['ack'] as Map)['future_extension'] = {
      'raw': {'body': 'x' * 17000},
    };
    await state.write('tracking:$id', tracking);
    await state.write('batch:$id', body);
    final before = api.sent.length;
    await run([]);
    final compact = (await state.read('tracking:$id'))!;
    expect(jsonEncode(compact), isNot(contains('future_extension')));
    expect(utf8.encode(jsonEncode(compact)).length, lessThan(16 * 1024));
    expect(api.sent.length, before);
    expect(await state.read('batch:$id'), isNull);
  });

  test('fix1_guard_refresh_failure_keeps_previous_barrier_atomically', () async {
    final a = f.input('atomic-guard', 20), b = f.input('atomic-guard', 30);
    final first = await worker().event(a, binding: binding);
    await quarantine(first);
    tick = tick.add(const Duration(hours: 1));
    await run([b]);
    tick = tick.add(const Duration(hours: 1));
    final second = await worker().event(a, binding: binding);
    final before = await state.entries('');
    await db.execute(
      "CREATE TRIGGER guard_failure BEFORE INSERT ON v3_client_state WHEN substr(NEW.key,1,7)='qguard:' BEGIN SELECT RAISE(FAIL,'synthetic'); END",
    );
    await expectLater(quarantine(second), throwsA(isA<V3StorageWait>()));
    await reopen();
    expect(await state.entries(''), before);
    await db.execute('DROP TRIGGER guard_failure');
    await quarantine(second);
    expect(
      (await state.entries('qguard:')).values.single['quarantined_event_id'],
      second['event_id'],
    );
  });

  test(
    'fix1_unlinked_legacy_settlement_and_transient_observation_are_not_acknowledged',
    () async {
      final a = f.input('legacy-link');
      await run([a]);
      final oldId =
          ((api.sent.single['events'] as List).single as Map)['event_id']
              as String;
      final identity = v3SourceIdentity(
        sourceId: 'legacy-link',
        state: 'ready',
        rawSha256: (a['raw'] as Map)['sha256'],
        supplementSha256: a['supplement_sha256'],
      );
      final obs = V3QueueObservation(
        scope: 'queue-scope',
        itemId: 'legacy-false-result',
        identity: identity,
        sourceId: 'legacy-link',
        state: 'ready',
      );
      final oldSettlement = V3Settlement(
        observation: obs,
        eventId: oldId,
        kind: 'delivered',
        reference: 'tracking:$oldId',
      );
      await state.write(
        'settlement:${v3Hash(obs.scope)}:${obs.itemId}',
        oldSettlement.toJson(),
      );
      await worker().event(f.input('legacy-link', 30), binding: binding);
      api.unknown = true;
      final result = await run([a], obs: [obs]);
      expect(result.settlements, isEmpty);
      expect(result.unsettled, contains(obs.itemId));
      final queue = V3SourceQueue(db, obs.scope, current: (_) async => true);
      await queue.initialize();
      await db.insert('v3_source_queue', {
        'scope': obs.scope,
        'item_id': obs.itemId,
        'source_id': obs.sourceId,
        'identity': identity,
        'source_state': 'ready',
      });
      expect(
        (await queue.acknowledgeSettlements([
          oldSettlement,
        ], state: state))[obs.itemId],
        'not_durable',
      );
      final unavailable = V3QueueObservation(
        scope: 'queue-scope',
        itemId: 'transient',
        identity: 'transient',
        sourceId: 'unavailable',
        state: 'unavailable',
      );
      final waiting = await run([], obs: [unavailable]);
      expect(waiting.settlements, isEmpty);
      expect(waiting.unsettled, contains('transient'));
    },
  );

  test(
    'control valid scope ACK produces bounded tracking and current settlement',
    () async {
      final a = f.input('control');
      final identity = v3SourceIdentity(
        sourceId: 'control',
        state: 'ready',
        rawSha256: (a['raw'] as Map)['sha256'],
        supplementSha256: a['supplement_sha256'],
      );
      final obs = V3QueueObservation(
        scope: 'queue-scope',
        itemId: 'control-item',
        identity: identity,
        sourceId: 'control',
        state: 'ready',
      );
      final result = await run([a], obs: [obs]);
      expect(api.sent, hasLength(1));
      expect(result.settlements, hasLength(1));
      final tracking = (await state.entries('tracking:')).values.single;
      expect(utf8.encode(jsonEncode(tracking)).length, lessThan(16 * 1024));
    },
  );
  test(
    'control first quarantine without new B remains blocked after reopen',
    () async {
      final a = f.input('control');
      final e = await worker().event(a, binding: binding);
      await quarantine(e);
      await state.remove('head:control');
      await reopen();
      await run([a]);
      expect(api.sent, isEmpty);
      expect(await state.read('head:control'), isNull);
    },
  );
  test('fix1_quarantine_metadata_projection_and_limit', () async {
    final marker = <String, Object?>{'reason': 'r' * 16360};
    expect(utf8.encode(jsonEncode(marker)).length, lessThan(16 * 1024));
    await state.write('quarantined:legacy-limit', marker);
    await expectLater(
      quarantineEntry(
        state,
        keyId: 'legacy-limit',
        body: {'_v3_decode_error': 'decode_failure_json', 'bytes': 4},
        reason: 'test',
      ),
      throwsA(isA<V3StorageWait>()),
    );
    expect(await state.read('quarantined:legacy-limit'), marker);
    expect(await state.read('qbatch:legacy-limit'), isNull);
    state = SqlV3State(db, 'guard-floor-metadata');
    final body = await pending('guard-floor');
    final id = ((body['events'] as List).single as Map)['event_id'] as String;
    await state.write('rev:guard-floor', {
      'max': {
        'raw': {'body': 'not-metadata'},
      },
    });
    await state.write('batch:$id', {...body, 'dataset_key': 7});
    await run([]);
    final guard = (await state.entries('qguard:')).values.single;
    expect(guard['floor_revision'], isNull);
    expect(jsonEncode(guard), isNot(contains('not-metadata')));
    expect(api.sent, isEmpty);
  });
}
