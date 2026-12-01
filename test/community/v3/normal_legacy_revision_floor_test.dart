import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;
import 'package:safetyreport/community/community_store.dart' show newUuidV4;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show compactRawEvent;
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../fake_account.dart';
import 'normal_source_fixture.dart';
import 'upload_test.dart' as wire;

const _receipt = '44444444-4444-4444-8444-444444444444';

class _Auth extends StubAuthService {
  @override
  Future<String?> sessionUserId() async => NormalSourceFixture.owner;
}

class _Receiver extends wire.Api {
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    final result = await super.post(route, body, compressed: compressed);
    if (!route.endsWith('/receipts') &&
        ((body['events'] as List).single as Map)['source_revision'] <= 5000) {
      (result['results'] as List).single
        ..['status'] = 'superseded'
        ..['attested'] = false
        ..['receipt_id'] = null
        ..['parse_status'] = 'not_applicable';
    }
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late Map<String, Object?> binding;
  late Map<String, Object?> legacy;
  late _Receiver receiver;
  final signed = <Uint8List>[];

  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    final previous = CommunityAuthService.instance;
    CommunityAuthService.instance = _Auth();
    addTearDown(() => CommunityAuthService.instance = previous);
    await f.seed(1);
    final old = (await f.observe(1, 'legacy raw')).eventId!;
    legacy = {
      ...(await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [old],
      )).single,
      'source_revision': 5000,
      'ack_status': 'stored',
      'receipt_id': _receipt,
    };
    await f.store.db.update(
      'source_journal',
      legacy,
      where: 'event_id=?',
      whereArgs: [old],
    );
    await f.store.db.delete('outbox', where: 'event_id=?', whereArgs: [old]);
    binding = {
      for (final key in ['connection_id', 'consent_grant_id', 'writer_epoch'])
        key: f.context[key],
    };
    receiver = _Receiver()..receiptState = 'published';
    signed.clear();
  });
  tearDown(() => f.close());

  V3Upload uploader({
    Future<int> Function(
      String,
      Map<String, Object?>, {
      DatabaseExecutor? executor,
    })?
    floor,
  }) => V3Upload(
    api: receiver,
    state: f.state,
    session: () async => wire.issued(overrides: f.context),
    sequence: (_) async => ++f.sequence,
    sign: (bytes) async {
      signed.add(bytes);
      return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
    },
    current: f.source.current,
    runId: () async => '11111111-1111-4111-8111-111111111111',
    journalEvidence: f.bridge.journalEvidence,
    legacyRevisionFloor: floor ?? f.bridge.legacyRevisionFloor,
  );

  Future<void> insertLegacy(Map<String, Object?> changes) async {
    final id = newUuidV4();
    await f.store.db.insert('source_journal', {
      ...legacy,
      'event_id': id,
      'source_revision': 9000,
      ...changes,
    });
    addTearDown(() async {
      // The fixture closes after this callback.
      await f.store.db.delete(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [id],
      );
    });
  }

  final invalidRows = <String, Map<String, Object?>>{
    for (final field in [
      'project_namespace',
      'local_dataset_id',
      'dataset_key',
      'contributor_fingerprint',
      'consent_grant_id',
      'source_report_id',
      'connection_id',
    ])
      field: {field: '77777777-7777-4777-8777-777777777777'},
    'writer_epoch': {'writer_epoch': 8},
    'invalid receipt UUID': {'receipt_id': 'invalid'},
    for (final status in ['duplicate', 'quarantined', 'rejected'])
      status: {'ack_status': status},
    for (final revision in [-1, 0, 9007199254740992, 9000.5])
      'invalid revision $revision': {'source_revision': revision},
  };
  for (final testCase in invalidRows.entries) {
    test('ignores legacy row with ${testCase.key}', () async {
      await insertLegacy(testCase.value);
      expect(await f.bridge.legacyRevisionFloor(f.id(1), binding), 5000);
    });
  }
  for (final status in ['accepted', 'transferred', 'no_change']) {
    test('includes durable legacy ACK $status', () async {
      await insertLegacy({'ack_status': status});
      expect(await f.bridge.legacyRevisionFloor(f.id(1), binding), 9000);
    });
  }
  test('requires the complete current binding', () async {
    for (final key in binding.keys) {
      expect(
        await f.bridge.legacyRevisionFloor(f.id(1), {...binding}..remove(key)),
        0,
      );
      expect(
        await f.bridge.legacyRevisionFloor(f.id(1), {
          ...binding,
          key: 'invalid',
        }),
        0,
      );
    }
  });

  for (final (status, compact) in [
    ('stored', false),
    ('stored', true),
    ('duplicate', true),
    ('stale_ignored', true),
  ]) {
    test(
      'new signed V3 event clears obligation above $status floor (compact=$compact)',
      () async {
        await f.store.db.update(
          'source_journal',
          {'ack_status': status},
          where: 'event_id=?',
          whereArgs: [legacy['event_id']],
        );
        if (status == 'duplicate') {
          await f.store.setMeta('raw_receipt:${legacy['event_id']}', 'stored');
        }
        if (compact) {
          final raw = compactRawEvent(legacy['raw_event_json'] as String)!;
          expect(raw, contains('"compact":true'));
          await f.store.db.update(
            'source_journal',
            {'raw_event_json': raw},
            where: 'event_id=?',
            whereArgs: [legacy['event_id']],
          );
        }
        await f.personal.update('reports', {'신고명': 'first line\nsecond line'});
        final latest = (await f.observe(1, 'current raw')).eventId!;
        await f.store.db.update(
          'source_journal',
          {'source_revision': 5001},
          where: 'event_id=?',
          whereArgs: [latest],
        );
        expect(await f.state.read('head:${f.id(1)}'), isNull);
        expect(await f.state.read('rev:${f.id(1)}'), isNull);

        Future<void> run() async {
          final drain = await f.collect();
          final result = await uploader().run(
            inputs: drain.inputs,
            observations: drain.observations,
            version: '2.7.5',
            trigger: 'realtime',
            datasetKey: f.scope.datasetKey,
            accountId: f.scope.ownerId,
            binding: binding,
          );
          await f.queue.acknowledgeSettlements(
            result.settlements,
            state: f.state,
          );
        }

        final input = (await f.collect()).inputs.single;
        expect(
          ((input['supplement'] as Map)['list'] as Map)['title'],
          'first line\nsecond line',
        );
        await run();
        final sent = receiver.sent.single;
        final event = (sent['events'] as List).single as Map;
        expect(signed, hasLength(1));
        expect(event['source_revision'], 5001);
        final backlog = await readNormalUploadBacklog(
          db: f.store.db,
          namespace: f.scope.projectNamespace,
          local: f.scope.localDatasetId,
          owner: f.scope.ownerId,
          context: f.context,
        );
        expect(
          (backlog.pending, backlog.unconfirmed, backlog.completed),
          (0, 0, 1),
        );

        final reused = await uploader(
          floor: (_, _, {executor}) async {
            fail('an existing head already has an immutable revision');
          },
        ).event(input, binding: binding);
        expect(reused['event_id'], event['event_id']);
        expect(reused['source_revision'], event['source_revision']);
        await run();
        expect(receiver.sent, hasLength(1));
        expect(signed, hasLength(1));
      },
    );
  }

  test('a legacy revision at the wire maximum prevents new issuance', () async {
    final input = (await f.collect()).inputs.single;
    await insertLegacy({'source_revision': maxV3SourceRevision});
    await expectLater(
      uploader().event(input, binding: binding),
      throwsStateError,
    );
    expect(await f.state.read('head:${f.id(1)}'), isNull);
    expect(await f.state.read('rev:${f.id(1)}'), isNull);
  });
}
