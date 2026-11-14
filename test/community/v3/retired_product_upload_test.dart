import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'upload_test.dart' as fixture;

class _HistoricalApi extends fixture.Api {
  final routes = <String>[];
  final historical = <String, Object?>{
    'historical': 'opaque',
    'values': [1, 2, 3],
  };
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    routes.add(route);
    final value = await super.post(route, body, compressed: compressed);
    if (route == 'community-ingest-v3') value['challenge'] = historical;
    return value;
  }
}

class _DoNotConsume {
  int calls = 0;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls++;
    throw StateError('retired product was consumed');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late SqlV3State state;
  late _HistoricalApi api;
  int signs = 0;
  setUp(() async {
    signs = 0;
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('retired-upload-');
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    state = SqlV3State(store.db, 'scope');
    await state.initialize();
    api = _HistoricalApi()..receiptState = 'published';
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  V3Upload worker({Object? historical}) => V3Upload(
    api: api,
    state: state,
    challenge: historical,
    session: () async => fixture.issued(),
    sequence: (_) async => 1,
    sign: (_) async {
      signs++;
      return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
    },
    current: () async => true,
    runId: () async => '11111111-1111-4111-8111-111111111111',
  );
  test(
    'normal ACK preserves historical challenge bytes but consumes/queues nothing',
    () async {
      final ignored = _DoNotConsume();
      await worker(historical: ignored).run(
        inputs: [fixture.input('normal')],
        version: '2.7.5',
        trigger: 'sync',
        datasetKey: 'a' * 64,
      );
      final event =
          ((api.sent.single['events'] as List).single as Map)['event_id']
              as String;
      expect((await state.read('ack:$event'))!['challenge'], api.historical);
      expect((await state.read('receipt:$event'))!['state'], 'published');
      expect(ignored.calls, 0);
      expect(api.routes, [
        'community-ingest-v3',
        'community-ingest-v3/receipts',
      ]);
      expect(
        await store.db.rawQuery(
          "SELECT name FROM sqlite_master WHERE name LIKE '%challenge%'",
        ),
        isEmpty,
      );
      expect(await state.entries('challenge'), isEmpty);
    },
  );
  test(
    'retired campaign execution fails before SQL/network/signature effects',
    () async {
      await expectLater(
        worker().run(
          inputs: [fixture.input('retired')],
          version: '2.7.5',
          trigger: 'legacy',
          datasetKey: 'a' * 64,
          purpose: 'campaign',
          campaignGeneration: 1,
          manifestVersion: '77777777-7777-4777-8777-777777777777',
        ),
        throwsA(
          isA<V3Failure>().having(
            (error) => error.code,
            'code',
            'feature_retired',
          ),
        ),
      );
      expect(api.routes, isEmpty);
      expect(signs, 0);
      expect(await state.entries(''), isEmpty);
    },
  );
  test(
    'an old signed campaign request is preserved and never resent as normal',
    () async {
      final legacyEvent = {
        ...fixture.input('old'),
        'event_id': '88888888-8888-4888-8888-888888888888',
        'source_revision': 1,
        'metadata': {
          ...(fixture.input()['metadata'] as Map).cast<String, Object?>(),
          'collection_purpose': 'campaign',
        },
      };
      final signed = await signV3Batch(
        v3Envelope(
          session: fixture.issued(),
          events: [legacyEvent],
          sequence: 1,
          runId: '11111111-1111-4111-8111-111111111111',
          version: '2.7.5',
          trigger: 'legacy',
          purpose: 'campaign',
          campaignGeneration: 1,
          manifestVersion: '77777777-7777-4777-8777-777777777777',
        ),
        (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      );
      await state.write('batch:${legacyEvent['event_id']}', signed.body);
      await worker().run(
        inputs: [fixture.input('normal')],
        version: '2.7.5',
        trigger: 'sync',
        datasetKey: 'a' * 64,
      );
      expect(await state.read('batch:${legacyEvent['event_id']}'), signed.body);
      expect(api.sent, hasLength(1));
      expect(api.sent.single['purpose'], 'upload');
      expect(
        (api.sent.single['events'] as List).single['source_report_id'],
        'normal',
      );
      expect(await state.entries('campaign_target:'), isEmpty);
    },
  );
  test('owned runtime/upload imports no deleted product implementation', () {
    for (final path in [
      'lib/community/v3/app_runtime.dart',
      'lib/community/v3/upload.dart',
    ]) {
      final source = File(path).readAsStringSync();
      expect(source, isNot(contains("import '../challenge/")));
      expect(source, isNot(contains("import '../campaign/")));
    }
  });
}
