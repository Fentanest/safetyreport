import 'package:safetyreport/community/community_store.dart' show newUuidV4;
import 'dart:typed_data';
import 'package:safetyreport/community/v3/wire.dart';
import 'upload_test.dart' as wire;
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'normal_source_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture fixture;
  setUp(() async {
    fixture = NormalSourceFixture();
    await fixture.open();
  });
  tearDown(() async => fixture.close());

  test(
    '41: the changed last report is in the NEXT HTTP with its exact new hashes',
    () async {
      await fixture.seed(41);
      for (var index = 1; index <= 41; index++) {
        await fixture.observe(index, 'old');
      }
      await fixture.drainAll();
      expect(fixture.server.sent, hasLength(41));
      await fixture.store.db.insert('v3_source_cursor', {
        'scope': fixture.queue.scope,
        'after_id': fixture.id(20),
        'upper_id': fixture.id(41),
        'complete': 0,
      });
      await fixture.observe(41, 'new');
      final drain = await fixture.collect();
      expect(drain.inputs.map((row) => row['source_report_id']), [
        fixture.id(41),
      ]);
      await fixture.send(drain);
      final sent = (fixture.server.sent.last['events'] as List).single as Map;
      final current = (await fixture.source.load(fixture.id(41))).snapshot!;
      expect((sent['raw'] as Map)['sha256'], (current['raw'] as Map)['sha256']);
      expect(sent['supplement_sha256'], current['supplement_sha256']);
      expect(
        (await fixture.queue.cursor())!['after_id'],
        fixture.id(20),
        reason:
            'normal saved-journal selection must not need a historical scan',
      );
      expect(fixture.server.sent, hasLength(42));
      final receipt = await fixture.state.read('receipt:${sent['event_id']}');
      expect(receipt!['_validated'], isTrue);
      expect(receipt['state'], 'published');
    },
  );

  for (final cursor in ['', 'synthetic-01600', 'synthetic-03240']) {
    test(
      '3240: four saved changes lead old pending20 (cursor=$cursor)',
      () async {
        await fixture.seed(3240);
        await fixture.queue.captureNext(fixture.source);
        await fixture.store.db.update(
          'v3_source_cursor',
          {'after_id': cursor, 'complete': cursor == 'synthetic-03240' ? 1 : 0},
          where: 'scope=?',
          whereArgs: [fixture.queue.scope],
        );
        for (var index = 3237; index <= 3240; index++) {
          await fixture.observe(index, 'new');
        }
        final drain = await fixture.collect();
        final expected = [
          for (var index = 3240; index >= 3237; index--) fixture.id(index),
        ];
        expect(
          drain.inputs.take(4).map((row) => row['source_report_id']),
          expected,
        );
        await fixture.send(drain);
        expect(
          fixture.server.sent
              .take(4)
              .map(
                (body) => (body['events'] as List).single['source_report_id'],
              ),
          expected,
        );
        for (final body in fixture.server.sent.take(4)) {
          final event = (body['events'] as List).single as Map;
          final snapshot = (await fixture.source.load(
            event['source_report_id'] as String,
          )).snapshot!;
          expect(
            (event['raw'] as Map)['sha256'],
            (snapshot['raw'] as Map)['sha256'],
          );
          expect(
            (await fixture.state.read(
              'receipt:${event['event_id']}',
            ))!['_validated'],
            isTrue,
          );
        }
      },
    );
  }
  test(
    'same grant new binding references A original receipt without new HTTP or ACK',
    () async {
      await fixture.seed(1);
      await fixture.observe(1, 'A');
      await fixture.drainAll();
      final original =
          (fixture.server.sent.single['events'] as List).single as Map;
      final originalAck = await fixture.state.read(
        'ack:${original['event_id']}',
      );
      fixture.context = {
        ...fixture.context,
        'connection_id': '77777777-7777-4777-8777-777777777777',
        'writer_epoch': 8,
      };
      await fixture.bind();
      final drain = await fixture.collect();
      expect(drain.inputs, isEmpty);
      final observation = (await readNormalObservation(
        fixture.store.db,
        fixture.scope,
        fixture.id(1),
      ))!;
      final reference = await fixture.state.read(
        fixture.bridge.completionKey(fixture.id(1)),
      );
      expect(reference, isNotNull);
      expect(
        reference!['original_binding'],
        (originalAck!['results'] as List).isNotEmpty
            ? {
                'connection_id': '55555555-5555-4555-8555-555555555555',
                'consent_grant_id': fixture.scope.consentGrantId,
                'writer_epoch': 7,
              }
            : null,
      );
      expect(
        await validateNormalCompletionReference(
          db: fixture.store.db,
          state: fixture.state,
          scope: fixture.scope,
          observation: observation,
          reference: reference,
        ),
        isTrue,
      );
      expect(fixture.server.sent, hasLength(1));
      expect(
        await fixture.state.read('ack:${original['event_id']}'),
        originalAck,
      );
    },
  );
  test('A-B-A pending observations cannot reuse an old A receipt', () async {
    await fixture.seed(1);
    await fixture.observe(1, 'A');
    await fixture.drainAll();
    final original =
        (fixture.server.sent.single['events'] as List).single as Map;
    await fixture.observe(1, 'B');
    await fixture.observe(1, 'A');
    final drain = await fixture.collect();
    expect(drain.inputs, hasLength(1));
    await fixture.send(drain);
    final current = (fixture.server.sent.last['events'] as List).single as Map;
    expect(current['event_id'], isNot(original['event_id']));
    expect(
      current['source_revision'],
      greaterThan(original['source_revision'] as int),
    );
  });
  test(
    'completion_ref without original receipt or intact request proof is not completion',
    () async {
      await fixture.seed(1);
      await fixture.observe(1, 'A');
      await fixture.drainAll();
      final observation = (await readNormalObservation(
        fixture.store.db,
        fixture.scope,
        fixture.id(1),
      ))!;
      Future<Map<String, Object?>?> proof() => normalCompletionReference(
        db: fixture.store.db,
        state: fixture.state,
        scope: fixture.scope,
        observation: observation,
      );
      final original = (await proof())!;
      await fixture.state.write(
        fixture.bridge.completionKey(fixture.id(1)),
        original,
      );
      final event = original['origin_event_id'];
      final receipt = (await fixture.state.read('receipt:$event'))!;
      await fixture.state.remove('receipt:$event');
      expect(await proof(), isNull);
      await fixture.state.write('receipt:$event', receipt);
      final tracking = (await fixture.state.read('tracking:$event'))!;
      await fixture.state.write('tracking:$event', {
        ...tracking,
        'request_digest': 'corrupt',
      });
      expect(await proof(), isNull);
      await fixture.state.write('tracking:$event', tracking);
      expect(await proof(), isNotNull);
      await fixture.state.write('rev:${fixture.id(1)}', {
        'max': (original['source_revision'] as int) + 1,
      });
      expect(
        await proof(),
        isNull,
        reason: 'an older normal head is not the current source',
      );
    },
  );
  for (final axis in ['namespace', 'owner', 'local', 'dataset', 'grant']) {
    test('completion cannot cross $axis', () async {
      await fixture.seed(1);
      await fixture.observe(1, 'A');
      await fixture.drainAll();
      final observation = (await readNormalObservation(
        fixture.store.db,
        fixture.scope,
        fixture.id(1),
      ))!;
      final scope = fixture.scope;
      final other = ShareUploadScope(
        projectNamespace: axis == 'namespace'
            ? 'other'
            : scope.projectNamespace,
        ownerId: axis == 'owner' ? 'other' : scope.ownerId,
        datasetKey: axis == 'dataset' ? 'other' : scope.datasetKey,
        localDatasetId: axis == 'local' ? 'other' : scope.localDatasetId,
        consentGrantId: axis == 'grant' ? 'other' : scope.consentGrantId,
      );
      expect(
        await normalCompletionReference(
          db: fixture.store.db,
          state: fixture.state,
          scope: other,
          observation: observation,
        ),
        isNull,
      );
    });
  }
  test(
    'pending save recovery requires exact stored fetch provenance, not just equal content',
    () async {
      await fixture.seed(1);
      final pending = await fixture.observe(1, 'A', saved: false);
      await fixture.personal.update(
        'report_detail_raw',
        {'fetched_at': 'older-observation'},
        where: 'ID=?',
        whereArgs: [fixture.id(1)],
      );
      expect(await fixture.bridge.recoverPending(now: fixture.now), 0);
      expect(
        (await fixture.store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [pending.eventId],
        )).single['personal_save_state'],
        'pending',
      );
      await fixture.personal.update(
        'report_detail_raw',
        {'fetched_at': fixture.now.toIso8601String()},
        where: 'ID=?',
        whereArgs: [fixture.id(1)],
      );
      expect(await fixture.bridge.recoverPending(now: fixture.now), 1);
      expect(
        (await fixture.store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [pending.eventId],
        )).single['personal_save_state'],
        'saved',
      );
    },
  );
  test(
    'a known failed personal save is never inferred successful from matching old bytes',
    () async {
      await fixture.seed(1);
      final pending = await fixture.observe(1, 'A', saved: false);
      await fixture.store.db.update(
        'source_journal',
        {'personal_save_state': 'failed'},
        where: 'event_id=?',
        whereArgs: [pending.eventId],
      );
      expect(await fixture.bridge.recoverPending(now: fixture.now), 0);
      expect(
        (await fixture.store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [pending.eventId],
        )).single['personal_save_state'],
        'failed',
      );
    },
  );
  test(
    'D211: historical campaign receipt is preserved but normal sends once, then never repeats',
    () async {
      await fixture.seed(1);
      await fixture.observe(1, 'A');
      final observation = (await readNormalObservation(
        fixture.store.db,
        fixture.scope,
        fixture.id(1),
      ))!;
      final snapshot = (await fixture.source.load(fixture.id(1))).snapshot!;
      final input = await fixture.bridge.inputFor(fixture.id(1), snapshot);
      final event = {
        ...input,
        'event_id': newUuidV4(),
        'source_revision': 9,
        'metadata': {
          ...(input['metadata'] as Map).cast<String, Object?>(),
          'collection_purpose': 'campaign',
        },
      };
      final signed = await signV3Batch(
        v3Envelope(
          session: wire.issued(),
          events: [event],
          sequence: 1,
          runId: '11111111-1111-4111-8111-111111111111',
          version: '2.7.5',
          trigger: 'manual',
          purpose: 'campaign',
          campaignGeneration: 2,
          manifestVersion: '77777777-7777-4777-8777-777777777777',
        ),
        (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      );
      final ack = await fixture.server.post(
        'community-ingest-v3',
        signed.body,
        compressed: true,
      );
      final response = await fixture.server.post(
        'community-ingest-v3/receipts',
        {
          'event_ids': [event['event_id']],
        },
      );
      final receipt = {
        ...(response['results'] as List).single as Map,
        '_validated': true,
        '_ack_bound': true,
      };
      await fixture.state.write('head:campaign:2:${fixture.id(1)}', {
        'revision': 9,
        'event': event,
      });
      await fixture.state.write('rev:${fixture.id(1)}', {'max': 9});
      await fixture.state.write('observation:${event['event_id']}', {
        'journal_event_id': observation.eventId,
        'journal_revision': observation.revision,
      });
      final tracking = <String, Object?>{
        'purpose': 'campaign',
        'account_id': NormalSourceFixture.owner,
        'dataset_key': fixture.scope.datasetKey,
        'binding': observation.binding,
        'event': event,
        'request_id': signed.body['request_id'],
        'request_digest': v3HashForRequest(signed.body),
        'ack': ack,
      };
      await fixture.state.write('tracking:${event['event_id']}', tracking);
      await fixture.state.write(
        'receipt:${event['event_id']}',
        receipt.cast<String, Object?>(),
      );
      expect(
        await normalCompletionReference(
          db: fixture.store.db,
          state: fixture.state,
          scope: fixture.scope,
          observation: observation,
        ),
        isNull,
      );
      await fixture.send(await fixture.collect());
      await fixture.send(await fixture.collect());
      expect(
        fixture.server.sent.where((body) => body['purpose'] == 'upload'),
        hasLength(1),
      );
      expect(
        await fixture.state.read('tracking:${event['event_id']}'),
        tracking,
      );
      expect(await fixture.state.read('receipt:${event['event_id']}'), receipt);
    },
  );
}
