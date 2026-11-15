import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/campaign_target.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'campaign_resume_test.dart' as cf;
import 'upload_test.dart' as f;
import 'resume_review_regression_test.dart' as fx;

Future<Map<String, Map<String, Object?>>> seed(
  cf.CampaignFixture h,
  List<String> kinds,
) async {
  final first = await h.worker().event(
    h.input,
    binding: fx.binding,
    revisionOverride: 21,
  );
  final originals = <String, Map<String, Object?>>{};
  for (var i = 0; i < kinds.length; i++) {
    final e = i == 0
        ? first
        : {...first, 'event_id': '77777777-7777-4777-8777-777777777777'};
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
    final key = '${kinds[i]}:${e['event_id']}';
    originals[key] = kinds[i] == 'batch'
        ? body
        : {'body': body, 'code': 'upload_session_expired'};
    await h.state.write(key, originals[key]!);
  }
  await h.state.remove('head:campaign:2:campaign-row');
  return originals;
}

Future<void> next(cf.CampaignFixture h, {bool includeAmbiguous = false}) async {
  await h.worker().run(
    inputs: [if (includeAmbiguous) h.input, f.input('next-page')],
    version: '2.7.0',
    trigger: 'manual',
    datasetKey: 'a' * 64,
    accountId: h.account,
    binding: h.binding,
    purpose: 'campaign',
    campaignGeneration: 2,
    manifestVersion: h.manifest,
    revisionOverrides: {
      if (includeAmbiguous) 'campaign-row': 21,
      'next-page': 22,
    },
    pollStoredReceipts: false,
  );
}

List<Object?> sources(cf.CampaignFixture h, [int from = 0]) => h.api.sent
    .skip(from)
    .map((b) => ((b['events'] as List).single as Map)['source_report_id'])
    .toList();

void main() {
  sqfliteFfiInit();
  for (final kinds in [
    ['batch', 'batch'],
    ['batch', 'renewal'],
    ['renewal', 'renewal'],
  ]) {
    for (final boundary in ['first', 'next', 'restart']) {
      test('I10f ${kinds.join('+')} stays denied at $boundary chunk', () async {
        final h = cf.CampaignFixture();
        await h.open();
        addTearDown(h.close);
        final original = await seed(h, kinds);
        if (boundary != 'first') {
          await h.run();
          expect(h.api.sent, isEmpty);
          expect(h.signs, 0);
          if (boundary == 'restart') await h.reopen();
        }
        await next(h, includeAmbiguous: boundary == 'first');
        expect(sources(h), ['next-page']);
        expect(h.signs, 1);
        expect(h.sequences, 1);
        expect(h.sessions, 1);
        for (final entry in original.entries) {
          expect(await h.state.read(entry.key), entry.value);
        }
        final requests = await h.state.entries('campaign_request:');
        expect(requests, hasLength(1));
        expect(
          ((requests.values.single['events'] as List).single
              as Map)['source_report_id'],
          'next-page',
        );
        await h.reopen();
        await next(h);
        expect(sources(h), ['next-page']);
        expect(h.signs, 1);
        expect(h.sequences, 1);
      });
    }
    test(
      'I10f normal uploader cannot bypass ${kinds.join('+')} audit',
      () async {
        final h = cf.CampaignFixture();
        await h.open();
        addTearDown(h.close);
        final original = await seed(h, kinds);
        final normal = V3Upload(
          api: h.api,
          state: h.state,
          session: () async {
            h.sessions++;
            return f.issued();
          },
          sequence: (_) async => ++h.sequences,
          sign: (_) async {
            h.signs++;
            return fx.der();
          },
          current: () async => true,
          runId: () async => h.runId,
        );
        await normal.run(
          inputs: [f.input('healthy-normal')],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
          accountId: h.account,
          binding: h.binding,
          pollStoredReceipts: false,
        );
        expect(sources(h), ['healthy-normal']);
        expect(h.signs, 1);
        expect(h.sequences, 1);
        for (final entry in original.entries) {
          expect(await h.state.read(entry.key), entry.value);
        }
      },
    );
  }
  for (final canonicalOnly in [false, true]) {
    test(
      'I10f next chunk resumes exact unique canonical active=${!canonicalOnly}',
      () async {
        final h = cf.CampaignFixture();
        await h.open();
        addTearDown(h.close);
        h.api.lose = true;
        await expectLater(h.run(), throwsA(isA<TimeoutException>()));
        h.api.lose = false;
        final original = h.api.sent.single;
        final id = ((original['events'] as List).single as Map)['event_id'];
        if (canonicalOnly) await h.state.remove('batch:$id');
        await h.state.remove('head:campaign:2:campaign-row');
        await h.reopen();
        final before = h.api.sent.length, signs = h.signs, seq = h.sequences;
        await next(h);
        expect(sources(h, before), ['campaign-row', 'next-page']);
        expect(h.api.sent[before], original);
        expect(h.signs - signs, 1);
        expect(h.sequences - seq, 1);
      },
    );
  }
  test(
    'I10f next chunk unique renewal preserves event and origin with a new envelope',
    () async {
      final h = cf.CampaignFixture();
      await h.open();
      addTearDown(h.close);
      final original =
          (await seed(h, ['renewal'])).values.single['body'] as Map;
      await h.reopen();
      await next(h);
      expect(sources(h), ['campaign-row', 'next-page']);
      final renewed = h.api.sent.first;
      expect(renewed['events'], original['events']);
      for (final key in [
        'run_id',
        'purpose',
        'campaign_generation',
        'manifest_version',
        'connection_id',
        'consent_grant_id',
        'writer_epoch',
      ]) {
        expect(renewed[key], original[key], reason: key);
      }
      expect(renewed['request_id'], isNot(original['request_id']));
      expect(h.signs, 2);
    },
  );
  test(
    'I10f missing origin cannot fall through to a fresh intent for that source',
    () async {
      final h = cf.CampaignFixture();
      await h.open();
      addTearDown(h.close);
      final seeded = await seed(h, ['batch']);
      final key = seeded.keys.single,
          body = Map<String, Object?>.from(seeded.values.single);
      final event = Map<String, Object?>.from(
        (body['events'] as List).single as Map,
      );
      await h.state.remove('observation:${event['event_id']}');
      event.remove('source_revision');
      body['events'] = [event];
      await h.state.write(key, body);
      await next(h, includeAmbiguous: true);
      expect(sources(h), ['next-page']);
      expect(h.signs, 1);
    },
  );
  test(
    'I10f prepared event cannot move to another target after reverse-index loss',
    () async {
      final h = cf.CampaignFixture();
      await h.open();
      addTearDown(h.close);
      h.denySession = true;
      await expectLater(h.run(), throwsA(isA<Exception>()));
      h.denySession = false;
      final before = await h.state.entries('campaign_target:');
      final id = before.values.single['event_id'];
      await h.state.remove('campaign_target_for:$id');
      h.runId = 'cccccccc-cccc-4ccc-cccc-cccccccccccc';
      final result = await h.run();
      expect(result['waiting'], greaterThan(0));
      expect(h.api.sent, isEmpty);
      expect(h.signs, 0);
      expect(await h.state.entries('campaign_target:'), before);
    },
  );
  for (final normal in [false, true]) {
    test(
      'I10f receipt admission covers off-chunk tracking plus renewal normal=$normal',
      () async {
        final h = cf.CampaignFixture();
        await h.open();
        addTearDown(h.close);
        await h.run();
        final original = h.api.sent.single;
        final event = (original['events'] as List).single as Map;
        final id = event['event_id'];
        final other = {
          ...event.cast<String, Object?>(),
          'event_id': '77777777-7777-4777-8777-777777777777',
        };
        final body = (await signV3Batch(
          v3Envelope(
            session: f.issued(),
            events: [other],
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
        await h.state.write('renewal:${other['event_id']}', {
          'body': body,
          'code': 'upload_session_expired',
        });
        await h.state.remove('receipt:$id');
        await h.state.write('receipt_due:$id', {'ms': 0});
        await h.state.remove('head:campaign:2:campaign-row');
        await h.reopen();
        h.api.receiptBatchSizes.clear();
        final sent = h.api.sent.length,
            signs = h.signs,
            sequences = h.sequences;
        if (normal) {
          final worker = V3Upload(
            api: h.api,
            state: h.state,
            session: () async => f.issued(),
            sequence: (_) async => ++h.sequences,
            sign: (_) async {
              h.signs++;
              return fx.der();
            },
            current: () async => true,
            runId: () async => h.runId,
          );
          await worker.run(
            inputs: [f.input('next-page')],
            version: '2.7.0',
            trigger: 'manual',
            datasetKey: 'a' * 64,
            accountId: h.account,
            binding: h.binding,
            pollStoredReceipts: false,
          );
        } else {
          await next(h);
        }
        expect(sources(h, sent), ['next-page']);
        expect(h.signs - signs, 1);
        expect(h.sequences - sequences, 1);
        expect(h.api.receiptBatchSizes, [1]);
        expect((await h.state.read('receipt_due:$id'))!['ms'], 0);
        expect(await h.state.read('renewal:${other['event_id']}'), {
          'body': body,
          'code': 'upload_session_expired',
        });
      },
    );
  }
  test(
    'I10f each audit rebuild revokes prior permission and defaults unknown to denied',
    () async {
      final h = cf.CampaignFixture();
      await h.open();
      addTearDown(h.close);
      final original = (await seed(h, ['batch'])).values.single;
      final first = (original['events'] as List).single as Map;
      final id = first['event_id'] as String;
      final audit = V3CampaignTargets(
        state: h.state,
        run: h.runId,
        dataset: 'a' * 64,
        account: h.account,
        binding: h.binding,
        generation: 2,
        manifest: h.manifest,
        revisions: const {},
      );
      await audit.prepare(const []);
      expect(audit.allowsEvent(id), isTrue);
      const unknown = '88888888-8888-4888-8888-888888888888';
      expect(audit.allowsEvent(unknown), isFalse);
      expect(audit.allowsOutsideCampaign(unknown), isFalse);
      final other = {...first.cast<String, Object?>(), 'event_id': unknown};
      final body = (await signV3Batch(
        v3Envelope(
          session: f.issued(),
          events: [other],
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
      await h.state.write('renewal:$unknown', {
        'body': body,
        'code': 'upload_session_expired',
      });
      await audit.prepare(const []);
      expect(audit.allowsEvent(id), isFalse);
      expect(audit.allowsEvent(unknown), isFalse);
    },
  );
  test('I10f inactive canonical is never restored as active work', () async {
    final h = cf.CampaignFixture();
    await h.open();
    addTearDown(h.close);
    h.api.lose = true;
    await expectLater(h.run(), throwsA(isA<TimeoutException>()));
    h.api.lose = false;
    final body = h.api.sent.single;
    final id = ((body['events'] as List).single as Map)['event_id'];
    await h.state.write('superseded:$id', body);
    await h.state.remove('batch:$id');
    await h.state.remove('head:campaign:2:campaign-row');
    await h.db.execute(
      "CREATE TRIGGER forbid_resurrection BEFORE INSERT ON v3_client_state WHEN NEW.key='batch:$id' BEGIN SELECT RAISE(FAIL,'inactive must stay inactive'); END",
    );
    final before = h.api.sent.length;
    await next(h);
    expect(sources(h, before), ['next-page']);
    expect(await h.state.read('batch:$id'), isNull);
    expect(await h.state.read('superseded:$id'), body);
  });
}
