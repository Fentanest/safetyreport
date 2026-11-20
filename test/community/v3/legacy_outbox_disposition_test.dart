import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/v3/recovery_frozen_snapshot.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'upload_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const owner = '33333333-3333-4333-8333-333333333333';
  final dataset = 'a' * 64;
  final binding = <String, Object?>{
    'connection_id': '55555555-5555-4555-8555-555555555555',
    'consent_grant_id': '66666666-6666-4666-8666-666666666666',
    'writer_epoch': 1,
  };
  final scope = LegacyScope(
    owner: owner,
    dataset: dataset,
    local: 'local',
    fingerprint: 'fp',
    binding: binding,
  );
  late Directory dir;
  late CommunityStore store;
  late LegacyOutbox legacy;
  late SqlV3State state;
  bool current = true;
  bool witness = false;
  final snapshots = <String, Map<String, Object?>>{};

  Future<Map<String, Object?>?> verify(
    DatabaseExecutor tx,
    Map<String, Object?> row,
  ) async {
    if (!witness) return null;
    final snapshot = jsonDecode(row['raw_event_json'] as String) as Map;
    return {
      'owner': owner,
      'dataset_key': row['dataset_key'],
      'local_dataset_id': row['local_dataset_id'],
      'contributor_fingerprint': row['contributor_fingerprint'],
      ...binding,
      'journal_event_id': row['event_id'],
      'journal_revision': row['source_revision'],
      'source_report_id': row['source_report_id'],
      'raw_sha256': (snapshot['raw'] as Map)['sha256'],
      'supplement_sha256': snapshot['supplement_sha256'],
      'witness_ref': 'synthetic-historical-owner',
    };
  }

  Future<void> open() async {
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    legacy = LegacyOutbox(
      sqlState: (tx, scope) => SqlV3State(tx, scope),
      db: store.db,
      scope: scope,
      current: (_) async => current,
      verifyOrigin: witness ? verify : null,
      load: (id) async => snapshots[id] == null
          ? const RawSnapshotLoad(RawSnapshotState.missing)
          : RawSnapshotLoad(RawSnapshotState.ready, snapshots[id]),
    );
    await legacy.initialize();
    state = SqlV3State(store.db, scope.stateScope);
  }

  Future<void> reopen() async {
    await CommunityStore.closeForTest(store.path);
    await open();
  }

  setUp(() async {
    sqfliteFfiInit();
    current = true;
    witness = false;
    snapshots.clear();
    dir = await Directory.systemTemp.createTemp('m3b-test-');
    await open();
    await store.setMeta(
      'v3_activation:$owner/$dataset',
      jsonEncode({'contributor_fingerprint': 'fp'}),
    );
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Map<String, Object?> raw(String source) {
    final input = fixture.input(source);
    input['supplement_sha256'] = v3Hash(input['supplement']);
    return input;
  }

  Future<int> seed(
    int n, {
    String? fp = 'fp',
    Object? datasetValue,
    String? source,
    String state = 'pending',
    bool missing = false,
  }) async {
    final id = source ?? 'source$n';
    final input = raw(id);
    snapshots[id] = input;
    await store.db.insert('source_journal', {
      'event_id': 'journal$n',
      'project_namespace': 'ns',
      'local_dataset_id': 'local',
      'dataset_key': datasetValue ?? dataset,
      'source_report_id': id,
      'source_revision': n,
      'event_type': 'completed_observation',
      'captured_at': '2026-11-02T00:00:00Z',
      'capture_trigger': 'synthetic',
      'schema_version': 1,
      'parser_version': 'test',
      'payload_json': '{}',
      'payload_sha256': 'payload',
      'eligible': 1,
      'contributor_fingerprint': fp,
      ...binding,
      'personal_save_state': 'saved',
      'raw_event_json': missing ? null : jsonEncode(input),
    });
    return store.db.insert('outbox', {
      'event_id': 'journal$n',
      'state': state,
      'enqueued_trigger': 'synthetic',
      'enqueued_at': '2026-11-02T00:00:00Z',
    });
  }

  Future<Map<String, Object?>> target(
    int n,
    String eventId, {
    bool inactive = false,
    bool ack = false,
    int revision = 10,
  }) async {
    final input = snapshots['source$n'] ?? raw('source$n');
    final e = {...input, 'event_id': eventId, 'source_revision': revision};
    final observation = {
      'source_report_id': 'source$n',
      'source_revision': revision,
      'journal_event_id': 'journal$n',
      'journal_revision': n,
      'raw_sha256': (input['raw'] as Map)['sha256'],
      'supplement_sha256': input['supplement_sha256'],
      'binding': binding,
      'created_at_ms': 1,
    };
    final identity = v3SourceIdentity(
      sourceId: 'source$n',
      state: 'ready',
      rawSha256: observation['raw_sha256'],
      supplementSha256: observation['supplement_sha256'],
    );
    final item = 'item-$eventId';
    await store.db.insert('v3_source_queue', {
      'scope': scope.queueScope,
      'item_id': item,
      'source_id': 'source$n',
      'identity': identity,
      'source_state': 'ready',
    });
    await state.write('observation:$eventId', observation);
    await state.write('intent_item:${v3Hash(scope.queueScope)}:$item', {
      'scope': scope.queueScope,
      'item_id': item,
      'identity': identity,
      'source_id': 'source$n',
      'state': 'ready',
      'event_id': eventId,
    });
    final body = <String, Object?>{
      'protocol': 3,
      'purpose': 'upload',
      'request_id': 'request-$eventId',
      'account_id': owner,
      'dataset_key': dataset,
      ...binding,
      'events': [e],
    };
    await state.write(inactive ? 'qbatch:$eventId' : 'batch:$eventId', body);
    if (inactive) {
      await state.write('quarantined:$eventId', {
        'reason': 'synthetic',
        'source_report_id': 'source$n',
      });
    }
    if (ack) {
      await state.write('ack:$eventId', {
        'protocol': 3,
        'request_id': body['request_id'],
        'request_digest': v3HashForRequest(body),
        'dataset_revision': '1',
        'eligibility_revision': '1',
        'challenge': null,
        'results': [
          {
            'event_id': eventId,
            'status': 'stored',
            'durable': true,
            'attested': true,
            'receipt_id': 'receipt-$eventId',
            'content': {
              'source_report_key': v3SourceKey('source$n'),
              'raw_sha256': observation['raw_sha256'],
              'supplement_sha256': observation['supplement_sha256'],
              'content_revision': revision,
            },
            'parse_status': 'pending',
            'publication_status': 'pending',
            'not_public_reason': null,
          },
        ],
      });
    }
    return e;
  }

  Future<int> count(String table) => store.db
      .rawQuery('SELECT COUNT(*) n FROM $table')
      .then((r) => r.single['n'] as int);

  test(
    'legacy_disposition_table_is_total_and_exclusive: seal, outside, wait and close',
    () async {
      final orphan = await seed(1, missing: true);
      final other = await seed(2, fp: 'other');
      final nullDataset = await seed(3);
      await store.db.update(
        'source_journal',
        {'dataset_key': null},
        where: 'event_id=?',
        whereArgs: ['journal3'],
      );
      final inactive = await seed(4, datasetValue: 'not-active');
      expect(await legacy.process(orphan), 'sealed');
      for (final row in [other, nullDataset, inactive]) {
        expect(await legacy.process(row), 'outside');
      }
      final pending = await seed(5, state: 'in_flight');
      await store.db.update(
        'outbox',
        {'attempt_count': 1},
        where: 'rowid=?',
        whereArgs: [pending],
      );
      expect(await legacy.process(pending), 'waiting');
      expect(await count('legacy_outbox_disposition'), 2);
      expect(
        (await LegacyOutbox.summary(store.db, scope.stateScope)).closedStored,
        0,
      );
    },
  );

  test(
    'legacy_original_scope_is_required: current login/activation is no witness',
    () async {
      final row = await seed(1);
      final original = await store.db.query('source_journal');
      final outbox = await store.db.query('outbox');
      expect(await legacy.process(row), 'sealed');
      expect(await store.db.query('source_journal'), original);
      expect(await store.db.query('outbox'), outbox);
      expect((await legacy.disposition(row))!['audience'], isNull);
      expect(
        (await LegacyOutbox.summary(store.db, scope.stateScope)).unknown,
        1,
      );
    },
  );

  test(
    'normal legacy refuses an externally supplied proof for a different original owner',
    () async {
      witness = true;
      await reopen();
      final row = await seed(1);
      final original = await store.db.query('source_journal');
      final bad = LegacyOutbox(
        db: store.db,
        scope: scope,
        current: (_) async => current,
        sqlState: (tx, scope) => SqlV3State(tx, scope),
        verifyOrigin: (tx, journal) async => {
          ...(await verify(tx, journal))!,
          'owner': 'different-original-owner',
        },
        load: (id) async =>
            RawSnapshotLoad(RawSnapshotState.ready, snapshots[id]),
      );
      expect(await bad.process(row), 'sealed');
      expect((await bad.disposition(row))!['reason'], 'origin_conflict');
      expect(await store.db.query('source_journal'), original);
      expect(await count('legacy_outbox_handoff'), 0);
    },
  );

  test(
    'legacy_adopts_existing_v3_intent_without_reissue: first H after E1 then reopen',
    () async {
      final row = await seed(1);
      await target(1, 'E1');
      final original = await state.entries('');
      expect(await legacy.process(row), 'transferred');
      final first = (await legacy.disposition(row))!;
      expect(first['reason'], 'bind_existing_target');
      expect(await count('legacy_outbox_handoff'), 1);
      await reopen();
      expect(await legacy.process(row), 'transferred');
      expect((await legacy.disposition(row))!['event_id'], 'E1');
      expect(await count('v3_source_queue'), 1);
      expect(await state.entries(''), original);
    },
  );

  test(
    'normal legacy keeps different original journal scopes in distinct handoff identities',
    () async {
      final first = await seed(1), second = await seed(2);
      await target(1, 'E1');
      await target(2, 'E2');
      expect(await legacy.process(first), 'transferred');
      expect(await legacy.process(second), 'transferred');
      final a = (await legacy.disposition(first))!['origin'],
          b = (await legacy.disposition(second))!['origin'];
      expect(a, isNot(b));
      expect(await count('legacy_outbox_handoff'), 2);
      expect((await legacy.handoff(store.db, a as String))!['event_id'], 'E1');
      expect((await legacy.handoff(store.db, b as String))!['event_id'], 'E2');
    },
  );

  test(
    'readonly original target checks exact SQLite crosswalk without changing rows, cursor or DB bytes',
    () async {
      await seed(1);
      await target(1, 'E1');
      final row = (await store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: ['journal1'],
      )).single;
      final content = readLegacyContentEvidence(row)!;
      final original = await state.entries(''),
          queue = await store.db.query('v3_source_queue');
      final before = await File(store.path).readAsBytes(),
          changes = (await store.db.rawQuery(
            'SELECT total_changes() n',
          )).single['n'];
      final result = await store.db.transaction(
        (tx) => inspectLegacyOriginalTargetReadOnly(
          tx: tx,
          scope: scope,
          state: SqlV3State.readOnly(tx, state.scope),
          row: row,
          content: content,
          id: 'E1',
        ),
      );
      expect(result!['event_id'], 'E1');
      expect(result['item_id'], 'item-E1');
      expect(result['stored'], false);
      expect(result['unknown'], false);
      expect(await state.entries(''), original);
      expect(await store.db.query('v3_source_queue'), queue);
      expect(
        (await store.db.rawQuery('SELECT total_changes() n')).single['n'],
        changes,
      );
      expect(await File(store.path).readAsBytes(), before);
      await expectLater(
        inspectLegacyOriginalTargetReadOnly(
          tx: store.db,
          scope: scope,
          state: SqlV3State.readOnly(store.db, 'foreign-scope'),
          row: row,
          content: content,
          id: 'E1',
        ),
        throwsArgumentError,
      );
      await state.write('observation:E1', {
        ...original['observation:E1']!,
        'journal_revision': 2,
      });
      expect(
        await inspectLegacyOriginalTargetReadOnly(
          tx: store.db,
          scope: scope,
          state: SqlV3State.readOnly(store.db, state.scope),
          row: row,
          content: content,
          id: 'E1',
        ),
        isNull,
      );
    },
  );

  test(
    'readonly snapshot validates actual legacy H and history while preserving original rows and signing inputs',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final physical = await seed(1);
      const id = '11111111-1111-4111-8111-111111111112';
      final event = await target(1, id);
      var signCalls = 0;
      final signed = await signV3Batch(
        v3Envelope(
          session: fixture.issued(overrides: binding),
          events: [event],
          sequence: 1,
          runId: 'original-run',
          version: '2.7.5',
          trigger: 'realtime',
        ),
        (_) async {
          signCalls++;
          return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
        },
      );
      await state.write('batch:$id', signed.body);
      expect(await legacy.process(physical), 'transferred');
      final h = await store.db.query('legacy_outbox_handoff'),
          index = await store.db.query('legacy_outbox_handoff_items'),
          d = await store.db.query('legacy_outbox_disposition');
      final first = await inspectRecoveryFrozenSnapshot(store.db);
      expect(first.disposition, RecoveryFrozenDisposition.remoteUnknown);
      final payloads = await readRecoveryFrozenSigningPayloads(
        store.db,
        first,
      ).toList();
      expect(payloads.single.requestDigest, signed.digest);
      expect(payloads.single.signature, signed.body['signature']);
      expect(signCalls, 1);
      expect(await store.db.query('legacy_outbox_handoff'), h);
      expect(await store.db.query('legacy_outbox_handoff_items'), index);
      expect(await store.db.query('legacy_outbox_disposition'), d);
      final api = fixture.Api();
      final ack = await api.post(
        '/community-ingest-v3',
        signed.body,
        compressed: true,
      );
      await state.write('ack:$id', ack);
      expect(await legacy.process(physical), 'closed_stored');
      expect(await count('legacy_outbox_history'), greaterThan(0));
      final history = await store.db.query('legacy_outbox_history'),
          before = await File(store.path).readAsBytes();
      final completed = await inspectRecoveryFrozenSnapshot(store.db);
      expect(completed.disposition, RecoveryFrozenDisposition.coherent);
      expect(await store.db.query('legacy_outbox_history'), history);
      expect(await File(store.path).readAsBytes(), before);
      expect(signCalls, 1);
      expect(
        api.sent.length,
        1,
        reason: 'setup only, readonly hook does zero HTTP',
      );
      final actual = (await store.db.query('legacy_outbox_handoff')).single;
      final corrupt = (jsonDecode(actual['value'] as String) as Map)
          .cast<String, Object?>();
      corrupt['proof'] = {
        ...(corrupt['proof'] as Map),
        'journal_revision': 999,
      };
      final bad = jsonEncode(corrupt);
      await store.db.update(
        'legacy_outbox_handoff',
        {'value': bad},
        where: 'origin=?',
        whereArgs: [actual['origin']],
      );
      expect(
        (await inspectRecoveryFrozenSnapshot(store.db)).disposition,
        RecoveryFrozenDisposition.invalid,
      );
      expect(
        (await store.db.query('legacy_outbox_handoff')).single['value'],
        bad,
      );
    },
  );

  test(
    'readonly snapshot supports actual reserved H without inventing an event or signature',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      witness = true;
      await reopen();
      final physical = await seed(1);
      expect(await legacy.reserve(physical), 'transferred');
      final before = await state.entries(''),
          q = await store.db.query('v3_source_queue');
      final snapshot = await inspectRecoveryFrozenSnapshot(store.db);
      expect(
        snapshot.disposition,
        RecoveryFrozenDisposition.coherent,
        reason: snapshot.issues.map((e) => e.code).join(','),
      );
      expect(snapshot.frozenRequestCount, 0);
      expect(
        await readRecoveryFrozenSigningPayloads(store.db, snapshot).toList(),
        isEmpty,
      );
      expect(await state.entries(''), before);
      expect(await store.db.query('v3_source_queue'), q);
    },
  );
  test(
    'readonly historical H uses its original observation after live alias and head advance',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final physical = await seed(1);
      const oldId = '11111111-1111-4111-8111-111111111112',
          newId = '11111111-1111-4111-8111-111111111113';
      final old = await target(1, oldId);
      final body = await signV3Batch(
        v3Envelope(
          session: fixture.issued(overrides: binding),
          events: [old],
          sequence: 1,
          runId: 'old-run',
          version: '2.7.5',
          trigger: 'realtime',
        ),
        (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      );
      await state.write('batch:$oldId', body.body);
      expect(await legacy.process(physical), 'transferred');
      await state.write('superseded:$oldId', body.body);
      await state.remove('batch:$oldId');
      final fresh = await target(1, newId, revision: 2);
      final next = await signV3Batch(
        v3Envelope(
          session: fixture.issued(overrides: binding),
          events: [fresh],
          sequence: 2,
          runId: 'new-run',
          version: '2.7.5',
          trigger: 'realtime',
        ),
        (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      );
      await state.write('batch:$newId', next.body);
      final alias = 'intent_item:${v3Hash(scope.queueScope)}:item-$oldId';
      await state.write(alias, {
        ...(await state.read(alias))!,
        'event_id': newId,
      });
      await state.write('head:source1', {'revision': 2, 'event': fresh});
      final h = await store.db.query('legacy_outbox_handoff'),
          oldBytes = await state.read('superseded:$oldId');
      final snapshot = await inspectRecoveryFrozenSnapshot(store.db);
      expect(snapshot.disposition, RecoveryFrozenDisposition.remoteUnknown);
      expect(
        (await readRecoveryFrozenSigningPayloads(
          store.db,
          snapshot,
        ).toList()).length,
        2,
      );
      expect(await store.db.query('legacy_outbox_handoff'), h);
      expect(await state.read('superseded:$oldId'), oldBytes);
      expect((await state.read(alias))!['event_id'], newId);
    },
  );

  test(
    'readonly snapshot supports real resolution projection without consuming it again',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final physical = await seed(1);
      const oldId = '11111111-1111-4111-8111-111111111114',
          newId = '11111111-1111-4111-8111-111111111115';
      final old = await target(1, oldId, inactive: true);
      final first = await signV3Batch(
        v3Envelope(
          session: fixture.issued(overrides: binding),
          events: [old],
          sequence: 1,
          runId: 'old',
          version: '2.7.5',
          trigger: 'realtime',
        ),
        (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      );
      await state.write('qbatch:$oldId', first.body);
      expect(await legacy.process(physical), 'sealed');
      final before = (await legacy.disposition(physical))!,
          h = (await legacy.handoff(store.db, before['origin'] as String))!;
      final fresh = await target(1, newId, revision: 11);
      final second = await signV3Batch(
        v3Envelope(
          session: fixture.issued(overrides: binding),
          events: [fresh],
          sequence: 2,
          runId: 'new',
          version: '2.7.5',
          trigger: 'realtime',
        ),
        (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      );
      await state.write('batch:$newId', second.body);
      await repairQuarantined(state, oldId);
      expect(
        await legacy.consumeResolution(physical, {
          'id': 'original-resolution',
          'seq': 1,
          'policy_version': 1,
          'origin': before['origin'],
          'legacy_id': before['id'],
          'base_version': before['version'],
          'handoff_version': h['version'],
          'generation': h['generation'],
          'old_event': oldId,
          'new_event': newId,
          'repair_ref': 'repair:$oldId',
        }),
        true,
      );
      final resolutions = await store.db.query('legacy_outbox_resolution'),
          beforeH = await store.db.query('legacy_outbox_handoff');
      expect(
        (await inspectRecoveryFrozenSnapshot(store.db)).disposition,
        RecoveryFrozenDisposition.remoteUnknown,
      );
      expect(await store.db.query('legacy_outbox_resolution'), resolutions);
      expect(await store.db.query('legacy_outbox_handoff'), beforeH);
    },
  );
  test(
    'readonly actual deferred scan hole is positive history and inspection never retries or advances it',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      await seed(1, source: '가' * 6000);
      await seed(2, missing: true);
      await legacy.scan();
      final holes = await store.db.query('legacy_outbox_deferred_scan'),
          scan = await store.db.query('legacy_outbox_scan');
      expect(holes, hasLength(1));
      expect(
        (await inspectRecoveryFrozenSnapshot(store.db)).disposition,
        RecoveryFrozenDisposition.coherent,
      );
      expect(await store.db.query('legacy_outbox_deferred_scan'), holes);
      expect(await store.db.query('legacy_outbox_scan'), scan);
    },
  );

  test(
    'legacy_handoff_has_one_transmission_owner: two initial callers',
    () async {
      final row = await seed(1);
      await target(1, 'E1');
      expect(await Future.wait([legacy.process(row), legacy.process(row)]), [
        'transferred',
        'transferred',
      ]);
      expect(await count('legacy_outbox_handoff'), 1);
      expect(await count('v3_source_queue'), 1);
      expect((await state.entries('observation:')).length, 1);
      expect(await state.read('rev:source1'), isNull);
    },
  );

  test(
    'legacy_ack_does_not_imply_coverage: exact ACK closes but no certificate',
    () async {
      final row = await seed(1);
      await target(1, 'E1', ack: true);
      expect(await legacy.process(row), 'closed_stored');
      await reopen();
      expect(await legacy.process(row), 'closed_stored');
      expect(
        (await LegacyOutbox.summary(store.db, scope.stateScope)).closedStored,
        1,
      );
      expect(await state.entries('certificate:'), isEmpty);
      expect(await state.entries('receipt_due:'), isEmpty);
    },
  );

  test('legacy receipt-less superseded ACK cannot certify stored data', () async {
    final stored = await seed(1);
    await target(1, 'stored', ack: true);
    expect(await legacy.process(stored), 'closed_stored');
    final prior = await legacy.disposition(stored);

    final pending = await seed(2);
    await target(2, 'older', ack: true);
    final ack = (await state.read('ack:older'))!;
    (ack['results'] as List).single
      ..['status'] = 'superseded'
      ..['attested'] = false
      ..['receipt_id'] = null
      ..['parse_status'] = 'not_applicable';
    await state.write('ack:older', ack);
    expect(await legacy.process(pending), isNot('closed_stored'));
    expect(await state.entries('receipt:'), isEmpty);
    await reopen();
    expect(await legacy.disposition(stored), prior);
    expect((await LegacyOutbox.summary(store.db, scope.stateScope)).closedStored, 1);
  });

  test(
    'legacy_crosswalk_binds_exact_observation: reject changed journal revision',
    () async {
      final row = await seed(1);
      await target(1, 'E1');
      final obs = (await state.read('observation:E1'))!;
      await state.write('observation:E1', {...obs, 'journal_revision': 99});
      expect(await legacy.process(row), 'sealed');
      expect(await count('legacy_outbox_handoff'), 0);
    },
  );

  test(
    'legacy_seal_survives_late_response_and_reopen: initial quarantine, resolution, E2 ACK',
    () async {
      final row = await seed(1);
      await target(1, 'E1', inactive: true);
      expect(await legacy.process(row), 'sealed');
      final sealed = (await legacy.disposition(row))!;
      final h = (await legacy.handoff(store.db, sealed['origin'] as String))!;
      expect(h['stage'], 'sealed_history');
      expect(await count('legacy_outbox_handoff'), 1);
      await target(1, 'E2', revision: 11);
      await state.write('repair:E1', {'requested': true});
      final resolution = <String, Object?>{
        'id': 'resolution1',
        'seq': 1,
        'policy_version': 1,
        'origin': sealed['origin'],
        'legacy_id': sealed['id'],
        'base_version': sealed['version'],
        'handoff_version': h['version'],
        'generation': h['generation'],
        'old_event': 'E1',
        'new_event': 'E2',
        'repair_ref': 'repair:E1',
      };
      expect(await legacy.process(row), 'sealed'); // request alone does nothing
      expect(
        await legacy.consumeResolution(row, {
          ...resolution,
          'new_event': 'wrong',
        }),
        false,
      );
      expect(await legacy.consumeResolution(row, resolution), true);
      await reopen();
      expect(await legacy.process(row), 'transferred');
      final body = (await state.read('batch:E2'))!;
      final api = fixture.Api();
      final ack = await api.post(
        '/community-ingest-v3',
        body,
        compressed: true,
      );
      await state.write('ack:E2', ack);
      expect(await legacy.process(row), 'closed_stored');
      final closed = (await legacy.disposition(row))!;
      expect(closed['event_id'], 'E2');
      expect(
        await legacy.consumeResolution(row, resolution),
        true,
      ); // duplicate, no mutation
      expect(
        await legacy.consumeResolution(row, {
          ...resolution,
          'id': 'old-replay',
        }),
        false,
      );
      expect(await legacy.disposition(row), closed);
      expect(await state.read('quarantined:E1'), isNotNull);
      expect(await count('legacy_outbox_handoff'), 1);
    },
  );

  test(
    'legacy_checkpoint_replays_without_duplicate_delivery: R12, reopen, producer event once',
    () async {
      witness = true;
      await reopen();
      final row = await seed(1);
      expect(await legacy.reserve(row), 'transferred');
      final first = (await legacy.disposition(row))!;
      final h = (await legacy.handoff(store.db, first['origin'] as String))!;
      expect(h['stage'], 'reserved');
      await reopen();
      expect(await legacy.process(row), 'transferred');
      expect(
        (await legacy.handoff(store.db, first['origin'] as String))!['id'],
        h['id'],
      );
      final q = (await store.db.query('v3_source_queue')).single;
      final observation = V3QueueObservation(
        scope: scope.queueScope,
        itemId: q['item_id'] as String,
        identity: q['identity'] as String,
        sourceId: 'source1',
        state: 'ready',
      );
      final api = fixture.Api();
      final upload = V3Upload(
        legacyCurrent: (_) async => current,
        state: state,
        api: api,
        runId: () async => '11111111-1111-4111-8111-111111111111',
        current: () async => true,
        session: () async => fixture.issued(
          overrides: {'account_id': owner, 'dataset_key': dataset, ...binding},
        ),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        journalEvidence: (_) async => {
          'journal_event_id': 'journal1',
          'journal_revision': 1,
          'raw_sha256': (snapshots['source1']!['raw'] as Map)['sha256'],
          'supplement_sha256': snapshots['source1']!['supplement_sha256'],
        },
      );
      final denied = V3Upload(
        state: state,
        api: api,
        runId: upload.runId,
        current: upload.current,
        session: upload.session,
        sequence: upload.sequence,
        sign: upload.sign,
        journalEvidence: upload.journalEvidence,
      );
      await expectLater(
        denied.run(
          inputs: [snapshots['source1']!],
          observations: [observation],
          binding: binding,
          version: 'test',
          trigger: 'realtime',
          datasetKey: dataset,
          accountId: owner,
        ),
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'code',
            'legacy_auth_fence_unavailable',
          ),
        ),
      );
      expect(await state.read('head:source1'), isNull);
      expect(await state.read('rev:source1'), isNull);
      expect(api.sent, isEmpty);
      await state.remove('retry');
      await upload.run(
        inputs: [snapshots['source1']!],
        observations: [observation],
        binding: binding,
        version: 'test',
        trigger: 'realtime',
        datasetKey: dataset,
        accountId: owner,
      );
      final bound = (await legacy.handoff(
        store.db,
        first['origin'] as String,
      ))!;
      expect(bound['stage'], 'event_bound');
      expect(bound['event_id'], isNotNull);
      expect(await count('v3_source_queue'), 1);
      expect((await state.entries('observation:')).length, 1);
      expect(api.sent.length, 1);
      await reopen();
      expect(await legacy.process(row), 'closed_stored');
      final replay = V3Upload(
        state: state,
        api: api,
        legacyCurrent: (_) async => current,
        runId: upload.runId,
        current: upload.current,
        session: upload.session,
        sequence: upload.sequence,
        sign: upload.sign,
        journalEvidence: upload.journalEvidence,
      );
      await replay.run(
        inputs: [snapshots['source1']!],
        observations: [observation],
        binding: binding,
        version: 'test',
        trigger: 'realtime',
        datasetKey: dataset,
        accountId: owner,
      );
      expect(api.sent.length, 1);
      expect((await state.entries('observation:')).length, 1);
    },
  );

  test('legacy_storage_and_fence_failures_never_commit_success', () async {
    final row = await seed(1);
    await target(1, 'E1');
    current = false;
    await expectLater(legacy.process(row), throwsA(isA<V3Failure>()));
    expect(await count('legacy_outbox_handoff'), 0);
    expect(await count('legacy_outbox_disposition'), 0);
    current = true;
    await store.db.execute(
      "CREATE TRIGGER reject_disposition BEFORE INSERT ON legacy_outbox_disposition BEGIN SELECT RAISE(ABORT,'synthetic full'); END",
    );
    await expectLater(legacy.process(row), throwsA(isA<V3StorageWait>()));
    await reopen();
    expect(await count('legacy_outbox_handoff'), 0);
    expect(await count('legacy_outbox_disposition'), 0);
  });

  test(
    'legacy_metadata_uses_utf8_16kib_storage_wait: hole permits later page, minimal failure stops',
    () async {
      final oversize = await seed(1, source: '가' * 6000);
      await expectLater(
        legacy.reserve(oversize),
        throwsA(isA<V3StorageWait>()),
      );
      for (var n = 2; n <= 44; n++) {
        await seed(n, missing: true);
      }
      expect(await legacy.scan(), 20);
      expect(await count('legacy_outbox_deferred_scan'), 1);
      expect(await count('legacy_outbox_disposition'), 19);
      await reopen();
      expect(await legacy.scan(), 20);
      expect(await legacy.scan(), 4);
      expect(await count('legacy_outbox_disposition'), 43);
      expect(await legacy.disposition(1), isNull);
      final hole = (await store.db.query('legacy_outbox_deferred_scan')).single;
      expect(
        utf8.encode(hole['value'] as String).length,
        lessThanOrEqualTo(1024),
      );
      await legacy.beginSweep();
      await store.db.delete('legacy_outbox_deferred_scan');
      await store.db.execute(
        "CREATE TRIGGER reject_hole BEFORE INSERT ON legacy_outbox_deferred_scan BEGIN SELECT RAISE(ABORT,'synthetic full'); END",
      );
      await expectLater(legacy.scan(), throwsA(isA<V3StorageWait>()));
      expect((await store.db.query('legacy_outbox_scan')).single['cursor'], 0);
    },
  );
  test('legacy_metadata_exact_utf8_boundary_preserves_original_rows', () async {
    final baseline = await seed(1, source: 'a' * 1000, missing: true);
    await legacy.process(baseline);
    final bytes = utf8
        .encode(jsonEncode(await legacy.disposition(baseline)))
        .length;
    final length = 16384 - (bytes - 1000);
    final exact = await seed(
      2,
      source: '한${'b' * (length - 3)}',
      missing: true,
    );
    expect(await legacy.process(exact), 'sealed');
    expect(
      utf8.encode(jsonEncode(await legacy.disposition(exact))).length,
      16384,
    );
    final over = await seed(3, source: '한${'c' * (length - 2)}', missing: true);
    await expectLater(legacy.process(over), throwsA(isA<V3StorageWait>()));
    expect(await legacy.disposition(over), isNull);
  });

  test(
    'legacy_raw_evidence_levels_are_distinct: tampered raw and compact no target',
    () async {
      final row = await seed(1);
      final input = snapshots['source1']!;
      await store.db.update(
        'source_journal',
        {
          'raw_event_json': jsonEncode({
            ...input,
            'raw': {...(input['raw'] as Map), 'body': 'changed'},
          }),
        },
        where: 'event_id=?',
        whereArgs: ['journal1'],
      );
      expect(await legacy.process(row), 'sealed');
      final compact = await seed(2);
      await store.db.update(
        'source_journal',
        {
          'raw_event_json': jsonEncode({
            'compact': true,
            'raw': {'sha256': (snapshots['source2']!['raw'] as Map)['sha256']},
            'supplement_sha256': snapshots['source2']!['supplement_sha256'],
          }),
        },
        where: 'event_id=?',
        whereArgs: ['journal2'],
      );
      expect(await legacy.process(compact), 'sealed');
      expect(await count('v3_source_queue'), 0);
    },
  );

  test(
    'legacy_atomic_transition_crash_matrix: first bind and first seal roll back at each write',
    () async {
      final row = await seed(1);
      await target(1, 'E1');
      for (final table in [
        'legacy_outbox_handoff',
        'legacy_outbox_disposition',
      ]) {
        await store.db.execute(
          "CREATE TRIGGER crash_transition BEFORE INSERT ON $table BEGIN SELECT RAISE(ABORT,'synthetic crash'); END",
        );
        await expectLater(legacy.process(row), throwsA(isA<V3StorageWait>()));
        await reopen();
        expect(await count('legacy_outbox_handoff'), 0);
        expect(await count('legacy_outbox_disposition'), 0);
        await store.db.execute('DROP TRIGGER crash_transition');
      }
      await state.write('quarantined:E1', {'reason': 'test'});
      await store.db.execute(
        "CREATE TRIGGER crash_transition BEFORE INSERT ON legacy_outbox_disposition BEGIN SELECT RAISE(ABORT,'synthetic crash'); END",
      );
      await expectLater(legacy.process(row), throwsA(isA<V3StorageWait>()));
      await reopen();
      expect(await count('legacy_outbox_handoff'), 0);
      expect(await state.read('quarantined:E1'), isNotNull);
    },
  );

  test(
    'legacy_normal_queue_before_event_is_adopted_by_same_reservation',
    () async {
      witness = true;
      await reopen();
      final row = await seed(1);
      // Normal discovery has made Q but not an event. Use its real queue layout.
      await store.db.insert('v3_source_queue', {
        'scope': scope.queueScope,
        'item_id': 'normal-first',
        'source_id': 'source1',
        'source_state': 'ready',
        'identity': v3SourceIdentity(
          sourceId: 'source1',
          state: 'ready',
          rawSha256: (snapshots['source1']!['raw'] as Map)['sha256'],
          supplementSha256: snapshots['source1']!['supplement_sha256'],
        ),
      });
      expect(await legacy.reserve(row), 'transferred');
      await reopen();
      expect(await legacy.process(row), 'transferred');
      expect(await count('v3_source_queue'), 1);
      final disposition = (await legacy.disposition(row))!;
      expect(
        (await legacy.handoff(
          store.db,
          disposition['origin'] as String,
        ))!['item_id'],
        'normal-first',
      );
      expect(await state.entries('observation:'), isEmpty);
    },
  );

  test(
    'legacy_scan_completion_is_not_delivery_completion: 20000 rows with persistent oversize hole',
    () async {
      await seed(1, source: '가' * 6000);
      await seed(2, missing: true);
      final template = (await store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: ['journal2'],
      )).single;
      for (var start = 3; start <= 20000; start += 500) {
        final batch = store.db.batch();
        for (var n = start; n < start + 500 && n <= 20000; n++) {
          batch.insert('source_journal', {
            ...template,
            'event_id': 'journal$n',
            'source_report_id': 'source$n',
            'source_revision': n,
          });
          batch.insert('outbox', {
            'event_id': 'journal$n',
            'state': 'pending',
            'enqueued_trigger': 'test',
            'enqueued_at': '2026-11-02T00:00:00Z',
          });
        }
        await batch.commit(noResult: true);
      }
      var seen = 0;
      while (seen < 20000) {
        seen += await legacy.scan();
        if (seen == 20 || seen == 10000) {
          await reopen();
        }
      }
      expect(await count('legacy_outbox_disposition'), 19999);
      expect(await count('legacy_outbox_deferred_scan'), 1);
      expect(await legacy.disposition(1), isNull);
      final summary = await LegacyOutbox.summary(store.db, scope.stateScope);
      expect(summary.closedStored, 0);
      expect(summary.transferred, 0);
      expect(summary.waiting, 1);
      expect(
        (await store.db.query('legacy_outbox_scan')).single['complete'],
        1,
      );
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
  test('legacy_non_delivery_preserves_policy_and_tombstone', () async {
    witness = true;
    await reopen();
    final row = await seed(1);
    await store.db.update(
      'source_journal',
      {'blocked_reason': 'deleted_by_user'},
      where: 'event_id=?',
      whereArgs: ['journal1'],
    );
    expect(await legacy.reserve(row), 'waiting');
    expect(await count('v3_source_queue'), 0);
    expect(await count('legacy_outbox_handoff'), 0);
    expect(
      (await store.db.query('source_journal')).single['blocked_reason'],
      'deleted_by_user',
    );
    expect(
      (await LegacyOutbox.summary(store.db, scope.stateScope)).closedUnsent,
      0,
    );
  });
  test(
    'legacy_retry_is_idempotent_and_policy_state_is_not_origin_identity',
    () async {
      final row = await seed(1);
      await target(1, 'E1');
      await legacy.process(row);
      await legacy.process(row);
      final history = await count('legacy_outbox_history');
      final before = (await legacy.disposition(row))!;
      for (var n = 0; n < 5; n++) {
        await legacy.process(row);
      }
      expect(await count('legacy_outbox_history'), history);
      expect((await legacy.disposition(row))!['version'], before['version']);
      await store.db.update(
        'source_journal',
        {'blocked_reason': 'consent_revoked'},
        where: 'event_id=?',
        whereArgs: ['journal1'],
      );
      expect(await legacy.process(row), 'waiting');
      expect((await legacy.disposition(row))!['reason'], 'policy_wait');
      expect(await count('v3_source_queue'), 1);
    },
  );
  test(
    'legacy_dead_letter_schema_invalid_is_retried_but_other_dead_letters_wait',
    () async {
      // 2.6.4 가 신고번호 형식 거절(422 schema_invalid)로 영구 제외한 행은 이관 대상이다. 다른 사유는 보류를 유지한다.
      final blocked = await seed(1);
      await target(1, 'E1');
      await store.db.update(
        'outbox',
        {'state': 'dead_letter', 'last_error_code': 'event_conflict'},
        where: 'event_id=?',
        whereArgs: ['journal1'],
      );
      expect(await legacy.process(blocked), 'waiting');
      expect((await legacy.disposition(blocked))!['reason'], 'policy_wait');
      expect(await count('v3_source_queue'), 1);
      await store.db.update(
        'outbox',
        {'state': 'dead_letter', 'last_error_code': 'schema_invalid'},
        where: 'event_id=?',
        whereArgs: ['journal1'],
      );
      expect(await legacy.process(blocked), isNot('waiting'));
      expect(
        (await legacy.disposition(blocked))!['reason'],
        isNot('policy_wait'),
      );
    },
  );
  test(
    'legacy_new_observation_never_settles_old_row: same bytes at a later journal revision',
    () async {
      witness = true;
      await reopen();
      final old = await seed(1);
      final newer = await seed(2, source: 'source1');
      expect(await legacy.reserve(old), 'waiting');
      expect(await count('v3_source_queue'), 0);
      expect(await legacy.reserve(newer), 'transferred');
      expect(await count('v3_source_queue'), 1);
      expect(await legacy.disposition(old), isNull);
    },
  );
  test(
    'legacy_pruned_queue_uses_immutable_producer_handoff_without_reissue',
    () async {
      final row = await seed(1);
      await target(1, 'E1', ack: true);
      final link = (await state.read(
        'intent_item:${v3Hash(scope.queueScope)}:item-E1',
      ))!;
      await state.write('handoff:E1:${v3Hash(scope.queueScope)}:item-E1', {
        ...link,
        'kind': 'delivered',
        'reference': 'ack:E1',
      });
      await store.db.delete('v3_source_queue');
      expect(await legacy.process(row), 'closed_stored');
      await reopen();
      expect(await legacy.process(row), 'closed_stored');
      expect(await count('v3_source_queue'), 0);
      expect((await state.entries('observation:')).keys, ['observation:E1']);
    },
  );
  test('legacy_wait_index_revisits_exact_ack_before_scan_completion', () async {
    final row = await seed(1);
    await target(1, 'E1');
    for (var n = 2; n <= 60; n++) {
      await seed(n, missing: true);
    }
    expect(await legacy.scan(), 20);
    final api = fixture.Api();
    await state.write(
      'ack:E1',
      await api.post(
        '/community-ingest-v3',
        (await state.read('batch:E1'))!,
        compressed: true,
      ),
    );
    await store.db.update(
      'legacy_outbox_disposition',
      {'retry_ms': 0},
      where: 'physical_id=?',
      whereArgs: [row],
    );
    expect(await legacy.scan(), 20);
    expect((await legacy.disposition(row))!['decision'], 'closed_stored');
    expect((await store.db.query('legacy_outbox_scan')).single['complete'], 0);
  });
  V3Upload fixedProducer(fixture.Api api) => V3Upload(
    state: state,
    api: api,
    legacyCurrent: (_) async => current,
    current: () async => true,
    runId: () async => '11111111-1111-4111-8111-111111111111',
    session: () async => fixture.issued(
      overrides: {'account_id': owner, 'dataset_key': dataset, ...binding},
    ),
    sequence: (_) async => 1,
    sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    journalEvidence: (input) async {
      final rows = await store.db.query(
        'source_journal',
        where: 'source_report_id=?',
        whereArgs: [input['source_report_id']],
        orderBy: 'source_revision DESC',
        limit: 1,
      );
      return rows.isEmpty
          ? null
          : {
              'journal_event_id': rows.single['event_id'],
              'journal_revision': rows.single['source_revision'],
              'raw_sha256': (input['raw'] as Map)['sha256'],
              'supplement_sha256': input['supplement_sha256'],
            };
    },
  );
  Future<List<V3QueueObservation>> queuedObservations() async => [
    for (final q in await store.db.query('v3_source_queue'))
      V3QueueObservation(
        scope: scope.queueScope,
        itemId: q['item_id'] as String,
        identity: q['identity'] as String,
        sourceId: q['source_id'] as String,
        state: 'ready',
      ),
  ];
  Future<void> normalQueue(String source, String item) => store.db
      .insert('v3_source_queue', {
        'scope': scope.queueScope,
        'item_id': item,
        'source_id': source,
        'source_state': 'ready',
        'identity': v3SourceIdentity(
          sourceId: source,
          state: 'ready',
          rawSha256: (snapshots[source]!['raw'] as Map)['sha256'],
          supplementSha256: snapshots[source]!['supplement_sha256'],
        ),
      })
      .then((_) {});

  test('review_p2_sealed_reservation_does_not_stop_healthy_source', () async {
    witness = true;
    await reopen();
    final row = await seed(1);
    expect(await legacy.reserve(row), 'transferred');
    final journal = (await store.db.query(
      'source_journal',
      where: 'event_id=?',
      whereArgs: ['journal1'],
    )).single;
    await store.db.update(
      'source_journal',
      {'raw_event_json': '${journal['raw_event_json']} '},
      where: 'event_id=?',
      whereArgs: ['journal1'],
    );
    expect(await legacy.process(row), 'sealed');
    final sealed = (await legacy.disposition(row))!;
    expect(
      (await legacy.handoff(store.db, sealed['origin'] as String))!['stage'],
      'reserved',
    );
    await seed(2);
    await normalQueue('source2', 'normal-healthy');
    final observations = await queuedObservations();
    final api = fixture.Api();
    final result = await fixedProducer(api).run(
      inputs: [snapshots['source1']!, snapshots['source2']!],
      observations: observations,
      binding: binding,
      version: 'test',
      trigger: 'realtime',
      datasetKey: dataset,
      accountId: owner,
    );
    expect(api.sent.length, 2);
    expect(
      api.sent.map(
        (body) => ((body['events'] as List).single as Map)['source_report_id'],
      ),
      unorderedEquals(['source1', 'source2']),
    );
    expect(await state.read('head:source2'), isNotNull);
    expect(await legacy.disposition(row), sealed);
    expect(
      (await legacy.handoff(store.db, sealed['origin'] as String))!['stage'],
      'event_bound',
    );
    expect(result.settlements.length, 2);
    await reopen();
    await fixedProducer(api).run(
      inputs: [snapshots['source1']!, snapshots['source2']!],
      observations: observations,
      binding: binding,
      version: 'test',
      trigger: 'realtime',
      datasetKey: dataset,
      accountId: owner,
    );
    expect(api.sent.length, 2);
    expect(await legacy.process(row), 'sealed');
    expect(await legacy.disposition(row), sealed);
  });

  test('review_p3_same_event_resolution_is_rejected', () async {
    final row = await seed(1);
    await target(1, 'E1', inactive: true);
    expect(await legacy.process(row), 'sealed');
    final sealed = (await legacy.disposition(row))!;
    final h = (await legacy.handoff(store.db, sealed['origin'] as String))!;
    await state.remove('quarantined:E1');
    await state.write('batch:E1', (await state.read('qbatch:E1'))!);
    await state.remove('qbatch:E1');
    await state.write('repair:E1', {'requested': true});
    final resolution = <String, Object?>{
      'id': 'same-event',
      'seq': 1,
      'policy_version': 1,
      'origin': sealed['origin'],
      'legacy_id': sealed['id'],
      'base_version': sealed['version'],
      'handoff_version': h['version'],
      'generation': h['generation'],
      'old_event': 'E1',
      'new_event': 'E1',
      'repair_ref': 'repair:E1',
    };
    expect(await legacy.consumeResolution(row, resolution), false);
    expect(await legacy.handoff(store.db, sealed['origin'] as String), h);
    expect(await legacy.disposition(row), sealed);
    expect(await count('legacy_outbox_resolution'), 0);
  });
  for (final decision in [
    'sealed',
    'waiting',
    'closed_stored',
    'closed_unsent',
    'unknown_future',
  ]) {
    test('review_same_type_reserved_H_with_legacy_$decision', () async {
      witness = true;
      await reopen();
      final row = await seed(1);
      await legacy.reserve(row);
      final before = (await legacy.disposition(row))!;
      final changed = {...before, 'decision': decision};
      await store.db.update(
        'legacy_outbox_disposition',
        {'decision': decision, 'value': jsonEncode(changed)},
        where: 'physical_id=?',
        whereArgs: [row],
      );
      await seed(2);
      await normalQueue('source2', 'healthy');
      final api = fixture.Api();
      await fixedProducer(api).run(
        inputs: [snapshots['source1']!, snapshots['source2']!],
        observations: await queuedObservations(),
        binding: binding,
        version: 'test',
        trigger: 'realtime',
        datasetKey: dataset,
        accountId: owner,
      );
      expect(api.sent.length, 2);
      expect(await legacy.disposition(row), changed);
      expect(
        (await legacy.handoff(store.db, before['origin'] as String))!['stage'],
        'event_bound',
      );
    });
  }

  for (final wasSealed in [false, true]) {
    test(
      'review_same_type_changed_proof_releases_v3_Q_sealed=$wasSealed',
      () async {
        witness = true;
        await reopen();
        final row = await seed(1);
        await legacy.reserve(row);
        final different = fixture.input('source1', 21);
        await store.db.update(
          'source_journal',
          {'raw_event_json': jsonEncode(different)},
          where: 'event_id=?',
          whereArgs: ['journal1'],
        );
        if (wasSealed) expect(await legacy.process(row), 'sealed');
        final before = (await legacy.disposition(row))!;
        await seed(2);
        await normalQueue('source2', 'healthy');
        final api = fixture.Api();
        final original = fixedProducer(api);
        final strict = V3Upload(
          state: state,
          api: api,
          legacyCurrent: original.legacyCurrent,
          current: original.current,
          runId: original.runId,
          session: original.session,
          sequence: original.sequence,
          sign: original.sign,
          journalEvidence: (input) => v3JournalEvidence(
            store.db,
            local: scope.local,
            dataset: dataset,
            binding: binding,
            contributor: 'fp',
            input: input,
          ),
        );
        await strict.run(
          inputs: [snapshots['source1']!, snapshots['source2']!],
          observations: await queuedObservations(),
          binding: binding,
          version: 'test',
          trigger: 'realtime',
          datasetKey: dataset,
          accountId: owner,
        );
        expect(api.sent.length, 2);
        final after = (await legacy.disposition(row))!;
        expect(after['decision'], 'sealed');
        if (wasSealed) expect(after, before);
        final h = (await legacy.handoff(store.db, before['origin'] as String))!;
        expect(h['stage'], 'sealed_history');
        expect(h['event_id'], isNull);
      },
    );
  }

  test('review_same_type_orphan_reservation_does_not_block_normal_Q', () async {
    witness = true;
    await reopen();
    final row = await seed(1);
    await legacy.reserve(row);
    await store.db.delete('legacy_outbox_disposition');
    final api = fixture.Api();
    await fixedProducer(api).run(
      inputs: [snapshots['source1']!],
      observations: await queuedObservations(),
      binding: binding,
      version: 'test',
      trigger: 'realtime',
      datasetKey: dataset,
      accountId: owner,
    );
    expect(api.sent.length, 1);
    expect(await count('legacy_outbox_disposition'), 0);
  });

  test('review_storage_failure_still_rolls_back_H_index_and_event', () async {
    witness = true;
    await reopen();
    final row = await seed(1);
    await legacy.reserve(row);
    final before = (await legacy.disposition(row))!;
    await store.db.execute(
      "CREATE TRIGGER fail_index BEFORE INSERT ON legacy_outbox_handoff_items BEGIN SELECT RAISE(ABORT,'synthetic I/O'); END",
    );
    final api = fixture.Api();
    await expectLater(
      fixedProducer(api).run(
        inputs: [snapshots['source1']!],
        observations: await queuedObservations(),
        binding: binding,
        version: 'test',
        trigger: 'realtime',
        datasetKey: dataset,
        accountId: owner,
      ),
      throwsA(isA<V3StorageWait>()),
    );
    await reopen();
    expect(api.sent, isEmpty);
    expect(await state.read('head:source1'), isNull);
    expect(
      (await legacy.handoff(store.db, before['origin'] as String))!['stage'],
      'reserved',
    );
    expect(
      (await store.db.query('legacy_outbox_handoff_items')).single['stage'],
      'reserved',
    );
  });
}
