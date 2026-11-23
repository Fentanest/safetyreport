import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/normal_capture_bridge.dart';
import 'dart:convert';
import 'package:safetyreport/community/community_store.dart' show newUuidV4;
import 'dart:typed_data';
import 'package:safetyreport/community/v3/wire.dart';
import 'upload_test.dart' as wire;
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/v3/recovery_frozen_snapshot.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'normal_source_fixture.dart';

class _TraceServer extends wire.Api {
  final calls = <({String route, Map<String, Object?> body})>[];
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) {
    calls.add((route: route, body: body));
    return super.post(route, body, compressed: compressed);
  }
}

class _InvalidProtocolReply extends wire.Api {
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (!route.endsWith('/receipts')) {
      sent.add(body);
      throw const FormatException('response_invalid');
    }
    return super.post(route, body, compressed: compressed);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture fixture;
  setUp(() async {
    fixture = NormalSourceFixture();
    await fixture.open();
  });
  tearDown(() async => fixture.close());

  test(
    'readonly actual normal pipeline keeps capture link and handoff references coherent without HTTP or mutation',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      await fixture.seed(1);
      await fixture.observe(1, 'new');
      await fixture.drainAll();
      final before = await fixture.store.db.query('v3_client_state'),
          queue = await fixture.store.db.query('v3_source_queue'),
          sent = fixture.server.sent.length;
      final snapshot = await inspectRecoveryFrozenSnapshot(fixture.store.db);
      expect(
        snapshot.disposition,
        RecoveryFrozenDisposition.coherent,
        reason: snapshot.issues.map((e) => e.code).join(','),
      );
      expect(await fixture.store.db.query('v3_client_state'), before);
      expect(await fixture.store.db.query('v3_source_queue'), queue);
      expect(fixture.server.sent.length, sent);
    },
  );

  test(
    'readonly actual invalid-response wait preserves exact body and remoteUnknown obligation',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      await fixture.seed(1);
      await fixture.observe(1, 'new');
      fixture.server = _InvalidProtocolReply();
      await fixture.send(await fixture.collect());
      expect(fixture.server.sent.length, 1);
      final before = await fixture.store.db.query('v3_client_state');
      final snapshot = await inspectRecoveryFrozenSnapshot(fixture.store.db);
      expect(
        snapshot.disposition,
        RecoveryFrozenDisposition.remoteUnknown,
        reason: snapshot.issues.map((e) => e.code).join(','),
      );
      expect(await fixture.store.db.query('v3_client_state'), before);
      expect(fixture.server.sent.length, 1);
    },
  );

  test(
    'readonly real capture retry preserves known journal obligation when private raw is temporarily absent',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      await fixture.seed(1);
      await fixture.observe(1, 'new');
      await fixture.personal.delete(
        'report_detail_raw',
        where: 'ID=?',
        whereArgs: [fixture.id(1)],
      );
      expect(await fixture.bridge.link(), 0);
      expect(
        await fixture.state.entries(fixture.bridge.retryPrefix),
        isNotEmpty,
      );
      final before = await fixture.store.db.query('v3_client_state');
      final snapshot = await inspectRecoveryFrozenSnapshot(fixture.store.db);
      expect(
        snapshot.disposition,
        RecoveryFrozenDisposition.coherent,
        reason: snapshot.issues.map((e) => e.code).join(','),
      );
      expect(fixture.server.sent, isEmpty);
      expect(await fixture.store.db.query('v3_client_state'), before);
    },
  );

  test(
    '41: the changed last report is in the NEXT HTTP with its exact new hashes',
    () async {
      final phaseClock = Stopwatch()..start();
      await fixture.seed(41);
      final seedMs = phaseClock.elapsedMilliseconds;
      for (var index = 1; index <= 41; index++) {
        await fixture.observe(index, 'old');
      }
      final observeMs = phaseClock.elapsedMilliseconds - seedMs;
      await fixture.drainAll();
      final drainMs = phaseClock.elapsedMilliseconds - seedMs - observeMs;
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
      // ignore: avoid_print
      print(
        '41 phases seed=$seedMs observe=$observeMs drain=$drainMs changed=${phaseClock.elapsedMilliseconds - seedMs - observeMs - drainMs} total=${phaseClock.elapsedMilliseconds}ms',
      );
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
  test(
    'real bridge: fresh B leads old binding C, and C current alias closes by original receipt only',
    () async {
      final server = _TraceServer()..receiptState = 'published';
      fixture.server = server;
      await fixture.seed(2);
      await fixture.observe(1, 'C');
      server.lose = true;
      await expectLater(
        fixture.send(await fixture.collect()),
        throwsA(isA<Exception>()),
      );
      server.lose = false;
      final original = (await fixture.state.entries('batch:')).values.single;
      final bytes = jsonEncode(original),
          oldId =
              ((original['events'] as List).single as Map)['event_id']
                  as String;
      fixture.context = {
        ...fixture.context,
        'connection_id': '77777777-7777-4777-8777-777777777777',
        'writer_epoch': 8,
      };
      await fixture.bind();
      await fixture.observe(2, 'new-B');
      server.calls.clear();
      final drain = await fixture.collect();
      expect(drain.inputs.first['source_report_id'], fixture.id(2));
      await fixture.send(drain);
      expect(server.calls.first.route, 'community-ingest-v3');
      expect(
        ((server.calls.first.body['events'] as List).single
            as Map)['source_report_id'],
        fixture.id(2),
      );
      final originalBridge = fixture.bridge;
      final protected = NormalCaptureBridge(
        queue: originalBridge.queue,
        source: originalBridge.source,
        state: originalBridge.state,
        stateIn: originalBridge.stateIn,
        scope: originalBridge.scope,
        context: originalBridge.context,
        sharing: originalBridge.sharing,
        reuploadRequiredSourceKeys: {v3SourceKey(fixture.id(1))},
      );
      expect(
        await protected.recoverCompletionAliases(),
        0,
        reason: 'binding recovery cannot clear an owed reupload',
      );
      expect(
        await fixture.queue.pendingActionableCount(
          fixture.now.millisecondsSinceEpoch,
        ),
        1,
      );
      final next = await fixture.collect();
      expect(next.inputs, isEmpty);
      expect(
        await fixture.queue.pendingActionableCount(
          fixture.now.millisecondsSinceEpoch,
        ),
        0,
      );
      expect(server.sent, hasLength(2));
      expect(jsonEncode(await fixture.state.read('batch:$oldId')), bytes);
      expect(await fixture.state.read('ack:$oldId'), isNull);
      expect(
        await fixture.state.read(fixture.bridge.completionKey(fixture.id(1))),
        isNotNull,
      );
      expect(
        (await fixture.state.read('head:${fixture.id(1)}'))!['event'],
        containsPair('event_id', oldId),
      );
      FlutterSecureStorage.setMockInitialValues({});
      final frozenRows = await fixture.store.db.query('v3_client_state'),
          http = server.calls.length;
      final recoveredSnapshot = await inspectRecoveryFrozenSnapshot(
        fixture.store.db,
      );
      expect(
        recoveredSnapshot.disposition,
        RecoveryFrozenDisposition.coherent,
        reason: recoveredSnapshot.issues.map((e) => e.code).join(','),
      );
      expect(await fixture.store.db.query('v3_client_state'), frozenRows);
      expect(server.calls.length, http);
    },
  );
  for (final cut in ['journal', 'mark']) {
    test(
      'real reparse $cut record failure is explicit; private commit witness recovers exact pending without government fetch',
      () async {
        DbOptimize.resetForTest();
        addTearDown(DbOptimize.resetForTest);
        await fixture.seed(1);
        await fixture.observe(1, 'original');
        await fixture.store.setMeta('db_incarnation', 'reparse-pump-db');
        await fixture.store.setMeta(
          localCaptureOriginMetaKey,
          jsonEncode({
            'owner_id': fixture.scope.ownerId,
            'grant_id': fixture.scope.consentGrantId,
            'dataset_key': fixture.scope.datasetKey,
            'local_dataset_id': fixture.scope.localDatasetId,
            'db_incarnation': 'reparse-pump-db',
            'contributor_fingerprint':
                fixture.context['contributor_fingerprint'],
            'connection_id': fixture.context['connection_id'],
            'writer_epoch': 7,
            'revocation_revision': 0,
          }),
        );
        final sharing = SharingStatusService(
          store: fixture.store,
          serverCheck: () async => SharingServerDecision.allowed,
        );
        final before = (await fixture.personal.query(
          'reports',
          where: 'ID=?',
          whereArgs: [fixture.id(1)],
        )).single;
        final report = Report.fromJson(before);
        if (cut == 'journal') {
          await fixture.store.db.execute(
            "CREATE TRIGGER cut_reparse BEFORE INSERT ON source_journal WHEN NEW.capture_trigger='reparse' BEGIN SELECT RAISE(ABORT,'synthetic journal error'); END",
          );
        } else {
          await fixture.store.db.execute(
            "CREATE TRIGGER cut_reparse BEFORE UPDATE OF personal_save_state ON source_journal WHEN OLD.capture_trigger='reparse' AND NEW.personal_save_state='saved' BEGIN SELECT RAISE(ABORT,'synthetic mark error'); END",
          );
        }
        Future<bool> save() => DbOptimize.saveReparsed(
          report,
          'after-parser-entry',
          'other',
          openStore: () async => fixture.store,
          projectNamespace: fixture.scope.projectNamespace,
          sharing: sharing,
        );
        await expectLater(
          save(),
          throwsA(
            isA<SaveTransient>().having(
              (e) => e.personalSaved,
              'actual private commit',
              cut == 'mark',
            ),
          ),
        );
        final current = (await fixture.personal.query(
          'reports',
          where: 'ID=?',
          whereArgs: [fixture.id(1)],
        )).single;
        expect(
          current['entry_value'],
          cut == 'mark' ? 'after-parser-entry' : before['entry_value'],
        );
        await fixture.store.db.execute('DROP TRIGGER cut_reparse');
        if (cut == 'mark') {
          expect(await fixture.bridge.recoverPending(now: fixture.now), 1);
        } else {
          await save();
        }
        final latest = (await fixture.store.db.query(
          'source_journal',
          orderBy: 'source_revision DESC',
          limit: 1,
        )).single;
        expect(latest['personal_save_state'], 'saved');
        expect(latest['consent_grant_id'], fixture.scope.consentGrantId);
        await fixture.send(await fixture.collect());
        expect(fixture.server.sent, hasLength(1));
        expect(
          ((fixture.server.sent.single['events'] as List).single
              as Map)['supplement_sha256'],
          (await fixture.source.load(
            fixture.id(1),
          )).snapshot!['supplement_sha256'],
        );
      },
    );
  }
  test(
    'bounded journal admission reserves the oldest unlinked source beside newest saved changes',
    () async {
      await fixture.seed(60);
      for (var i = 1; i <= 60; i++) {
        await fixture.observe(i, 'current-$i');
      }
      final page = await fixture.bridge.candidates(
        limit: 20,
        nowMs: fixture.now.millisecondsSinceEpoch,
      );
      expect(page, hasLength(20));
      expect(page.first['source_report_id'], fixture.id(60));
      expect(page.take(19).map((r) => r['source_report_id']), [
        for (var i = 60; i >= 42; i--) fixture.id(i),
      ]);
      expect(
        page.last['source_report_id'],
        fixture.id(1),
        reason: 'continuous new saves cannot starve already owed history',
      );
      expect(
        await fixture.bridge.candidates(
          limit: 1,
          nowMs: fixture.now.millisecondsSinceEpoch,
        ),
        hasLength(1),
      );
    },
  );
}
