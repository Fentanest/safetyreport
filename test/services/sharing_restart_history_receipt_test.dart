import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/v3/upload_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  test(
    'a verified terminal receipt and tracking have no polling obligation without due',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('v4-receipt');
      final path = '${dir.path}/community.db';
      final store = await CommunityStore.open(
        path: path,
        scopeRoot: '${dir.path}/scope',
        factory: databaseFactoryFfi,
      );
      addTearDown(() async {
        await store.db.close();
        await dir.delete(recursive: true);
      });
      const eventId = '00000000-0000-4000-8000-000000000001';
      final signed = await signV3Batch(
        v3Envelope(
          session: fixture.issued(),
          events: [
            {...fixture.input(), 'event_id': eventId, 'source_revision': 1},
          ],
          sequence: 12,
          runId: 'synthetic-run',
          version: '2.7.6',
          trigger: 'realtime',
        ),
        (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      );
      final wire = {
        ...signed.body,
        'purpose': 'campaign',
        'campaign_generation': 3,
        'manifest_version': 'history',
      };
      final event = (wire['events'] as List).single as Map;
      final api = fixture.Api()..receiptState = 'published';
      final ack = await api.post(
        '/community-ingest-v3',
        wire,
        compressed: true,
      );
      final receipt =
          ((await api.post('/receipts', {
                        'event_ids': [eventId],
                      }))['results']
                      as List)
                  .single
              as Map<String, Object?>;
      final state = SqlV3State(store.db, 'first-scope');
      await state.initialize();
      await state.write('ack:$eventId', ack);
      await state.write('receipt:$eventId', {...receipt, '_validated': true});
      const ns = 'campaign:3:a2:';
      await state.write('head:$ns${event['source_report_id']}', {
        'revision': 1,
        'event': event,
        'head_namespace': ns,
      });
      await state.write('tracking:$eventId', {
        'event_id': eventId,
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
        'request_id': wire['request_id'],
        'request_digest': v3HashForRequest(wire),
        'ack': ack,
        'account_id': wire['account_id'],
        'dataset_key': wire['dataset_key'],
      });
      const secure = FlutterSecureStorage();
      expect(
        await readSharedUploadObligations(path, secure),
        SharedUploadObligations.idle,
      );
      final second = SqlV3State(store.db, 'other-scope');
      await second.write('receipt_due:$eventId', {'ms': 1});
      expect(
        await readSharedUploadObligations(path, secure),
        SharedUploadObligations.unknown,
      );
      await second.remove('receipt_due:$eventId');
      await state.write('receipt_due:$eventId', {'ms': 1});
      expect(
        await readSharedUploadObligations(path, secure),
        SharedUploadObligations.unknown,
      );
    },
  );
}
