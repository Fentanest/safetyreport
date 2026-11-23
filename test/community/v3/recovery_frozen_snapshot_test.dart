import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/community/community_store.dart'
    show communityStoreSchemaVersion;
import 'package:safetyreport/community/v3/canonical.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/recovery_frozen_snapshot.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/settlement.dart';
import 'upload_test.dart' as f;

class _Unreadable extends FlutterSecureStorage {
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => throw StateError('synthetic read failure');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Database db;
  late SqlV3State state;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('frozen-readonly-');
    db = await databaseFactoryFfi.openDatabase('${dir.path}/source.db');
    await db.execute('CREATE TABLE meta(key TEXT PRIMARY KEY,value TEXT)');
    await db.insert('meta', {
      'key': 'schema_version',
      'value': '$communityStoreSchemaVersion',
    });
    await db.insert('meta', {'key': 'work_generation', 'value': '1'});
    state = SqlV3State(db, 'first-scope');
    await state.initialize();
    FlutterSecureStorage.setMockInitialValues({});
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });
  Future<RecoveryFrozenSnapshot> inspect() => inspectRecoveryFrozenSnapshot(db);
  Future<Map<String, Object?>> body() async {
    final signed = await signV3Batch(
      v3Envelope(
        session: f.issued(),
        events: [
          {
            ...f.input(),
            'event_id': '00000000-0000-4000-8000-000000000001',
            'source_revision': 1,
          },
        ],
        sequence: 12,
        runId: 'synthetic-run',
        version: '2.7.6',
        trigger: 'realtime',
      ),
      (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    );
    return signed.body;
  }

  Future<String> seedBody({String scope = 'first-scope'}) async {
    final value = await body();
    final id = ((value['events'] as List).single as Map)['event_id'] as String;
    await SqlV3State(db, scope).write('batch:$id', value);
    return id;
  }

  Future<List<int>> bytes() async {
    await db.rawQuery('PRAGMA wal_checkpoint(FULL)');
    return File('${dir.path}/source.db').readAsBytes();
  }

  test(
    'actual empty inventory, not an approval; SQL bytes/cursor/count and secure bytes do not change',
    () async {
      await db.execute(
        'CREATE TABLE v3_source_cursor(scope TEXT PRIMARY KEY,after_id TEXT,upper_id TEXT,complete INTEGER)',
      );
      await db.insert('meta', {'key': 'next_revision', 'value': '1'});
      final before = await bytes(), rows = await db.query('v3_client_state');
      final s = await inspect();
      expect(s.disposition, RecoveryFrozenDisposition.empty);
      expect(s.frozenRequestCount, 0);
      expect(s.referenceIds, isEmpty);
      expect(
        await recheckRecoveryFrozenSnapshot(db, s),
        RecoveryFrozenRecheck.unchanged,
      );
      expect(await db.query('v3_client_state'), rows);
      expect(await bytes(), before);
      expect(await SecureAttestationPending.storage.readAll(), isEmpty);
    },
  );
  test(
    'ACK-less original in a different scope is remoteUnknown and yields exact production signing bytes, server UUID, counter domain',
    () async {
      final id = await seedBody(scope: 'other-account-scope');
      final raw = await db.query('v3_client_state'), before = await bytes();
      final original = await SqlV3State(
        db,
        'other-account-scope',
      ).read('batch:$id');
      final s = await inspect();
      expect(s.disposition, RecoveryFrozenDisposition.remoteUnknown);
      expect(s.remoteUnknownCount, 1);
      expect(s.frozenRequestCount, 1);
      final payloads = await readRecoveryFrozenSigningPayloads(db, s).toList();
      expect(payloads.length, 1);
      final p = payloads.single;
      expect(
        p.signingBytes,
        signingBytes('POST', '/community-ingest-v3', original!),
      );
      expect(p.signature, original['signature']);
      expect(p.serverKeyId, original['key_id']);
      expect(p.requestDigest, v3HashForRequest(original));
      expect(p.sequenceScopeHash, v3Hash(original['session_id']));
      expect(
        p.sequenceScopeHash,
        isNot(v3Hash({'session_id': original['session_id']})),
      );
      expect(s.scopeSequenceBounds[p.sequenceScopeHash]!.maxSequence, 12);
      expect(await db.query('v3_client_state'), raw);
      expect(await bytes(), before);
    },
  );
  test(
    'private drafts/cursors/next_revision and unreferenced queue append do not change F; included original change does',
    () async {
      final id = await seedBody();
      final s = await inspect();
      await db.insert('meta', {'key': 'next_revision', 'value': '999'});
      await db.execute(
        'CREATE TABLE v3_source_cursor(scope TEXT PRIMARY KEY,after_id TEXT,upper_id TEXT,complete INTEGER)',
      );
      await db.insert('v3_source_cursor', {
        'scope': 'personal',
        'after_id': 'new',
        'upper_id': 'upper',
        'complete': 0,
      });
      await V3SourceQueue(db, 'new', current: (_) async => true).initialize();
      await db.insert('v3_source_queue', {
        'scope': 'new',
        'item_id': 'P',
        'source_id': 'new',
        'identity': 'new',
        'source_state': 'ready',
      });
      await db.execute(
        'CREATE TABLE source_journal(event_id TEXT PRIMARY KEY,ack_status TEXT,receipt_id TEXT,acked_at TEXT)',
      );
      await db.insert('source_journal', {'event_id': 'new-personal-draft'});
      expect(
        await recheckRecoveryFrozenSnapshot(db, s),
        RecoveryFrozenRecheck.unchanged,
      );
      await state.write('batch:$id', {
        ...(await state.read('batch:$id'))!,
        'sequence': 13,
      });
      expect(
        await recheckRecoveryFrozenSnapshot(db, s),
        RecoveryFrozenRecheck.frozenChanged,
      );
      await expectLater(
        readRecoveryFrozenSigningPayloads(db, s).toList(),
        throwsStateError,
      );
    },
  );
  test(
    'original ACK and terminal receipt are coherent and preserved without normal finalize',
    () async {
      final id = await seedBody(),
          original = (await state.read(
            'batch:00000000-0000-4000-8000-000000000001',
          ))!;
      final api = f.Api()..receiptState = 'published';
      final ack = await api.post(
        '/community-ingest-v3',
        original,
        compressed: true,
      );
      await state.write('ack:$id', ack);
      final receipt = await api.post('/receipts', {
        'event_ids': [id],
      });
      await state.write(
        'receipt:$id',
        (receipt['results'] as List).single as Map<String, Object?>,
      );
      final before = await bytes(), sql = await db.query('v3_client_state');
      final s = await inspect();
      expect(s.disposition, RecoveryFrozenDisposition.coherent);
      expect(s.remoteUnknownCount, 0);
      expect(s.frozenRequestCount, 1);
      expect(await bytes(), before);
      expect(await db.query('v3_client_state'), sql);
      expect(await state.read('tracking:$id'), isNull); // no normal finalize
      expect(await state.read('batch:$id'), original); // no normal cleanup
    },
  );
  test(
    'original queue settlement validator reads correlation without acknowledging, pruning or advancing cursor',
    () async {
      final id = await seedBody();
      final event =
          ((await state.read('batch:$id'))!['events'] as List).single as Map;
      final identity = v3Hash({
        'source_report_id': event['source_report_id'],
        'state': 'ready',
        'raw_sha256': (event['raw'] as Map)['sha256'],
        'supplement_sha256': event['supplement_sha256'],
      });
      final q = V3SourceQueue(db, 'original-queue', current: (_) async => true);
      await q.initialize();
      await db.insert('v3_source_queue', {
        'scope': q.scope,
        'item_id': 'original-item',
        'source_id': event['source_report_id'],
        'identity': identity,
        'source_state': 'ready',
        'delivery': 'pending',
        'position': 1,
      });
      final observation = V3QueueObservation(
        scope: q.scope,
        itemId: 'original-item',
        identity: identity,
        sourceId: event['source_report_id'] as String,
        state: 'ready',
      );
      final settlement = V3Settlement(
        observation: observation,
        eventId: id,
        kind: 'delivered',
        reference: 'batch:$id',
      );
      await state.write('intent_item:${v3Hash(q.scope)}:original-item', {
        ...observation.toJson(),
        'event_id': id,
      });
      await state.write(
        'settlement:${v3Hash(q.scope)}:original-item',
        settlement.toJson(),
      );
      final before = await bytes(), queue = await db.query('v3_source_queue');
      expect(
        await inspectV3QueueSettlementReadOnly(
          db: db,
          state: state,
          queueScope: q.scope,
          item: settlement,
        ),
        'ready',
      );
      expect(
        (await inspect()).disposition,
        RecoveryFrozenDisposition.remoteUnknown,
      );
      expect(await db.query('v3_source_queue'), queue);
      expect(await bytes(), before);
      expect((await q.pending()).single['delivery'], 'pending');
    },
  );
  test('authority changes independently invalidate A', () async {
    final s = await inspect();
    await db.update(
      'meta',
      {'value': '2'},
      where: 'key=?',
      whereArgs: ['work_generation'],
    );
    expect(
      await recheckRecoveryFrozenSnapshot(db, s),
      RecoveryFrozenRecheck.authorityChanged,
    );
  });
  test(
    'secure slots preserve other-scope raw bytes; pending is nonempty remoteUnknown and normal loaders never delete it',
    () async {
      final pending = jsonEncode({
        'scope': 'other-scope',
        'value': {
          'request': {'protocol': 3, 'challenge_id': 'synthetic'},
          'nonce': {
            'protocol': 3,
            'challenge_id': 'synthetic',
            'request_hash': 'a' * 43,
            'key_fingerprint': 'b' * 64,
          },
        },
      });
      final session = f.issued();
      final cache = jsonEncode({
        'scope': 'another-old-scope',
        'value': {
          'protocol': 3,
          'purpose': 'upload',
          'session_id': session.sessionId,
          'key_id': session.keyId,
          'account_id': session.scope.fields['account_id'],
          'policy_version': 'test',
          'upload_scope': session.scope.fields,
          'issued_at': '2026-10-28T00:00:00Z',
          'renew_after': '2026-10-28T00:50:00Z',
          'expires_at': '2026-10-28T01:00:00Z',
        },
      });
      final secureRaw = {
        v3PendingStorageKey: pending,
        v3UploadSessionStorageKey: cache,
      };
      FlutterSecureStorage.setMockInitialValues(secureRaw);
      final s = await inspect();
      expect(s.disposition, RecoveryFrozenDisposition.remoteUnknown);
      expect(s.remoteUnknownCount, 1);
      expect(s.frozenRequestCount, 0);
      expect(await SecureAttestationPending.storage.readAll(), secureRaw);
      expect(s.secureReferenceDigests.keys.toSet(), {
        v3PendingStorageKey,
        v3UploadSessionStorageKey,
      });
      expect(
        await SecureAttestationPending.storage.read(key: v3PendingStorageKey),
        pending,
      );
      expect(
        await recheckRecoveryFrozenSnapshot(db, s),
        RecoveryFrozenRecheck.unchanged,
      );
      expect(
        await SecureAttestationPending.storage.read(key: v3PendingStorageKey),
        pending,
      );
      await SecureAttestationPending.storage.delete(key: v3PendingStorageKey);
      expect(
        await recheckRecoveryFrozenSnapshot(db, s),
        RecoveryFrozenRecheck.frozenChanged,
      );
    },
  );
  test(
    'Transaction requires an actual preread set; no secure IO inside the SQL transaction',
    () async {
      await db.transaction((tx) async {
        await expectLater(
          inspectRecoveryFrozenSnapshot(tx),
          throwsArgumentError,
        );
      });
      final secure = await readRecoveryFrozenSecureReadSet();
      await db.transaction((tx) async {
        expect(
          (await inspectRecoveryFrozenSnapshot(
            tx,
            secureReadSet: secure,
          )).disposition,
          RecoveryFrozenDisposition.empty,
        );
      });
    },
  );
  test(
    'unreadable secure storage is unreadable, malformed slot is invalid: neither becomes empty',
    () async {
      final unreadable = await readRecoveryFrozenSecureReadSet(
        storage: _Unreadable(),
      );
      expect(
        (await inspectRecoveryFrozenSnapshot(
          db,
          secureReadSet: unreadable,
        )).disposition,
        RecoveryFrozenDisposition.unreadable,
      );
      for (final raw in ['{', '{"scope":"other","value":false}']) {
        FlutterSecureStorage.setMockInitialValues({
          v3UploadSessionStorageKey: raw,
        });
        expect(
          (await inspect()).disposition,
          RecoveryFrozenDisposition.invalid,
        );
        expect(
          await SecureAttestationPending.storage.read(
            key: v3UploadSessionStorageKey,
          ),
          raw,
        );
      }
    },
  );
  for (final key in [
    'batch:broken',
    'head:broken',
    'ack:broken',
    'receipt:broken',
    'tracking:broken',
    'observation:broken',
    'intent_item:broken',
    'settlement:broken',
    'quarantined:broken',
    'superseded:broken',
    'qack:broken',
  ]) {
    test(
      'standalone $key cannot be mistaken for empty, normal loader cleanup is never run',
      () async {
        await db.insert('v3_client_state', {
          'scope': 'hidden-scope',
          'key': key,
          'value': '{',
        });
        final before = await bytes();
        final s = await inspect();
        expect(s.disposition, RecoveryFrozenDisposition.invalid);
        expect(s.referenceIds, isNotEmpty);
        expect(await bytes(), before);
      },
    );
  }
  test(
    'future protocol is unsupported; corrupted raw outside signing domain is invalid',
    () async {
      final id = await seedBody(),
          original = (await state.read(
            'batch:00000000-0000-4000-8000-000000000001',
          ))!;
      await state.write('batch:$id', {...original, 'protocol': 4});
      expect(
        (await inspect()).disposition,
        RecoveryFrozenDisposition.unsupported,
      );
      final changed = (jsonDecode(jsonEncode(original)) as Map)
          .cast<String, Object?>();
      (((changed['events'] as List).single as Map)['raw'] as Map)['body'] =
          'corrupt';
      expect(
        signingBytes('POST', '/community-ingest-v3', changed),
        signingBytes('POST', '/community-ingest-v3', original),
      );
      await state.write('batch:$id', changed);
      expect((await inspect()).disposition, RecoveryFrozenDisposition.invalid);
    },
  );
  test(
    'yield/native await holds no SQL tx: a personal draft write finishes before next payload is requested',
    () async {
      await seedBody();
      final s = await inspect();
      final stream = StreamIterator(readRecoveryFrozenSigningPayloads(db, s));
      expect(await stream.moveNext(), true);
      // Simulates native verification paused at the yielded original payload. The requirement is that no SQL
      // transaction is open at this point. Check that state directly instead of timing a write (a 2 s budget
      // was exceeded by ordinary fsync latency on a loaded disk): a second connection that may not wait
      // (busy_timeout=0) gets the exclusive lock only if this connection holds no transaction, read or write.
      final probe = sqlite.sqlite3.open(db.path);
      try {
        probe.execute('PRAGMA busy_timeout=0');
        expect(
          () => probe.execute('BEGIN EXCLUSIVE'),
          returnsNormally,
          reason: 'the paused payload stream must not hold an SQL transaction',
        );
        probe.execute('ROLLBACK');
      } finally {
        probe.close();
      }
      await db.insert('meta', {
        'key': 'personal_source_cursor',
        'value': 'while-native-paused',
      });
      expect(
        (await db.query(
          'meta',
          where: 'key=?',
          whereArgs: ['personal_source_cursor'],
        )).single['value'],
        'while-native-paused',
      );
      expect(
        await recheckRecoveryFrozenSnapshot(db, s),
        RecoveryFrozenRecheck.unchanged,
      );
      expect(await stream.moveNext(), false);
      await stream.cancel();
    },
  );
  for (final marker in ['quarantined', 'superseded', 'campaign']) {
    test(
      'retained $marker original signing body is supported without resending or rewriting',
      () async {
        final id = await seedBody();
        var original = (await state.read('batch:$id'))!;
        if (marker == 'campaign') {
          original = {
            ...original,
            'purpose': 'campaign',
            'campaign_generation': 1,
            'manifest_version': 'old',
          };
          await state.write('batch:$id', original);
        } else if (marker == 'superseded') {
          await state.write('superseded:$id', original);
          await state.remove('batch:$id');
        } else {
          await state.write('qbatch:$id', original);
          await state.write('quarantined:$id', {
            'reason': 'historical',
            'payload_ref': 'qbatch:$id',
          });
          await state.remove('batch:$id');
        }
        final before = await bytes(),
            rows = await db.query('v3_client_state'),
            s = await inspect();
        expect(s.disposition, RecoveryFrozenDisposition.remoteUnknown);
        expect(s.referenceIds, isNotEmpty);
        final payloads = await readRecoveryFrozenSigningPayloads(
          db,
          s,
        ).toList();
        expect(payloads, isNotEmpty);
        for (final payload in payloads) {
          expect(
            payload.signingBytes,
            signingBytes('POST', '/community-ingest-v3', original),
          );
          expect(payload.signature, original['signature']);
          expect(payload.sequence, 12);
        }
        expect(await db.query('v3_client_state'), rows);
        expect(await bytes(), before);
      },
    );
  }
  test(
    'completed campaign retains exact tracking/ACK/receipt/head without resurrecting an original signature or consuming it as normal success',
    () async {
      final id = await seedBody();
      final original = {
        ...(await state.read('batch:$id'))!,
        'purpose': 'campaign',
        'campaign_generation': 3,
        'manifest_version': 'history',
      };
      final event = (original['events'] as List).single as Map;
      final api = f.Api()..receiptState = 'published';
      final ack = await api.post(
        '/community-ingest-v3',
        original,
        compressed: true,
      );
      final receipt =
          ((await api.post('/receipts', {
                        'event_ids': [id],
                      }))['results']
                      as List)
                  .single
              as Map<String, Object?>;
      await state.write('ack:$id', ack);
      await state.write('receipt:$id', receipt);
      const ns = 'campaign:3:a2:';
      await state.write('head:$ns${event['source_report_id']}', {
        'revision': 1,
        'event': event,
        'head_namespace': ns,
      });
      await state.write('tracking:$id', {
        'event_id': id,
        'event': {
          for (final key in [
            'event_id',
            'source_report_id',
            'source_revision',
            'supplement_sha256',
          ])
            key: event[key],
          'raw': {'sha256': (event['raw'] as Map)['sha256']},
        },
        'purpose': 'campaign',
        'head_namespace': ns,
        'request_id': original['request_id'],
        'request_digest': v3HashForRequest(original),
        'ack': ack,
        'account_id': original['account_id'],
        'dataset_key': original['dataset_key'],
      });
      await state.remove('batch:$id');
      final before = await bytes(), s = await inspect();
      expect(s.disposition, RecoveryFrozenDisposition.coherent);
      expect(s.frozenRequestCount, 0);
      expect(s.referenceIds, isNotEmpty);
      expect(await readRecoveryFrozenSigningPayloads(db, s).toList(), isEmpty);
      expect(await bytes(), before);
      expect(await state.read('batch:$id'), isNull);
      await state.write('receipt:$id', {
        ...receipt,
        'content': {...(receipt['content'] as Map), 'raw_sha256': '0' * 64},
      });
      expect((await inspect()).disposition, RecoveryFrozenDisposition.invalid);
      expect(
        await recheckRecoveryFrozenSnapshot(db, s),
        RecoveryFrozenRecheck.frozenChanged,
      );
    },
  );
  for (final table in ['v3_source_cursor', 'legacy_outbox_scan']) {
    test(
      '4.3 actual $table row is positive history while unsigned progress remains outside F digest',
      () async {
        if (table == 'v3_source_cursor') {
          await V3SourceQueue(
            db,
            'actual-scope',
            current: (_) async => true,
          ).initialize();
        } else {
          await db.execute(
            'CREATE TABLE legacy_outbox_scan(scope TEXT PRIMARY KEY,cursor INTEGER,upper_id INTEGER,version INTEGER,complete INTEGER,sweep TEXT)',
          );
        }
        final empty = await inspect();
        expect(empty.disposition, RecoveryFrozenDisposition.empty);
        final row = table == 'v3_source_cursor'
            ? {
                'scope': 'actual-scope',
                'after_id': '',
                'upper_id': 'last',
                'complete': 0,
              }
            : {
                'scope': 'actual-scope',
                'cursor': 0,
                'upper_id': 9,
                'version': 1,
                'complete': 0,
                'sweep': 'original-sweep',
              };
        await db.insert(table, row);
        final history = await inspect();
        expect(history.disposition, RecoveryFrozenDisposition.coherent);
        expect(history.observedUseTraceRows, 1);
        expect(history.frozenRequestCount, 0);
        expect(history.frozenDigest, empty.frozenDigest);
        await db.update(
          table,
          table == 'v3_source_cursor'
              ? {'after_id': 'last', 'complete': 1}
              : {'cursor': 9, 'version': 2, 'complete': 1},
        );
        expect(
          await recheckRecoveryFrozenSnapshot(db, history),
          RecoveryFrozenRecheck.unchanged,
        );
        expect(
          (await inspect()).disposition,
          RecoveryFrozenDisposition.coherent,
        );
      },
    );
  }
  test(
    '4.3 actual unsigned classification without origin or ACK is positive history',
    () async {
      await db.execute(
        'CREATE TABLE legacy_outbox_disposition(id TEXT PRIMARY KEY,physical_id INTEGER,fingerprint TEXT,scan_scope TEXT,audience TEXT,origin TEXT,decision TEXT,version INTEGER,retry_ms INTEGER,value TEXT)',
      );
      final before = await inspect();
      expect(before.disposition, RecoveryFrozenDisposition.empty);
      await db.insert('legacy_outbox_disposition', {
        'id': 'actual-row',
        'physical_id': 1,
        'fingerprint': 'original-fingerprint',
        'scan_scope': 'actual-scope',
        'origin': null,
        'decision': 'sealed',
        'version': 1,
        'value': jsonEncode({
          'format_version': 1,
          'id': 'actual-row',
          'physical_id': 1,
          'decision': 'sealed',
          'reason': 'origin_evidence_missing',
          'version': 1,
        }),
      });
      final result = await inspect();
      expect(result.disposition, RecoveryFrozenDisposition.coherent);
      expect(result.observedUseTraceRows, 1);
      expect(result.frozenRequestCount, 0);
      expect(result.frozenDigest, before.frozenDigest);
    },
  );
  test(
    'old DTO journal ACK is readable local history without inventing v3 body, receipt or signing proof',
    () async {
      await db.execute(
        'CREATE TABLE source_journal(event_id TEXT PRIMARY KEY,ack_status TEXT,receipt_id TEXT,acked_at TEXT,projection_status TEXT,raw_event_json TEXT)',
      );
      final row = {
        'event_id': 'old-journal',
        'ack_status': 'accepted',
        'receipt_id': '22222222-2222-4222-8222-222222222222',
        'acked_at': '2026-10-01T00:00:00Z',
        'projection_status': 'published',
        'raw_event_json': null,
      };
      await db.insert('source_journal', row);
      final before = await bytes(), snapshot = await inspect();
      expect(snapshot.disposition, RecoveryFrozenDisposition.coherent);
      expect(snapshot.frozenRequestCount, 0);
      expect(
        await readRecoveryFrozenSigningPayloads(db, snapshot).toList(),
        isEmpty,
      );
      expect(await bytes(), before);
      expect((await db.query('source_journal')).single, row);
      await db.update('source_journal', {'receipt_id': 'broken'});
      expect((await inspect()).disposition, RecoveryFrozenDisposition.invalid);
    },
  );
  test(
    'old v1 outbox request remains remoteUnknown with original journal, never definite non-receipt',
    () async {
      await db.execute(
        'CREATE TABLE source_journal(event_id TEXT PRIMARY KEY,ack_status TEXT,receipt_id TEXT,acked_at TEXT,payload_json TEXT)',
      );
      await db.execute(
        'CREATE TABLE outbox(event_id TEXT PRIMARY KEY,state TEXT,attempt_count INTEGER,last_request_id TEXT)',
      );
      await db.insert('source_journal', {
        'event_id': 'old-journal',
        'payload_json': '{"original":"dto"}',
      });
      await db.insert('outbox', {
        'event_id': 'old-journal',
        'state': 'in_flight',
        'attempt_count': 1,
        'last_request_id': 'original-request',
      });
      final before = await bytes(), snapshot = await inspect();
      expect(snapshot.disposition, RecoveryFrozenDisposition.remoteUnknown);
      expect(snapshot.frozenRequestCount, 0);
      expect(snapshot.remoteUnknownCount, 1);
      expect(await bytes(), before);
      expect((await db.query('outbox')).single['state'], 'in_flight');
    },
  );
  test(
    'actual quarantine intent and explicit repair remain supported history without a new send',
    () async {
      final id = await seedBody(),
          original = (await state.read(
            'batch:00000000-0000-4000-8000-000000000001',
          ))!;
      final event = (original['events'] as List).single as Map;
      await quarantineEntry(
        state,
        keyId: id,
        body: original,
        reason: 'original-local-hold',
        sourceReportId: event['source_report_id'] as String,
        rawSha256: (event['raw'] as Map)['sha256'],
        supplementSha256: event['supplement_sha256'],
        connectionId: original['connection_id'],
        consentGrantId: original['consent_grant_id'],
        writerEpoch: original['writer_epoch'],
        observation: {'source_revision': 1},
      );
      final before = await db.query('v3_client_state'), held = await inspect();
      expect(
        held.disposition,
        RecoveryFrozenDisposition.remoteUnknown,
        reason: held.issues.map((e) => e.code).join(','),
      );
      expect(await db.query('v3_client_state'), before);
      expect(await repairQuarantined(state, id), true);
      final repaired = await inspect();
      expect(
        repaired.disposition,
        RecoveryFrozenDisposition.remoteUnknown,
        reason: repaired.issues.map((e) => e.code).join(','),
      );
      expect(await state.read('quarantined:$id'), isNotNull);
      expect(await state.read('qbatch:$id'), original);
    },
  );
  for (final marker in <String, Map<String, Object?>>{
    'receipt_due_backfilled': {'v': 1},
    'retry': {'after_ms': 1234},
    'ownership_receipt_note': {'code': 'ownership_excluded', 'source': 'ack'},
    'unavailable_exhausted:source': {
      'source_id': 'source',
      'retries': 3,
      'at_ms': 1234,
    },
  }.entries) {
    test(
      'released ${marker.key} shape is positive local history, not an empty initialization sentinel',
      () async {
        await state.write(marker.key, marker.value);
        final before = await bytes(), snapshot = await inspect();
        expect(snapshot.disposition, RecoveryFrozenDisposition.coherent);
        expect(snapshot.frozenRequestCount, 0);
        expect(await bytes(), before);
      },
    );
  }
  for (final address in [('', ''), ('old-scope', '')]) {
    test(
      'malformed empty state address $address is invalid even below scan lower bound',
      () async {
        await db.insert('v3_client_state', {
          'scope': address.$1,
          'key': address.$2,
          'value': '{}',
        });
        expect(
          (await inspect()).disposition,
          RecoveryFrozenDisposition.invalid,
        );
      },
    );
  }
  for (final delivery in ['delivered', 'superseded']) {
    test(
      'unreferenced historical queue $delivery is not empty; only unsigned pending append is P',
      () async {
        final queue = V3SourceQueue(
          db,
          'old-scope',
          current: (_) async => true,
        );
        await queue.initialize();
        await db.insert('v3_source_queue', {
          'scope': queue.scope,
          'item_id': 'old-item',
          'source_id': 'source',
          'identity': v3SourceIdentity(
            sourceId: 'source',
            state: 'ready',
            rawSha256: 'a' * 64,
            supplementSha256: 'b' * 64,
          ),
          'source_state': 'ready',
          'delivery': delivery,
        });
        final before = await bytes();
        final s = await inspect();
        expect(s.disposition, RecoveryFrozenDisposition.unsupported);
        expect(s.referenceIds, isNotEmpty);
        expect(await bytes(), before);
      },
    );
  }
  for (final key in [
    'qguard:original',
    'qintent:original:event',
    'handoff:original:queue:item',
    'binding_recovery:original',
    'repair:original',
    'blocked:original',
    'protocol_wait:original',
    'capture_link:original',
    'late_ack:original:digest',
    'future-unassigned:original',
  ]) {
    test(
      'all-scope residual $key never silently becomes empty or neutral',
      () async {
        await SqlV3State(
          db,
          'old-scope',
        ).write(key, {'original': 'retained-only'});
        final before = await bytes();
        final s = await inspect();
        expect(
          s.disposition,
          key.startsWith('capture_link:') ||
                  key.startsWith('handoff:') ||
                  key.startsWith('qguard:') ||
                  key.startsWith('qintent:') ||
                  key.startsWith('late_ack:')
              ? RecoveryFrozenDisposition.invalid
              : RecoveryFrozenDisposition.unsupported,
        );
        expect(s.referenceIds, isNotEmpty);
        expect(await bytes(), before);
      },
    );
  }
  test(
    'retained legacy proof on its own is preserved and unsupported, never empty; unsigned scan remains positive use history without proving native binding',
    () async {
      await db.execute(
        'CREATE TABLE legacy_outbox_scan(scope TEXT PRIMARY KEY,cursor INTEGER,upper_id INTEGER,version INTEGER,complete INTEGER,sweep TEXT)',
      );
      await db.insert('legacy_outbox_scan', {
        'scope': 'old',
        'cursor': 7,
        'upper_id': 9,
        'version': 1,
        'complete': 0,
        'sweep': 'original-sweep',
      });
      expect((await inspect()).disposition, RecoveryFrozenDisposition.coherent);
      await db.execute(
        'CREATE TABLE legacy_outbox_handoff(origin TEXT PRIMARY KEY,value TEXT)',
      );
      await db.insert('legacy_outbox_handoff', {
        'origin': 'old',
        'value': '{"proof":"original"}',
      });
      final before = await bytes(), s = await inspect();
      expect(s.disposition, RecoveryFrozenDisposition.unsupported);
      expect(s.referenceIds, isNotEmpty);
      expect(await bytes(), before);
    },
  );
}
