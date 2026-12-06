import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart' show rawCanonicalHash;
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_due.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../fake_account.dart';
import 'normal_source_fixture.dart';
import 'panel_backlog_fixture.dart';
import 'upload_test.dart' as wire;

class _Auth extends StubAuthService {
  @override
  Future<String?> sessionUserId() async => NormalSourceFixture.owner;
}

class _Superseded extends wire.Api {
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    final result = await super.post(route, body, compressed: compressed);
    if (!route.endsWith('/receipts')) {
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
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    final previous = CommunityAuthService.instance;
    CommunityAuthService.instance = _Auth();
    addTearDown(() => CommunityAuthService.instance = previous);
    await f.seed(1);
  });
  tearDown(() => f.close());

  Future<NormalUploadBacklog> backlog() => readNormalUploadBacklog(
    db: f.store.db,
    namespace: f.scope.projectNamespace,
    local: f.scope.localDatasetId,
    owner: f.scope.ownerId,
    context: f.context,
  );

  Future<String> capture(String title, {String? cause}) async {
    await f.personal.update(
      'reports',
      {'신고명': title, '별점사유': ?cause},
      where: 'ID=?',
      whereArgs: [f.id(1)],
    );
    return (await f.observe(
      1,
      'same raw text',
      trigger: 'raw_backfill:fixture',
    )).eventId!;
  }

  Future<Map<String, Object?>> journal(String id) async =>
      (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [id],
      )).single;

  Future<String> backfillReceipt(String id) async {
    final backend = RawBackfillRuntimeBackend(
      f.store,
      () => true,
      slice: const Duration(minutes: 1),
      sharing: f.sharing,
      projectNamespaceOverride: f.scope.projectNamespace,
    );
    await backend.scope();
    return backend.receipt(f.id(1), id);
  }

  for (final (name, value, different) in [
    ('newline', 'before\nafter', true),
    ('tab', 'before\tafter', true),
    ('carriage return', 'before\rafter', true),
    ('plain text', 'before after', false),
    ('literal backslash', r'before\nafter', false),
  ]) {
    test(
      '$name supplement keeps the saved journal witness through V3 and backfill',
      () async {
        final id = await capture(value, cause: value);
        final original = await journal(id);
        final legacy =
            (jsonDecode(original['raw_event_json']! as String)
                as Map)['supplement_sha256'];
        final drain = await f.collect();
        final wireHash = drain.inputs.single['supplement_sha256'];
        expect(wireHash, different ? isNot(legacy) : legacy);
        expect(wireHash, v3Hash(drain.inputs.single['supplement']));
        final result = await f.send(drain);
        expect(result['acked'], 1);
        final witness = await f.state.read(
          'observation:${result.settlements.single.eventId}',
        );
        expect(witness, containsPair('journal_event_id', id));
        expect(
          witness,
          containsPair('journal_revision', original['source_revision']),
        );
        expect(witness, containsPair('supplement_sha256', wireHash));
        expect(await journal(id), original);
        expect(await backfillReceipt(id), 'stored');
        final status = await backlog();
        expect(
          (status.pending, status.completed, status.unconfirmed),
          (0, 1, 0),
        );
      },
    );
  }

  Future<({String journalId, String eventId, String itemId})>
  sendLikeOldRelease({String text = 'first\nsecond'}) async {
    final id = await capture(text);
    final drain = await f.collect();
    final item = drain.observations.single.itemId;
    final result = await f.send(drain, journalEvidence: (_) async => null);
    final event = result.settlements.single.eventId;
    expect(
      await f.state.read('observation:$event'),
      isNot(contains('journal_event_id')),
    );
    final linkKey = '${f.bridge.linkPrefix}$id';
    final link = (await f.state.read(linkKey))!..remove('wire_hash_checked');
    await f.state.write(linkKey, link);
    return (journalId: id, eventId: event, itemId: item);
  }

  test(
    'a closed old item without control characters links its original receipt',
    () async {
      // D541: the old-release check must no longer depend on control characters
      // in the stored supplement. A plain answer links exactly like an escaped one.
      final old = await sendLikeOldRelease(text: 'plain old answer');
      final original = await journal(old.journalId);
      final wake = await normalJournalNextDue(
        db: f.store.db,
        scope: f.scope,
        context: f.context,
        now: f.now,
      );
      expect(wake?.millisecondsSinceEpoch, f.now.millisecondsSinceEpoch);
      expect((await f.collect()).inputs, isEmpty);
      expect(f.server.sent, hasLength(1));
      final status = await backlog();
      expect((status.completed, status.pending), (1, 0));
      expect(
        await f.state.read(f.bridge.completionKey(f.id(1))),
        containsPair('origin_event_id', old.eventId),
      );
      expect(await journal(old.journalId), original);
    },
  );

  test(
    'a closed old item links its original receipt without replay or rewriting evidence',
    () async {
      final old = await sendLikeOldRelease();
      final original = await journal(old.journalId);
      final keys = [
        for (final kind in ['observation', 'tracking', 'ack', 'receipt'])
          '$kind:${old.eventId}',
      ];
      final evidence = {for (final key in keys) key: await f.state.read(key)};
      final wake = await normalJournalNextDue(
        db: f.store.db,
        scope: f.scope,
        context: f.context,
        now: f.now,
      );
      expect(wake?.millisecondsSinceEpoch, f.now.millisecondsSinceEpoch);
      expect((await f.collect()).inputs, isEmpty);
      expect(f.server.sent, hasLength(1));
      final status = await backlog();
      expect((status.pending, status.completed, status.unconfirmed), (0, 1, 0));
      expect(await backfillReceipt(old.journalId), 'stored');
      expect(
        await f.state.read(f.bridge.completionKey(f.id(1))),
        containsPair('origin_event_id', old.eventId),
      );
      expect({for (final key in keys) key: await f.state.read(key)}, evidence);
      expect(await journal(old.journalId), original);
      expect(
        await normalJournalNextDue(
          db: f.store.db,
          scope: f.scope,
          context: f.context,
          now: f.now,
        ),
        isNull,
      );
    },
  );

  test('an old receipt cannot complete a journal with a mismatched stored supplement hash', () async {
    final old = await sendLikeOldRelease();
    final original = await journal(old.journalId);
    final raw = jsonDecode(original['raw_event_json']! as String) as Map;
    final unrelatedHash = rawCanonicalHash({'title': 'different content'});
    expect(unrelatedHash, isNot(raw['supplement_sha256']));
    expect(unrelatedHash, isNot(v3Hash(raw['supplement'])));
    await f.store.db.update(
      'source_journal',
      {
        'raw_event_json': jsonEncode({
          ...raw,
          'supplement_sha256': unrelatedHash,
        }),
      },
      where: 'event_id=?',
      whereArgs: [old.journalId],
    );

    final observation = (await readNormalObservation(
      f.store.db,
      f.scope,
      f.id(1),
    ))!;
    expect(observation.eventId, old.journalId);
    expect(observation.supplementSha, unrelatedHash);
    expect(observation.alternateWireSupplementSha, isNull);
    expect((await backlog()).completed, 0);
    expect(
      await normalCompletionReference(
        db: f.store.db,
        state: f.state,
        scope: f.scope,
        observation: observation,
      ),
      isNull,
    );
    expect(await f.state.read(f.bridge.completionKey(f.id(1))), isNull);
    expect(await backfillReceipt(old.journalId), isNot('stored'));
  });

  test(
    'a page only shares a supplement hash for identical bytes and digest',
    () async {
      await seedPanelBacklog(f, 3, realisticCompletedCount: 3);
      Future<void> replace(int index, Map<String, Object?> changes) async {
        final eventId = 'panel-journal-$index';
        final row = await journal(eventId);
        final raw = jsonDecode(row['raw_event_json']! as String) as Map;
        await f.store.db.update(
          'source_journal',
          {
            'raw_event_json': jsonEncode({...raw, ...changes}),
          },
          where: 'event_id=?',
          whereArgs: [eventId],
        );
      }

      expect((await backlog()).completed, 3);
      await replace(1, {
        'supplement': {'result': 'changed body\nsecond line'},
      });
      await replace(2, {
        'supplement_sha256': rawCanonicalHash({'result': 'other'}),
      });
      final changed = await backlog();
      expect((changed.completed, changed.pending), (1, 2));
    },
  );

  test(
    'an old mismatched handoff requeues and sends a new witnessed event',
    () async {
      final old = await sendLikeOldRelease();
      final key =
          'handoff:${old.eventId}:${v3Hash(f.queue.scope)}:${old.itemId}';
      final handoff = (await f.state.read(key))!;
      await f.state.write(key, {...handoff, 'identity': '0' * 64});
      expect((await backlog()).pending, 1);
      final retry = await f.collect();
      expect(retry.inputs, hasLength(1));
      expect(retry.observations.single.itemId, isNot(old.itemId));
      final sent = await f.send(retry);
      final event = sent.settlements.single.eventId;
      expect(event, isNot(old.eventId));
      expect(
        await f.state.read('observation:$event'),
        containsPair('journal_event_id', old.journalId),
      );
      expect((await backlog()).completed, 1);
      expect(f.server.sent, hasLength(2));
    },
  );

  test(
    'a closed superseded result stays unconfirmed and is not resent',
    () async {
      f.server = _Superseded();
      final old = await sendLikeOldRelease();
      expect((await f.collect()).inputs, isEmpty);
      final status = await backlog();
      expect((status.pending, status.completed, status.unconfirmed), (0, 0, 1));
      expect(await backfillReceipt(old.journalId), 'pending');
      expect(f.server.sent, hasLength(1));
    },
  );
}
