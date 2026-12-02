import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/v3/upload_test.dart' as writer;

const _secure = FlutterSecureStorage();
const _event = '11111111-1111-4111-8111-111111111111';
const _time = '2026-12-02T00:00:00.000Z';

class _SlotReadFailure extends FlutterSecureStorage {
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => throw StateError('fixture: direct secure read failed');
}

class _SlotChanged extends FlutterSecureStorage {
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => key == v3PendingStorageKey ? '{}' : null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory temp;
  late CommunityStore store;
  late Database db;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('v4-obligation-matrix');
    store = await CommunityStore.open(
      path: '${temp.path}/community.db',
      scopeRoot: '${temp.path}/scope',
      factory: databaseFactoryFfi,
    );
    db = store.db;
    addTearDown(() async {
      await db.close();
      await temp.delete(recursive: true);
    });
  });

  Future<SharedUploadObligations> read() =>
      readSharedUploadObligations(store.path, _secure);

  test('full sync: queued alone, broken scope, and no retained job', () async {
    final scope = ShareUploadScope(
      projectNamespace: 'fixture-project',
      ownerId: _event,
      datasetKey: 'd' * 64,
      localDatasetId: 'fixture-dataset',
      consentGrantId: _event,
    );
    expect(await read(), SharedUploadObligations.idle);
    await ShareFullSyncJobs(
      db: db,
      write: db.transaction,
    ).request(scope, ShareUploadStartReason.consentGranted);
    expect(await read(), SharedUploadObligations.outstanding);
    await store.setMeta(
      shareFullSyncKey(scope),
      jsonEncode({
        'scope': 'wrong',
        'generation': 0,
        'paused': false,
        'collection_complete': false,
        'phase': 'queued',
        'updated_at': _time,
      }),
    );
    expect(await read(), SharedUploadObligations.unknown);
  });

  test('runs: completed, running, and an unrecognized SQL status', () async {
    await db.insert('upload_runs', {
      'run_id': _event,
      'trigger': 'fixture',
      'started_at': _time,
      'finished_at': _time,
      'result': 'success',
    });
    expect(await read(), SharedUploadObligations.idle);
    await db.update('upload_runs', {'result': 'running', 'finished_at': null});
    expect(await read(), SharedUploadObligations.outstanding);
    // NULL is allowed by the historical SQL constraint but supplies no writer result.
    await db.update('upload_runs', {'result': null, 'finished_at': _time});
    expect(await read(), SharedUploadObligations.unknown);
  });

  test(
    'old queue and handoff sweep: complete, unresolved, and damaged address',
    () async {
      await V3SourceQueue(
        db,
        'other-account',
        current: (_) async => true,
      ).initialize();
      await db.insert('v3_source_cursor', {
        'scope': 'other-account',
        'after_id': 'b',
        'upper_id': 'b',
        'complete': 1,
      });
      expect(await read(), SharedUploadObligations.idle);
      await db.insert('v3_source_queue', {
        'scope': 'other-account',
        'item_id': _event,
        'source_id': 'fixture-report',
        'identity': 'a' * 64,
        'source_state': 'ready',
        'delivery': 'pending',
      });
      expect(await read(), SharedUploadObligations.outstanding);
      await db.update('v3_source_queue', {'scope': ''});
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  Future<Map<String, Object?>> signedBody() async {
    final request = await signV3Batch(
      v3Envelope(
        session: writer.issued(),
        events: [
          {...writer.input(), 'event_id': _event, 'source_revision': 1},
        ],
        sequence: 12,
        runId: 'synthetic-run',
        version: '2.7.6',
        trigger: 'realtime',
      ),
      (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    );
    return request.body;
  }

  test(
    'V3 frozen state: absent, live signed body and corrupt frozen JSON',
    () async {
      final state = SqlV3State(db, 'other-account');
      await state.initialize();
      expect(await read(), SharedUploadObligations.idle);
      await state.write('batch:$_event', await signedBody());
      expect(await read(), SharedUploadObligations.outstanding);
      await db.update('v3_client_state', {'value': '{'});
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  test('isolated retained V3 work and its orphans cannot settle', () async {
    final state = SqlV3State(db, 'independent-scope');
    await state.initialize();
    final body = await signedBody();
    await state.write('qbatch:$_event', body);
    expect(await read(), SharedUploadObligations.outstanding);
    await state.remove('qbatch:$_event');
    await state.write('renewal:$_event', {'body': body});
    expect(await read(), SharedUploadObligations.outstanding);
    await state.remove('renewal:$_event');
    await state.write('quarantined:$_event', {'event_id': _event});
    expect(await read(), SharedUploadObligations.unknown);
    await state.remove('quarantined:$_event');
    final ack = await writer.Api().post(
      '/community-ingest-v3',
      body,
      compressed: true,
    );
    await state.write('ack:$_event', ack);
    expect(await read(), SharedUploadObligations.unknown);
  });

  test('an isolated legacy handoff without the original cannot settle', () async {
    await db.execute(
      'CREATE TABLE legacy_outbox_handoff(origin TEXT PRIMARY KEY,value TEXT NOT NULL)',
    );
    await db.insert('legacy_outbox_handoff', {
      'origin': 'a' * 64,
      'value': jsonEncode({
        'format_version': 1,
        'stage': 'reserved',
        'item_id': _event,
        'storage_scope': 'older-owner',
      }),
    });
    expect(await read(), SharedUploadObligations.unknown);
  });

  test(
    'polling: terminal absent, validated nonterminal receipt and orphan due',
    () async {
      final state = SqlV3State(db, 'primary-scope');
      await state.initialize();
      expect(await read(), SharedUploadObligations.idle);
      final body = await signedBody();
      final api = writer.Api()..receiptState = 'parse_pending';
      final ack = await api.post(
        '/community-ingest-v3',
        body,
        compressed: true,
      );
      final receipt =
          ((await api.post('/receipts', {
                        'event_ids': [_event],
                      }))['results']
                      as List)
                  .single
              as Map<String, Object?>;
      final event = (body['events'] as List).single as Map;
      await state.write('ack:$_event', ack);
      await state.write('receipt:$_event', {...receipt, '_validated': true});
      await state.write('tracking:$_event', {
        'event_id': _event,
        'event': {
          for (final k in [
            'event_id',
            'source_report_id',
            'source_revision',
            'supplement_sha256',
          ])
            k: event[k],
          'raw': {'sha256': (event['raw'] as Map)['sha256']},
        },
        'request_id': body['request_id'],
        'request_digest': v3HashForRequest(body),
        'ack': ack,
        'account_id': body['account_id'],
        'dataset_key': body['dataset_key'],
      });
      await state.write('receipt_due:$_event', {'ms': 9999999999999});
      expect(await read(), SharedUploadObligations.outstanding);
      final orphan = SqlV3State(db, 'independent-scope');
      await orphan.write('receipt_due:$_event', {'ms': 1});
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  test(
    'raw backfill and capture file: settled, pending, and malformed',
    () async {
      final file = File('${temp.path}/community_capture_retry.json');
      Future<SharedUploadObligations> capture() => readSharedUploadObligations(
        store.path,
        _secure,
        captureRetryPath: file.path,
      );
      await db.insert('raw_backfill_items', {
        'run_id': _event,
        'report_id': 'fixture-report',
        'position': 0,
        'state': 'stored',
      });
      expect(await capture(), SharedUploadObligations.idle);
      await CaptureRetryStore.addIntent(
        file,
        'fixture-report',
        'fixture retry',
      );
      expect(await capture(), SharedUploadObligations.outstanding);
      await CaptureRetryStore.removeIntent(file, 'fixture-report');
      expect(await capture(), SharedUploadObligations.idle);
      await db.update('raw_backfill_items', {'state': 'unrecognized'});
      expect(await capture(), SharedUploadObligations.unknown);
      await db.update('raw_backfill_items', {'state': 'stored'});
      await file.writeAsString('{');
      expect(await capture(), SharedUploadObligations.unknown);
    },
  );

  test(
    'secure evidence: no obligation, pending challenge and disagreeing or failed direct reads',
    () async {
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.idle,
      );
      expect(
        await readSharedUploadObligations(null, _SlotReadFailure()),
        SharedUploadObligations.unknown,
      );
      expect(
        await readSharedUploadObligations(null, _SlotChanged()),
        SharedUploadObligations.unknown,
      );
      FlutterSecureStorage.setMockInitialValues({
        v3PendingStorageKey: jsonEncode({
          'scope': 'c' * 64,
          'value': {
            'request': {
              'protocol': 3,
              'request_id': _event,
              'attempt_id': _event,
              'challenge_id': _event,
              'provider': 'play_integrity',
              'integrity_token': 'fixture',
              'client_reported_device': {
                'manufacturer': null,
                'model': null,
                'android_release': '15',
                'sdk': 35,
                'security_patch': null,
              },
            },
            'nonce': {
              'challenge_id': _event,
              'key_fingerprint': 'b' * 64,
              'request_hash': 'a' * 43,
              'protocol': 3,
              'nonce': 'fixture',
              'expires_at': _time,
              'key_id': _event,
            },
          },
        }),
      });
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.outstanding,
      );
    },
  );
}
