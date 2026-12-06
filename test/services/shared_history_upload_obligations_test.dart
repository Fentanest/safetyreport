import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _secure = FlutterSecureStorage();
const _event = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _time = '2026-12-02T00:00:00.000Z';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late CommunityStore store;
  late String path;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('history-obligations');
    path = '${dir.path}/community.db';
    store = await CommunityStore.open(
      path: path,
      scopeRoot: '${dir.path}/scope',
      factory: databaseFactoryFfi,
    );
    addTearDown(() async {
      await store.db.close();
      await dir.delete(recursive: true);
    });
  });

  Future<SharedUploadObligations> read() =>
      readSharedUploadObligations(path, _secure);

  test('a valid store with absent lazy tables is idle', () async {
    expect(await read(), SharedUploadObligations.idle);
  });

  test(
    'legacy Android locale table is neutral in the source and its copy',
    () async {
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS android_metadata (locale TEXT)',
      );
      expect(await read(), SharedUploadObligations.idle);
      await store.db.insert('android_metadata', {'locale': 'ko_KR'});
      expect(await read(), SharedUploadObligations.idle);

      final copyPath = '$path-copy';
      await store.db.execute('VACUUM INTO ?', [copyPath]);
      expect(
        await readSharedUploadObligations(copyPath, _secure),
        SharedUploadObligations.idle,
      );
    },
  );

  for (final columns in [
    'locale TEXT, payload TEXT',
    'locale INTEGER',
    'language TEXT',
    'locale TEXT NOT NULL',
    'locale TEXT, derived TEXT GENERATED ALWAYS AS (locale) VIRTUAL',
  ]) {
    test(
      'rejects an empty Android locale table declared with $columns',
      () async {
        await store.db.execute('CREATE TABLE android_metadata ($columns)');
        expect(await read(), SharedUploadObligations.unknown);
      },
    );
  }

  test('rejects an Android locale table with more than one row', () async {
    await store.db.execute('CREATE TABLE android_metadata (locale TEXT)');
    await store.db.insert('android_metadata', {'locale': 'ko_KR'});
    await store.db.insert('android_metadata', {'locale': 'en_US'});
    expect(await read(), SharedUploadObligations.unknown);
  });

  test('a queued full-sync job alone is still an obligation', () async {
    final ref = 'd' * 64;
    await store.setMeta(
      'share_full_sync:v1:$ref',
      jsonEncode({
        'scope': ref,
        'generation': 0,
        'paused': false,
        'collection_complete': false,
        'phase': 'queued',
        'updated_at': _time,
      }),
    );
    expect(await read(), SharedUploadObligations.outstanding);
  });

  for (final state in ['blocked', 'dead_letter']) {
    test('$state requires the original terminal evidence', () async {
      await store.raiseRevisionFloor(1);
      await store.db.insert('source_journal', {
        'event_id': _event,
        'project_namespace': 'fixture',
        'local_dataset_id': 'fixture-dataset',
        'source_report_id': 'fixture-report',
        'source_revision': 1,
        'event_type': 'report',
        'captured_at': _time,
        'capture_trigger': 'fixture',
        'schema_version': 1,
        'parser_version': '1',
        'payload_json': '{}',
        'payload_sha256': 'c' * 64,
        'eligible': 1,
        'personal_save_state': 'saved',
      });
      await store.db.insert('outbox', {
        'event_id': _event,
        'state': state,
        'enqueued_at': _time,
        'enqueued_trigger': 'fixture',
      });
      expect(await read(), SharedUploadObligations.outstanding);
      await store.db.update('source_journal', {
        'ack_status': 'accepted',
        'receipt_id': _event,
        'acked_at': _time,
        'projection_status': 'published',
      });
      expect(await read(), SharedUploadObligations.idle);
    });
  }

  // D528·D542(이슈 156): 완료(eligible=1)만 미정산 의무로 보면 비완료 백업 행이
  // 조용히 빠진다. 정산 증거가 없으면 eligible=0 도 outstanding 이다.
  test('an ineligible saved row without settlement is an obligation', () async {
    await store.raiseRevisionFloor(1);
    await store.db.insert('source_journal', {
      'event_id': _event,
      'project_namespace': 'fixture',
      'local_dataset_id': 'fixture-dataset',
      'source_report_id': 'fixture-report',
      'source_revision': 1,
      'event_type': 'completed_observation',
      'captured_at': _time,
      'capture_trigger': 'fixture',
      'schema_version': 1,
      'parser_version': '1',
      'payload_json': '{}',
      'payload_sha256': 'c' * 64,
      'eligible': 0,
      'personal_save_state': 'saved',
    });
    expect(await read(), SharedUploadObligations.outstanding);
    await store.db.update('source_journal', {
      'ack_status': 'accepted',
      'receipt_id': _event,
      'acked_at': _time,
      'projection_status': 'published',
    });
    expect(await read(), SharedUploadObligations.idle);
  });

  test(
    'unknown schemas, damaged JSON and due-only rows cannot be called idle',
    () async {
      await store.db.execute('CREATE TABLE future_writer(wire TEXT)');
      await store.db.insert('future_writer', {'wire': 'unknown'});
      expect(await read(), SharedUploadObligations.unknown);
      await store.db.execute('DROP TABLE future_writer');
      await store.db.execute(
        'CREATE TABLE v3_client_state(scope TEXT NOT NULL,key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
      );
      await store.db.insert('v3_client_state', {
        'scope': 'fixture-scope-a',
        'key': 'receipt_due:$_event',
        'value': '{"ms":1}',
      });
      await store.db.insert('v3_client_state', {
        'scope': 'fixture-scope-b',
        'key': 'receipt:$_event',
        'value': '{',
      });
      expect(await read(), SharedUploadObligations.unknown);
      await store.db.delete(
        'v3_client_state',
        where: 'scope=?',
        whereArgs: ['fixture-scope-b'],
      );
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  test(
    'pending secure request is an obligation even without a shared database',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        'community_v3_attestation_pending': jsonEncode({
          'scope': 'a' * 64,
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
              'protocol': 3,
              'challenge_id': _event,
              'nonce': 'fixture',
              'request_hash': 'a' * 43,
              'expires_at': _time,
              'key_id': _event,
              'key_fingerprint': 'a' * 64,
            },
          },
        }),
      });
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.outstanding,
      );
      FlutterSecureStorage.setMockInitialValues({
        'community_v3_attestation_pending': jsonEncode({
          'scope': 'fixture-scope',
          'value': {
            'request': {'challenge_id': _event},
            'nonce': {
              'protocol': 3,
              'challenge_id': _event,
              'request_hash': 'a' * 43,
              'key_fingerprint': 'a' * 64,
            },
          },
        }),
      });
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.unknown,
      );
      FlutterSecureStorage.setMockInitialValues({
        'community_v3_attestation_pending': '{',
      });
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.unknown,
      );
    },
  );
}
