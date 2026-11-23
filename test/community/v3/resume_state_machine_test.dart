import 'dart:io';
import 'dart:convert';
import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'upload_test.dart' as f;
import 'resume_review_regression_test.dart' as fx;

void main() {
  sqfliteFfiInit();
  late Directory dir;
  late Database db;
  late SqlV3State state;
  late fx.ProbeApi api;
  late DateTime tick;
  V3Upload worker({Map<String, Object?> binding = fx.binding}) => V3Upload(
    api: api,
    state: state,
    session: () async => f.issued(overrides: binding),
    sequence: (_) async => 1,
    sign: (_) async => fx.der(),
    current: () async => true,
    runId: () async => 'run',
    now: () => tick,
  );
  V3QueueObservation observation(String item, Map<String, Object?> a) =>
      V3QueueObservation(
        scope: 'qscope',
        itemId: item,
        identity: v3SourceIdentity(
          sourceId: a['source_report_id'] as String,
          state: 'ready',
          rawSha256: (a['raw'] as Map)['sha256'],
          supplementSha256: a['supplement_sha256'],
        ),
        sourceId: a['source_report_id'] as String,
        state: 'ready',
      );
  Future<V3UploadResult> run(
    List<Map<String, Object?>> inputs, {
    List<V3QueueObservation> obs = const [],
    Map<String, Object?> binding = fx.binding,
  }) => worker(binding: binding).run(
    inputs: inputs,
    observations: obs,
    version: '2.7.0',
    trigger: 'manual',
    datasetKey: 'a' * 64,
    binding: binding,
    accountId: '33333333-3333-4333-8333-333333333333',
  );
  Future<void> reopen() async {
    await db.close();
    db = await databaseFactoryFfi.openDatabase('${dir.path}/probe.db');
    state = SqlV3State(db, 'scope');
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('astra-m1c13-');
    db = await databaseFactoryFfi.openDatabase('${dir.path}/probe.db');
    state = SqlV3State(db, 'scope');
    await state.initialize();
    api = fx.ProbeApi()..receiptState = 'published';
    tick = DateTime.utc(2026, 11, 2);
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });
  test(
    'same intent new queue UUID after reopen keeps event and adds no HTTP',
    () async {
      final a = f.input('same');
      final first = await run([a], obs: [observation('old', a)]);
      final id = first.settlements.single.eventId;
      final sends = api.sent.length;
      await reopen();
      final next = await run([a], obs: [observation('new', a)]);
      expect(next.settlements.single.eventId, id);
      expect(api.sent.length, sends);
      expect(next.unsettled, isEmpty);
    },
  );
  test('intent_item write crash reopens to same event before any send', () async {
    final a = f.input('crash');
    final obs = observation('same-item', a);
    await db.execute(
      "CREATE TRIGGER fail_link BEFORE INSERT ON v3_client_state WHEN substr(NEW.key,1,12)='intent_item:' BEGIN SELECT RAISE(FAIL,'synthetic'); END",
    );
    await expectLater(run([a], obs: [obs]), throwsA(isA<V3StorageWait>()));
    expect(api.sent, isEmpty);
    final id = ((await state.read('head:crash'))!['event'] as Map)['event_id'];
    expect(await state.entries('intent_item:'), isEmpty);
    await reopen();
    await db.execute('DROP TRIGGER fail_link');
    await state.remove('retry');
    final result = await run([a], obs: [obs]);
    expect(result.settlements.single.eventId, id);
    expect(api.sent, hasLength(1));
  });
  test(
    'same-grant binding recovery settles original request without replacement or fake ACK',
    () async {
      final a = f.input('supersede');
      final obs = observation('same-item', a);
      api.lose = true;
      await expectLater(run([a], obs: [obs]), throwsA(isA<Exception>()));
      final old =
          ((await state.read('head:supersede'))!['event'] as Map)['event_id'];
      api.lose = false;
      final result = await run(
        [a],
        obs: [obs],
        binding: {...fx.binding, 'writer_epoch': 8},
      );
      expect(await state.read('superseded:$old'), isNull);
      expect(result.settlements.single.eventId, old);
      expect(result.settlements.single.reference, 'binding_recovery:$old');
      expect(await state.read('ack:$old'), isNull);
      expect((await state.read('batch:$old'))!['writer_epoch'], 7);
      expect(
        api.sent,
        hasLength(1),
        reason: 'original received request is not posted again',
      );
    },
  );
  test('fix2_repair_survives_normalization_and_upload', () async {
    final a = f.input('repair');
    final obs = observation('old-item', a);
    var queue = V3SourceQueue(db, obs.scope, current: (_) async => true);
    await queue.initialize();
    await db.insert('v3_source_queue', {
      'scope': obs.scope,
      'item_id': obs.itemId,
      'source_id': obs.sourceId,
      'identity': obs.identity,
      'source_state': 'ready',
    });
    api.badAck = true;
    final q = await run([a], obs: [obs]);
    final id = q.settlements.single.eventId;
    await queue.acknowledgeSettlements(q.settlements, state: state);
    expect(await repairQuarantined(state, id), true);
    expect(await state.entries('qguard:'), isEmpty);
    expect(await queue.reawakenRepair(state, id), 1);
    await reopen();
    queue = V3SourceQueue(db, obs.scope, current: (_) async => true);
    final row = (await queue.pending()).single;
    final next = V3QueueObservation(
      scope: obs.scope,
      itemId: row['item_id'] as String,
      identity: row['identity'] as String,
      sourceId: row['source_id'] as String,
      state: 'ready',
    );
    api.badAck = false;
    final before = api.sent.length;
    final result = await run([a], obs: [next]);

    expect(
      api.sent.length,
      before + 1,
      reason:
          'explicit repair must permit a new intent rather than recreate its removed guard',
    );
    expect(result.settlements.single.eventId, isNot(id));
    expect(await state.read('quarantined:$id'), isNotNull);
  });
  test('fix2_cached_finalize_precedes_fresh_selection', () async {
    final a = f.input('headless');
    final obs = observation('same-item', a);
    api.lose = true;
    await expectLater(run([a], obs: [obs]), throwsA(isA<Exception>()));
    api.lose = false;
    final old =
        ((await state.read('head:headless'))!['event'] as Map)['event_id'];
    final body = (await state.read('batch:$old'))!;
    await state.write(
      'ack:$old',
      await api.post('community-ingest-v3', body, compressed: true),
    );
    await state.remove('head:headless');
    await reopen();
    final before = api.sent.length;
    final result = await run([a], obs: [obs]);
    final newHead = (await state.read('head:headless'))?['event'] as Map?;
    expect(newHead?['event_id'], anyOf(isNull, old));
    final due = await v3NextDue(state, now: tick);
    expect(due, isNull);
    await run([]);
    final againDue = await v3NextDue(state, now: tick);

    expect(api.sent.length, before);
    expect(result.settlements.single.eventId, old);
    expect(
      againDue,
      isNull,
      reason:
          'fully delivered/published intent must not schedule forever on an orphan fresh head',
    );
  });
  test('fix2_late_older_quarantine_cannot_lower_guard', () async {
    final a = f.input('guard-order');
    V3Upload lane(int journal) => V3Upload(
      api: api,
      state: state,
      session: () async => f.issued(),
      sequence: (_) async => 1,
      sign: (_) async => fx.der(),
      current: () async => true,
      runId: () async => 'run',
      now: () => tick,
      journalEvidence: (input) async => {
        'journal_revision': journal,
        'journal_event_id': 'j$journal',
        'raw_sha256': (input['raw'] as Map)['sha256'],
        'supplement_sha256': input['supplement_sha256'],
      },
    );
    final old = await lane(10).event(a, binding: fx.binding);
    await lane(11).event(f.input('guard-order', 30), binding: fx.binding);
    tick = tick.add(const Duration(hours: 1));
    final newer = await lane(21).event(a, binding: fx.binding);
    Future<void> mark(Map<String, Object?> e) async => quarantineEntry(
      state,
      keyId: e['event_id'] as String,
      body: {
        'events': [e],
        ...fx.binding,
      },
      reason: 'definitive_reject',
      sourceReportId: 'guard-order',
      rawSha256: (a['raw'] as Map)['sha256'],
      supplementSha256: a['supplement_sha256'],
      connectionId: fx.binding['connection_id'],
      consentGrantId: fx.binding['consent_grant_id'],
      writerEpoch: 7,
      quarantinedAtMs: tick.millisecondsSinceEpoch,
      observation: await state.read('observation:${e['event_id']}'),
    );
    await mark(newer);
    tick = tick.add(const Duration(minutes: 1));
    await mark(old);
    await state.remove('head:guard-order');
    await reopen();
    final g = (await state.entries('qguard:')).values.single;
    expect(g['campaign_generation'], isNull);
    expect(g['source_revision'], 3);
    expect(g['journal_revision'], 21);

    await expectLater(
      lane(22).event(a, binding: fx.binding),
      throwsA(predicate((e) => e is StateError && e.message == 'quarantined')),
      reason:
          'a later clock or journal number alone cannot release a normal guard',
    );
    // A new attested DIFFERENT observation after both quarantines permits a
    // fresh A intent. Journal/generation inflation cannot substitute for it.
    tick = tick.add(const Duration(minutes: 1));
    final different = await run([f.input('guard-order', 40)]);
    expect(different['published'], 1);
    expect(api.sent, hasLength(1));
    final allowed = await lane(22).event(a, binding: fx.binding);
    expect(allowed['source_revision'], 5);
    expect(allowed['event_id'], isNot(newer['event_id']));
    expect(await state.read('quarantined:${old['event_id']}'), isNotNull);
    expect(await state.read('quarantined:${newer['event_id']}'), isNotNull);
    expect((await state.entries('qguard:')).values.single['intent_count'], 2);
  });
  // D59: M6 timing-risk measured 48s at VM load 67–79 (about 17s is a CI
  // estimate, not a CI measurement). These 48 SQLite transition sequences
  // verify invariants; preserve every sequence/assertion with 3min headroom.
  test('fix2_seeded_guard_sequences_check_every_transition', () async {
    const seed = 0x4d314332;
    final random = Random(seed);
    final curated = <List<String>>[
      ['q0', 'q1', 'q2'],
      ['q0', 'q2', 'q1'],
      ['q1', 'q0', 'q2'],
      ['q1', 'q2', 'q0'],
      ['q2', 'q0', 'q1'],
      ['q2', 'q1', 'q0'],
      ['q0', 'repair0', 'replay0', 'reopen'],
      ['q2', 'q0', 'repair2', 'reopen', 'replay0'],
      ['q2', 'repair2', 'reopen', 'replay2'],
      ['q0', 'q2', 'repair0', 'replay0', 'reopen'],
      ['q2', 'q1', 'reopen', 'repair1', 'replay1'],
      ['q0', 'repair0', 'q2', 'legacy_reopen', 'replay0'],
    ];
    for (var index = 0; index < 48; index++) {
      await db.close();
      final path = '${dir.path}/guard-$index.db';
      db = await databaseFactoryFfi.openDatabase(path);
      state = SqlV3State(db, 'scope');
      await state.initialize();
      tick = DateTime.utc(2026, 11, 2);
      final input = f.input('model-guard');
      V3Upload lane(int journal) => V3Upload(
        api: api,
        state: state,
        session: () async => f.issued(),
        sequence: (_) async => 1,
        sign: (_) async => fx.der(),
        current: () async => true,
        runId: () async => 'run',
        now: () => tick,
        journalEvidence: (e) async => {
          'journal_revision': journal,
          'journal_event_id': 'j$journal',
          'raw_sha256': (e['raw'] as Map)['sha256'],
          'supplement_sha256': e['supplement_sha256'],
        },
      );
      final events = <Map<String, Object?>>[];
      events.add(
        await lane(10).event(input, binding: fx.binding),
      ); // wire 1 != journal 10
      await lane(11).event(f.input('model-guard', 30), binding: fx.binding);
      events.add(
        await lane(21).event(input, binding: fx.binding),
      ); // wire 3 != journal 21
      await lane(22).event(f.input('model-guard', 40), binding: fx.binding);
      events.add(
        await lane(32).event(input, binding: fx.binding),
      ); // wire 5 != journal 32
      const journalRevisions = [10, 21, 32];
      for (final key in (await state.entries('head:')).keys) {
        await state.remove(key);
      }
      final ids = events.map((e) => e['event_id'] as String).toList();
      final birthObservations = await state.entries('observation:');
      final q = <int>{}, repaired = <int>{};
      final markedAt = <int, int>{};
      final evidence = <int, Map<String, Object?>>{};
      final trace = <String>[];
      final length = index < curated.length
          ? curated[index].length
          : 3 + random.nextInt(3);
      for (var step = 0; step < length; step++) {
        final choices = <String>[
          'reopen',
          for (var i = 0; i < 3; i++)
            if (!q.contains(i)) 'q$i' else ...['replay$i', 'repair$i'],
        ];
        final op = index < curated.length
            ? curated[index][step]
            : choices[random.nextInt(choices.length)];
        trace.add(op);
        tick = tick.add(const Duration(minutes: 1));
        if (op == 'reopen') {
          await db.close();
          db = await databaseFactoryFfi.openDatabase(path);
          state = SqlV3State(db, 'scope');
        } else if (op == 'legacy_reopen') {
          final legacyKey = quarantineGuardKey(
            sourceReportId: 'model-guard',
            rawSha256: (input['raw'] as Map)['sha256'],
            supplementSha256: input['supplement_sha256'],
            connectionId: fx.binding['connection_id'],
            consentGrantId: fx.binding['consent_grant_id'],
            writerEpoch: 7,
          );
          for (final key in (await state.entries(
            v3IntentPrefix(legacyKey),
          )).keys) {
            await state.remove(key);
          }
          await state.remove(legacyKey);
          await db.close();
          db = await databaseFactoryFfi.openDatabase(path);
          state = SqlV3State(db, 'scope');
          await run(
            [],
          ); // marker-only import must recover U but not repaired e0
        } else {
          final i = int.parse(op.substring(op.length - 1));
          if (op.startsWith('repair')) {
            await repairQuarantined(state, ids[i]);
            repaired.add(i);
          } else {
            await quarantineEntry(
              state,
              keyId: ids[i],
              body: {
                'request_id': 'q-${ids[i]}',
                'events': [events[i]],
                ...fx.binding,
                'attempt': step,
              },
              reason: 'model',
              sourceReportId: 'model-guard',
              rawSha256: (input['raw'] as Map)['sha256'],
              supplementSha256: input['supplement_sha256'],
              connectionId: fx.binding['connection_id'],
              consentGrantId: fx.binding['consent_grant_id'],
              writerEpoch: 7,
              quarantinedAtMs: tick.millisecondsSinceEpoch,
              observation: await state.read('observation:${ids[i]}'),
            );
            if (q.add(i)) {
              markedAt[i] = tick.millisecondsSinceEpoch;
              evidence[i] = (await state.read('qbatch:${ids[i]}'))!;
            }
          }
        }
        final why =
            'seed=$seed sequence=$index step=$step trace=${trace.join('>')}';
        final active = q.difference(repaired);
        final key = quarantineGuardKey(
          sourceReportId: 'model-guard',
          rawSha256: (input['raw'] as Map)['sha256'],
          supplementSha256: input['supplement_sha256'],
          connectionId: fx.binding['connection_id'],
          consentGrantId: fx.binding['consent_grant_id'],
          writerEpoch: 7,
        );
        final stored = (await state.entries(v3IntentPrefix(key))).values;
        expect(stored.map((e) => e['quarantined_event_id']).toSet(), {
          for (final i in active) ids[i],
        }, reason: 'I2/I3 $why');
        for (final i in q) {
          expect(
            await state.read('quarantined:${ids[i]}'),
            isNotNull,
            reason: 'I1 $why',
          );
          expect(
            await state.read('qbatch:${ids[i]}'),
            evidence[i],
            reason: 'I1 no-replace $why',
          );
        }
        for (final i in repaired) {
          expect(
            await state.read('repair:${ids[i]}'),
            isNotNull,
            reason: 'I3 $why',
          );
        }
        final guard = await state.read(key);
        if (active.isEmpty) {
          expect(guard, isNull, reason: 'I3 $why');
        } else {
          expect(guard!['intent_count'], active.length, reason: 'I2 $why');
          expect(
            guard['source_revision'],
            active.map((i) => events[i]['source_revision'] as int).reduce(max),
            reason: 'I2 wire $why',
          );
          expect(
            guard['journal_revision'],
            active.map((i) => journalRevisions[i]).reduce(max),
            reason: 'I2 journal $why',
          );
          expect(
            guard['campaign_generation'],
            isNull,
            reason: 'I2 generation $why',
          );
          expect(
            guard['quarantined_at_ms'],
            active.map((i) => markedAt[i]!).reduce(max),
            reason: 'I2 time $why',
          );
          for (final i in active) {
            final before = jsonEncode(await state.entries(''));
            await expectLater(
              lane(journalRevisions[i]).event(input, binding: fx.binding),
              throwsA(
                predicate((e) => e is StateError && e.message == 'quarantined'),
              ),
              reason: 'I2 per-intent=$i $why',
            );
            expect(
              jsonEncode(await state.entries('')),
              before,
              reason: 'I2/I4 blocked selection $why',
            );
          }
        }
        expect(
          await state.entries('observation:'),
          birthObservations,
          reason: 'I4 O unchanged $why',
        );
        expect(
          await state.entries('intent_item:'),
          isEmpty,
          reason: 'I4 L unchanged $why',
        );
        for (final prefix in [
          'quarantined:',
          'qguard:',
          'qintent:',
          'repair:',
        ]) {
          for (final metadata in (await state.entries(prefix)).values) {
            expect(
              utf8.encode(jsonEncode(metadata)).length,
              lessThanOrEqualTo(16 * 1024),
              reason: 'I9 $why',
            );
            expect(
              jsonEncode(metadata),
              isNot(contains('"body":')),
              reason: 'I9 raw-free $why',
            );
          }
        }
        expect(
          (await state.read('rev:model-guard'))!['max'],
          5,
          reason: 'I4 wire floor unchanged $why',
        );
        expect(
          await state.entries('head:'),
          isEmpty,
          reason: 'I4 blocked UUID/head $why',
        );
      }
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test(
    'fix2_lifecycle_sequences_check_selection_repair_and_completion',
    () async {
      const seed = 0x1e17c;
      final recipes = <List<String>>[
        ['fresh_lost', 'save_ack', 'drop_head', 'reopen', 'fresh'],
        ['fresh_lost', 'drop_head', 'reopen', 'fresh'],
        ['fresh_lost', 'reopen', 'supersede', 'fresh'],
        ['fresh_lost', 'detach_and_head_b', 'reject', 'supersede', 'reopen'],
        ['fresh_bad_ack', 'repair_reawaken', 'reopen', 'fresh'],
        [
          'fresh_bad_ack_unacked',
          'repair_reawaken_keep_old',
          'reopen',
          'fresh',
        ],
        ['fresh_bad_ack', 'new_queue_uuid', 'fresh_blocked', 'reopen'],
        ['fresh_bad_ack', 'repair_reawaken', 'normalize', 'reopen', 'fresh'],
        ['fresh_success', 'drop_head', 'reopen', 'fresh'],
        ['fresh_success', 'drop_settlement_and_head', 'reopen', 'fresh'],
        ['fresh_success', 'reopen', 'new_queue_uuid', 'fresh'],
        ['fresh_lost', 'reopen', 'save_ack', 'fresh'],
        ['fresh_bad_ack', 'normalize', 'reopen', 'repair_reawaken', 'fresh'],
        ['fail_link', 'fresh', 'reopen', 'unfail_link', 'fresh'],
      ];
      final order = List<int>.generate(recipes.length, (i) => i)
        ..shuffle(Random(seed));
      for (final index in order) {
        await db.close();
        final path = '${dir.path}/lifecycle-$index.db';
        db = await databaseFactoryFfi.openDatabase(path);
        state = SqlV3State(db, 'scope');
        await state.initialize();
        api = fx.ProbeApi()..receiptState = 'published';
        tick = DateTime.utc(2026, 11, 2);
        final a = f.input('life-$index');
        var obs = observation('item-$index', a);
        var bind = Map<String, Object?>.from(fx.binding);
        var queue = V3SourceQueue(db, obs.scope, current: (_) async => true);
        await queue.initialize();
        await db.insert('v3_source_queue', {
          'scope': obs.scope,
          'item_id': obs.itemId,
          'source_id': obs.sourceId,
          'identity': obs.identity,
          'source_state': 'ready',
        });
        V3QueueObservation? oldPending;
        String? original;
        Map<String, Object?>? archived;
        var completed = false, linkFault = false, released = false;
        final trace = <String>[];
        Future<Map<String, Map<String, Object?>>> hof() async => {
          ...await state.entries('head:'),
          ...await state.entries('observation:'),
          ...await state.entries('rev:'),
        };
        for (final op in recipes[index]) {
          trace.add(op);
          final why = 'seed=$seed sequence=$index trace=${trace.join('>')}';
          tick = tick.add(const Duration(minutes: 1));
          if (op == 'reopen') {
            await db.close();
            db = await databaseFactoryFfi.openDatabase(path);
            state = SqlV3State(db, 'scope');
            queue = V3SourceQueue(db, obs.scope, current: (_) async => true);
          } else if (op == 'fail_link') {
            linkFault = true;
            await db.execute(
              "CREATE TRIGGER model_link_fail BEFORE INSERT ON v3_client_state WHEN substr(NEW.key,1,12)='intent_item:' BEGIN SELECT RAISE(FAIL,'synthetic'); END",
            );
          } else if (op == 'unfail_link') {
            linkFault = false;
            await db.execute('DROP TRIGGER model_link_fail');
            await state.remove('retry');
          } else if (op == 'save_ack') {
            api.lose = false;
            await state.write(
              'ack:$original',
              await api.post(
                'community-ingest-v3',
                archived!,
                compressed: true,
              ),
            );
          } else if (op == 'drop_head' || op == 'drop_settlement_and_head') {
            await state.remove('head:${obs.sourceId}');
            if (op == 'drop_settlement_and_head') {
              await state.remove(
                'settlement:${v3Hash(obs.scope)}:${obs.itemId}',
              );
            }
          } else if (op == 'new_queue_uuid') {
            obs = observation('new-$index', a);
            completed = false;
          } else if (op == 'detach_and_head_b') {
            await state.remove('batch:$original');
            await worker().event(f.input(obs.sourceId, 30), binding: bind);
            completed = false;
          } else if (op == 'reject') {
            final before = await hof();
            final links = await state.entries('intent_item:');
            final sends = api.sent.length;
            final result = await run([a], obs: [obs], binding: bind);
            expect(result.settlements, isEmpty, reason: 'I4 $why');
            expect(await hof(), before, reason: 'I4 H/O/F $why');
            expect(
              await state.entries('intent_item:'),
              links,
              reason: 'I4 L $why',
            );
            expect(api.sent.length, sends, reason: 'I4 no new HTTP $why');
          } else if (op == 'fresh_blocked') {
            final before = await hof();
            final links = await state.entries('intent_item:');
            final sends = api.sent.length;
            final result = await run([a], obs: [obs], binding: bind);
            expect(
              result.unsettled,
              contains(obs.itemId),
              reason: 'I4 domain wait $why',
            );
            expect(result.settlements, isEmpty, reason: 'I6 $why');
            expect(await hof(), before, reason: 'I4 $why');
            expect(
              await state.entries('intent_item:'),
              links,
              reason: 'I4 $why',
            );
            expect(api.sent.length, sends, reason: 'I2 $why');
          } else if (op == 'repair_reawaken' ||
              op == 'repair_reawaken_keep_old') {
            expect(
              await repairQuarantined(state, original!),
              true,
              reason: why,
            );
            released = true;
            expect(await queue.reawakenRepair(state, original), 1, reason: why);
            final row = (await queue.pending())
                .where(
                  (r) =>
                      oldPending == null || r['item_id'] != oldPending.itemId,
                )
                .single;
            obs = V3QueueObservation(
              scope: obs.scope,
              itemId: row['item_id'] as String,
              identity: row['identity'] as String,
              sourceId: row['source_id'] as String,
              state: 'ready',
            );
            api.badAck = false;
            completed = false;
          } else if (op == 'normalize') {
            final sends = api.sent.length;
            await run([]);
            expect(api.sent.length, sends, reason: 'I1/I3 $why');
          } else {
            if (op == 'supersede') {
              if (await state.read('batch:$original') == null) {
                await state.write('batch:$original', archived!);
              }
              bind = {...fx.binding, 'writer_epoch': 8};
              api.lose = false;
            }
            if (op == 'fresh_lost') api.lose = true;
            if (op == 'fresh_bad_ack' || op == 'fresh_bad_ack_unacked') {
              api.badAck = true;
              if (op == 'fresh_bad_ack_unacked') oldPending = obs;
            }
            if (op == 'fresh_success') {
              api.lose = false;
              api.badAck = false;
            }
            if (op == 'fresh_lost' || linkFault) {
              await expectLater(
                run([a], obs: [obs], binding: bind),
                throwsA(isA<Exception>()),
                reason: why,
              );
              original ??=
                  ((await state.read('head:${obs.sourceId}'))!['event']
                          as Map)['event_id']
                      as String;
              if (!linkFault) archived = (await state.read('batch:$original'))!;
              expect(
                await state.entries('intent_item:'),
                linkFault ? isEmpty : isNotEmpty,
                reason: 'I7 $why',
              );
              if (linkFault) expect(api.sent, isEmpty, reason: 'I7 $why');
            } else {
              api.lose = false;
              final before = api.sent.length;
              final fixedBefore = await hof();
              final result = await run(
                [a],
                obs: [
                  if (oldPending != null && oldPending.itemId != obs.itemId)
                    oldPending,
                  obs,
                ],
                binding: bind,
              );
              if (index == 3 && op == 'supersede') {
                expect(
                  result.settlements,
                  isEmpty,
                  reason:
                      'a binding change does not relabel stale A after B $why',
                );
                expect(result.unsettled, contains(obs.itemId), reason: why);
                expect(
                  api.sent.length,
                  before,
                  reason: 'no obsolete A HTTP $why',
                );
                expect(
                  await hof(),
                  fixedBefore,
                  reason:
                      'stale alias cannot rewrite head/observation/floor $why',
                );
                expect(
                  await state.read('batch:$original'),
                  archived,
                  reason: 'original request retained $why',
                );
                expect(
                  await state.read('ack:$original'),
                  isNull,
                  reason: 'no fabricated ACK $why',
                );
                completed = false;
                continue;
              }
              final currentResults = result.settlements
                  .where((s) => s.itemId == obs.itemId)
                  .toList();
              expect(
                currentResults,
                hasLength(1),
                reason: 'I5/I6 unfinished alias must progress $why',
              );
              final settlement = currentResults.single;
              original ??= settlement.eventId;
              archived ??= api.sent.isEmpty ? null : api.sent.first;
              expect(
                (await state.read(
                  'intent_item:${v3Hash(obs.scope)}:${obs.itemId}',
                ))!['event_id'],
                settlement.eventId,
                reason: 'I6 $why',
              );
              if (released) {
                expect(
                  settlement.eventId,
                  isNot(original),
                  reason: 'I1 replacement $why',
                );
              }
              if (op == 'supersede') {
                expect(
                  settlement.eventId,
                  original,
                  reason: 'same grant receipt points to original request $why',
                );
                expect(
                  settlement.reference,
                  'binding_recovery:$original',
                  reason: why,
                );
                expect(await state.read('ack:$original'), isNull, reason: why);
                expect(
                  api.sent.length,
                  before,
                  reason: 'no duplicate request effect $why',
                );
              }
              if (completed) {
                expect(
                  api.sent.length,
                  before,
                  reason: 'I5 no retransmit $why',
                );
              }
              if (op == 'fresh_bad_ack' || op == 'fresh_bad_ack_unacked') {
                if (op != 'fresh_bad_ack_unacked') {
                  await queue.acknowledgeSettlements(
                    result.settlements,
                    state: state,
                  );
                }
                completed = false;
              } else {
                completed = true;
                expect(
                  await v3NextDue(state, now: tick),
                  isNull,
                  reason: 'I5 no orphan due $why',
                );
              }
            }
          }
          if (original != null &&
              await state.read('quarantined:$original') != null) {
            expect(
              await state.read('qbatch:$original'),
              isNotNull,
              reason: 'I1 evidence $why',
            );
            if (released) {
              expect(
                await state.entries('qguard:'),
                isEmpty,
                reason: 'I3 no resurrection $why',
              );
              expect(
                await state.read('repair:$original'),
                isNotNull,
                reason: why,
              );
            }
          }
          if (completed) {
            expect(
              await v3NextDue(state, now: tick),
              isNull,
              reason: 'I5 after every operation $why',
            );
          }
        }
      }
    },
  );
}
