import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'upload_test.dart' as f;
import 'resume_review_regression_test.dart' as fx;

void main() {
  sqfliteFfiInit();
  for (final cached in [false, true]) {
    for (final loseHead in [false, true]) {
      test(
        'campaign headless replay does not invent another event cached=$cached headLoss=$loseHead',
        () async {
          final dir = await Directory.systemTemp.createTemp(
            'astra-m1c14-campaign-',
          );
          var db = await databaseFactoryFfi.openDatabase(
            '${dir.path}/state.db',
          );
          var state = SqlV3State(db, 'owner-dataset-local');
          await state.initialize();
          final api = f.Api()
            ..lose = true
            ..receiptState = 'published';
          final input = {
            ...f.input('campaign-row'),
            'metadata': {
              ...(f.input('campaign-row')['metadata'] as Map)
                  .cast<String, Object?>(),
              'collection_purpose': 'campaign',
            },
          };
          var signs = 0, sequences = 0, sessions = 0;
          V3Upload worker() => V3Upload(
            api: api,
            state: state,
            session: () async {
              sessions++;
              return f.issued();
            },
            sequence: (_) async {
              sequences++;
              return 2;
            },
            sign: (_) async {
              signs++;
              return fx.der();
            },
            current: () async => true,
            runId: () async => 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa',
            headNamespace: 'campaign:2:',
          );
          Future<V3UploadResult> run() => worker().run(
            inputs: [input],
            version: '2.7.0',
            trigger: 'manual',
            datasetKey: 'a' * 64,
            binding: fx.binding,
            accountId: '33333333-3333-4333-8333-333333333333',
            purpose: 'campaign',
            campaignGeneration: 2,
            manifestVersion: 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
            revisionOverrides: {'campaign-row': 21},
            pollStoredReceipts: false,
          );
          try {
            await expectLater(run(), throwsA(isA<Exception>()));
            api.lose = false;
            final body = api.sent.single;
            final old =
                ((body['events'] as List).single as Map)['event_id'] as String;
            if (cached) {
              await state.write(
                'ack:$old',
                await api.post('community-ingest-v3', body, compressed: true),
              );
            }
            if (loseHead) await state.remove('head:campaign:2:campaign-row');
            await db.close();
            db = await databaseFactoryFfi.openDatabase('${dir.path}/state.db');
            state = SqlV3State(db, 'owner-dataset-local');
            final before = api.sent.length;
            final signingBefore = signs,
                sequenceBefore = sequences,
                sessionBefore = sessions;
            final result = await run();
            final newIds = api.sent
                .skip(before)
                .map((b) => ((b['events'] as List).single as Map)['event_id'])
                .toList();

            expect(
              api.sent.length - before,
              cached ? 0 : 1,
              reason:
                  'production campaign lane supplies no queue observations; same manifest target must resume original event',
            );
            if (!cached) {
              expect(newIds.single, old);
              expect(api.sent.last, body);
            }
            expect(signs, signingBefore);
            expect(sequences, sequenceBefore);
            expect(sessions, sessionBefore);
            expect(result['sent'], cached ? 0 : 1);
          } finally {
            await db.close();
            await dir.delete(recursive: true);
          }
        },
      );
    }
  }
  Future<CampaignFixture> setupFixture() async {
    final fixture = CampaignFixture();
    await fixture.open();
    addTearDown(fixture.close);
    return fixture;
  }

  test(
    'I10 legacy pending and tracking adoption requires full unique origin',
    () async {
      for (final cached in [false, true]) {
        final h = await setupFixture();
        final e = await h.worker().event(
          h.input,
          binding: fx.binding,
          revisionOverride: 21,
        );
        final body = (await signV3Batch(
          v3Envelope(
            session: f.issued(),
            events: [e],
            sequence: 9,
            runId: h.runId,
            version: '2.7.0',
            trigger: 'manual',
            purpose: 'campaign',
            campaignGeneration: 2,
            manifestVersion: h.manifest,
          ),
          (_) async => fx.der(),
        )).body;
        final id = e['event_id'] as String;
        await h.state.write('batch:$id', body);
        if (cached) {
          await h.state.write(
            'ack:$id',
            await h.api.post('community-ingest-v3', body, compressed: true),
          );
        }
        await h.state.remove('head:campaign:2:campaign-row');
        await h.reopen();
        final before = h.api.sent.length;
        await h.run();
        expect(h.api.sent.length - before, cached ? 0 : 1);
        if (!cached) expect(h.api.sent.last, body);
        expect(h.signs, 0);
        expect(h.sequences, 0);
        expect(
          (await h.state.entries('campaign_target:')).values.single['event_id'],
          id,
        );
      }
    },
  );

  test(
    'I10 legacy completion finalized by another worker resumes without head',
    () async {
      final h = await setupFixture();
      h.api.lose = true;
      await expectLater(h.run(), throwsA(isA<TimeoutException>()));
      h.api.lose = false;
      final body = h.api.sent.single,
          id = ((body['events'] as List).single as Map)['event_id'] as String;
      await h.state.write(
        'ack:$id',
        await h.api.post('community-ingest-v3', body, compressed: true),
      );
      // Remove only the new index to model a prior-version campaign finalized by normal worker.
      for (final prefix in [
        'campaign_target:',
        'campaign_target_for:',
        'campaign_event:',
        'campaign_request:',
      ]) {
        for (final key in (await h.state.entries(prefix)).keys) {
          await h.state.remove(key);
        }
      }
      await h.worker().run(
        inputs: const [],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
        binding: fx.binding,
        accountId: h.account,
      );
      await h.state.remove('head:campaign:2:campaign-row');
      await h.reopen();
      final before = h.api.sent.length, signs = h.signs;
      await h.run();
      expect(h.api.sent.length, before);
      expect(h.signs, signs);
      expect(
        (await h.state.entries('campaign_target:')).values.single['event_id'],
        id,
      );
    },
  );

  test(
    'I10 legacy definitive renewal keeps the original event and origin',
    () async {
      final h = await setupFixture();
      h.api.lose = true;
      await expectLater(h.run(), throwsA(isA<TimeoutException>()));
      h.api.lose = false;
      final original = h.api.sent.single,
          id =
              ((original['events'] as List).single as Map)['event_id']
                  as String;
      for (final prefix in [
        'campaign_target:',
        'campaign_target_for:',
        'campaign_event:',
        'campaign_request:',
      ]) {
        for (final key in (await h.state.entries(prefix)).keys) {
          await h.state.remove(key);
        }
      }
      await h.state.write('renewal:$id', {
        'body': original,
        'code': 'upload_session_expired',
      });
      await h.state.remove('batch:$id');
      await h.state.remove('head:campaign:2:campaign-row');
      await h.reopen();
      final signs = h.signs, before = h.api.sent.length;
      await h.run();
      expect(h.api.sent.length, before + 1);
      expect(h.signs, signs + 1);
      final next = h.api.sent.last;
      expect(next['events'], original['events']);
      expect(next['request_id'], isNot(original['request_id']));
      for (final key in [
        'run_id',
        'purpose',
        'campaign_generation',
        'manifest_version',
      ]) {
        expect(next[key], original[key]);
      }
    },
  );

  test(
    'I10 known tracking survives missing head payload canonical and full ACK',
    () async {
      for (final loseHead in [false, true]) {
        final h = await setupFixture();
        await h.run();
        final id =
            ((h.api.sent.single['events'] as List).single as Map)['event_id']
                as String;
        if (loseHead) await h.state.remove('head:campaign:2:campaign-row');
        await h.state.remove('ack:$id');
        await h.state.remove('campaign_event:$id');
        for (final key in (await h.state.entries('campaign_request:')).keys) {
          await h.state.remove(key);
        }
        await h.reopen();
        final before = h.api.sent.length, signs = h.signs;
        final result = await h.run();
        expect(result['acked'], 1);
        expect(h.api.sent.length, before);
        expect(h.signs, signs);
        expect(await v3NextDue(h.state, now: DateTime.now()), isNull);
      }
    },
  );

  test(
    'I10 multiple exact event candidates remain unresolved before any POST',
    () async {
      final h = await setupFixture();
      final first = await h.worker().event(
        h.input,
        binding: fx.binding,
        revisionOverride: 21,
      );
      for (final e in [
        first,
        {...first, 'event_id': '77777777-7777-4777-8777-777777777777'},
      ]) {
        final body = (await signV3Batch(
          v3Envelope(
            session: f.issued(),
            events: [e],
            sequence: 1,
            runId: h.runId,
            version: '2.7.0',
            trigger: 'manual',
            purpose: 'campaign',
            campaignGeneration: 2,
            manifestVersion: h.manifest,
          ),
          (_) async => fx.der(),
        )).body;
        await h.state.write('batch:${e['event_id']}', body);
      }
      await h.state.remove('head:campaign:2:campaign-row');
      await h.reopen();
      final result = await h.worker().run(
        inputs: [h.input, f.input('healthy')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
        accountId: h.account,
        binding: h.binding,
        purpose: 'campaign',
        campaignGeneration: 2,
        manifestVersion: h.manifest,
        revisionOverrides: {'campaign-row': 21, 'healthy': 21},
        pollStoredReceipts: false,
      );
      expect(result['waiting'], greaterThan(0));
      expect(h.api.sent, hasLength(1));
      expect(
        ((h.api.sent.single['events'] as List).single
            as Map)['source_report_id'],
        'healthy',
      );
      expect(h.signs, 1);
      expect(
        (await h.state.entries('campaign_target:')).values.single['event_id'],
        ((h.api.sent.single['events'] as List).single as Map)['event_id'],
      );
      expect(await h.state.entries('batch:'), hasLength(2));
    },
  );

  test(
    'I10 content conflict and different run manifest binding cannot inherit completion',
    () async {
      for (final dimension in ['content', 'run', 'manifest', 'binding']) {
        final h = await setupFixture();
        await h.run();
        final before = h.api.sent.length, signs = h.signs;
        var input = h.input;
        if (dimension == 'content') input = f.input('campaign-row', 30);
        if (dimension == 'run') {
          h.runId = 'cccccccc-cccc-4ccc-cccc-cccccccccccc';
        }
        if (dimension == 'manifest') {
          h.manifest = 'dddddddd-dddd-4ddd-dddd-dddddddddddd';
        }
        if (dimension == 'binding') {
          h.binding = {...fx.binding, 'writer_epoch': 8};
        }
        final result = await h.run(input: input);
        expect(result['waiting'], greaterThan(0), reason: dimension);
        expect(h.api.sent.length, before, reason: dimension);
        expect(h.signs, signs, reason: dimension);
      }
    },
  );

  test(
    'I10 unknown ACK and conflicting canonical bytes remain unresolved',
    () async {
      for (final mode in ['unknown', 'conflict']) {
        final h = await setupFixture();
        if (mode == 'unknown') {
          h.api.unknown = true;
          await h.run();
        } else {
          h.api.lose = true;
          await expectLater(h.run(), throwsA(isA<TimeoutException>()));
          h.api.lose = false;
        }
        final body = h.api.sent.single,
            id = ((body['events'] as List).single as Map)['event_id'] as String;
        if (mode == 'conflict') {
          final changed = (jsonDecode(jsonEncode(body)) as Map)
              .cast<String, Object?>();
          (((changed['events'] as List).single as Map)['raw'] as Map)['body'] =
              'tampered';
          await h.state.write('batch:$id', changed);
        }
        await h.state.remove('head:campaign:2:campaign-row');
        await h.reopen();
        final before = h.api.sent.length, signs = h.signs;
        final result = await h.run();
        expect(result['waiting'], greaterThan(0));
        expect(h.api.sent.length, before);
        expect(h.signs, signs);
        expect(
          (await h.state.entries('campaign_target:')).values.single['event_id'],
          id,
        );
      }
    },
  );

  test(
    'I10 new verified generation and independent physical scope stay distinct',
    () async {
      final h = await setupFixture();
      await h.run();
      final old =
          ((h.api.sent.single['events'] as List).single as Map)['event_id'];
      h.generation = 3;
      h.revision = 22;
      h.manifest = 'dddddddd-dddd-4ddd-dddd-dddddddddddd';
      await h.run();
      expect(h.api.sent, hasLength(2));
      expect(
        ((h.api.sent.last['events'] as List).single as Map)['event_id'],
        isNot(old),
      );
      h.state = SqlV3State(h.db, 'independent-local-scope');
      await h.run();
      expect(h.api.sent, hasLength(3));
      expect(
        ((h.api.sent.last['events'] as List).single as Map)['event_id'],
        isNot(old),
      );
    },
  );

  test(
    'I10 prepared checkpoint survives head loss before canonical write',
    () async {
      final h = await setupFixture();
      h.denySession = true;
      await expectLater(h.run(), throwsA(isA<Exception>()));
      expect(h.api.sent, isEmpty);
      final link = (await h.state.entries('campaign_target:')).values.single;
      final id = link['event_id'];
      expect(link['phase'], 'prepared');
      final original = (await h.state.read('campaign_event:$id'))!;
      await h.state.remove('head:campaign:2:campaign-row');
      await h.reopen();
      h.denySession = false;
      await h.run(input: {...h.input, 'captured_at': '2026-11-02T12:00:00Z'});
      final e = (h.api.sent.single['events'] as List).single as Map;
      expect(e['event_id'], id);
      expect(e['captured_at'], original['captured_at']);
    },
  );

  test(
    'I10 canonical reference recovery and canonical evidence loss are distinct',
    () async {
      for (final loseCanonical in [false, true]) {
        final h = await setupFixture();
        h.api.lose = true;
        await expectLater(h.run(), throwsA(isA<TimeoutException>()));
        h.api.lose = false;
        final body = h.api.sent.single,
            id = ((body['events'] as List).single as Map)['event_id'] as String;
        await h.state.remove('batch:$id');
        await h.state.remove('head:campaign:2:campaign-row');
        if (loseCanonical) {
          for (final key in (await h.state.entries('campaign_request:')).keys) {
            await h.state.remove(key);
          }
        }
        await h.reopen();
        final signs = h.signs, before = h.api.sent.length;
        final result = await h.run();
        expect(h.signs, signs);
        expect(h.api.sent.length - before, loseCanonical ? 0 : 1);
        if (loseCanonical) {
          expect(result['waiting'], greaterThan(0));
        } else {
          expect(h.api.sent.last, body);
        }
      }
    },
  );

  test(
    'I10 link and canonical storage failures never publish an unbound request',
    () async {
      for (final prefix in ['campaign_target:', 'campaign_request:']) {
        final h = await setupFixture();
        await h.db.execute(
          "CREATE TRIGGER target_fail BEFORE INSERT ON v3_client_state WHEN substr(NEW.key,1,${prefix.length})='$prefix' BEGIN SELECT RAISE(FAIL,'synthetic'); END",
        );
        await expectLater(h.run(), throwsA(isA<V3StorageWait>()));
        expect(h.api.sent, isEmpty);
        expect(await h.state.entries('batch:'), isEmpty);
        String? preparedId;
        if (prefix == 'campaign_request:') {
          preparedId =
              (await h.state.entries(
                    'campaign_target:',
                  )).values.single['event_id']
                  as String;
        }
        await h.reopen();
        await h.db.execute('DROP TRIGGER target_fail');
        await h.state.remove('retry');
        await h.state.remove('head:campaign:2:campaign-row');
        await h.run();
        expect(h.api.sent, hasLength(1));
        if (preparedId != null) {
          expect(
            ((h.api.sent.single['events'] as List).single as Map)['event_id'],
            preparedId,
          );
        }
      }
    },
  );

  test(
    'I10 observation-free campaign replay sequences keep one immutable intent',
    () async {
      final recipes = <List<String>>[
        ['lose', 'drop_head', 'reopen', 'resume'],
        ['lose', 'cache_ack', 'drop_head', 'reopen', 'resume'],
        ['success', 'drop_head', 'reopen', 'resume'],
        ['lose', 'reopen', 'drop_active', 'resume'],
        ['lose', 'drop_active', 'drop_canonical', 'reopen', 'resume'],
        ['success', 'drop_ack', 'drop_head', 'reopen', 'resume'],
      ];
      for (var index = 0; index < recipes.length; index++) {
        final h = await setupFixture();
        Map<String, Object?>? original;
        String? id;
        for (final step in recipes[index]) {
          final why =
              'I10 recipe=$index trace=${recipes[index].join('>')} step=$step';
          if (step == 'lose') {
            h.api.lose = true;
            await expectLater(h.run(), throwsA(isA<TimeoutException>()));
            h.api.lose = false;
            original = h.api.sent.single;
            id =
                ((original['events'] as List).single as Map)['event_id']
                    as String;
          } else if (step == 'success') {
            await h.run();
            original = h.api.sent.single;
            id =
                ((original['events'] as List).single as Map)['event_id']
                    as String;
          } else if (step == 'drop_head') {
            await h.state.remove('head:campaign:2:campaign-row');
          } else if (step == 'drop_active') {
            await h.state.remove('batch:$id');
          } else if (step == 'drop_ack') {
            await h.state.remove('ack:$id');
          } else if (step == 'drop_canonical') {
            for (final key in (await h.state.entries(
              'campaign_request:',
            )).keys) {
              await h.state.remove(key);
            }
          } else if (step == 'cache_ack') {
            await h.state.write(
              'ack:$id',
              await h.api.post(
                'community-ingest-v3',
                original!,
                compressed: true,
              ),
            );
          } else if (step == 'reopen') {
            await h.reopen();
          } else {
            final before = h.api.sent.length, signs = h.signs;
            await h.run();
            expect(h.signs, signs, reason: why);
            for (final body in h.api.sent.skip(before)) {
              expect(body, original, reason: why);
            }
          }
          if (id != null) {
            expect(
              (await h.state.entries(
                'campaign_target:',
              )).values.single['event_id'],
              id,
              reason: why,
            );
          }
        }
      }
    },
  );
}

class CampaignFixture {
  late Directory dir;
  late Database db;
  late SqlV3State state;
  final api = fx.ProbeApi()..receiptState = 'published';
  final account = '33333333-3333-4333-8333-333333333333';
  String runId = 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa',
      manifest = 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb';
  int generation = 2, revision = 21, signs = 0, sequences = 0, sessions = 0;
  bool denySession = false;
  Map<String, Object?> binding = Map<String, Object?>.from(fx.binding);
  Map<String, Object?> get input => f.input('campaign-row');
  Future<void> open() async {
    dir = await Directory.systemTemp.createTemp('campaign-target-');
    db = await databaseFactoryFfi.openDatabase('${dir.path}/state.db');
    state = SqlV3State(db, 'owner-dataset-local');
    await state.initialize();
  }

  Future<void> reopen() async {
    final scope = state.scope;
    await db.close();
    db = await databaseFactoryFfi.openDatabase('${dir.path}/state.db');
    state = SqlV3State(db, scope);
  }

  Future<void> close() async {
    await db.close();
    await dir.delete(recursive: true);
  }

  V3Upload worker() => V3Upload(
    api: api,
    state: state,
    session: () async {
      sessions++;
      if (denySession) throw const V3Failure('needs_auth', retryable: false);
      return f.issued(overrides: binding);
    },
    sequence: (_) async => ++sequences,
    sign: (_) async {
      signs++;
      return fx.der();
    },
    current: () async => true,
    runId: () async => runId,
    headNamespace: 'campaign:$generation:',
  );
  Future<V3UploadResult> run({Map<String, Object?>? input}) => worker().run(
    inputs: [input ?? this.input],
    version: '2.7.0',
    trigger: 'manual',
    datasetKey: 'a' * 64,
    accountId: account,
    binding: binding,
    purpose: 'campaign',
    campaignGeneration: generation,
    manifestVersion: manifest,
    revisionOverrides: {'campaign-row': revision},
    pollStoredReceipts: false,
  );
}
