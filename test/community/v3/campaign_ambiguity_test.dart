import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'campaign_resume_test.dart' as cf;
import 'upload_test.dart' as f;
import 'resume_review_regression_test.dart' as fx;

void main() {
  sqfliteFfiInit();
  for (final kinds in [
    ['batch', 'batch'],
    ['batch', 'renewal'],
    ['renewal', 'batch'],
    ['renewal', 'renewal'],
  ]) {
    test(
      'I10e ambiguous ${kinds.join('+')} has no request sequence sign or POST',
      () async {
        final h = cf.CampaignFixture();
        await h.open();
        addTearDown(h.close);
        final first = await h.worker().event(
          h.input,
          binding: fx.binding,
          revisionOverride: 21,
        );
        final events = [
          first,
          {...first, 'event_id': '77777777-7777-4777-8777-777777777777'},
        ];
        final before = <String, Map<String, Object?>>{};
        for (var i = 0; i < events.length; i++) {
          final e = events[i];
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
          before[key] = kinds[i] == 'batch'
              ? body
              : {'body': body, 'code': 'upload_session_expired'};
          await h.state.write(key, before[key]!);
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
        expect(
          h.api.sent.map(
            (b) => ((b['events'] as List).single as Map)['source_report_id'],
          ),
          ['healthy'],
        );
        expect(h.signs, 1);
        expect(h.sequences, 1);
        expect(h.sessions, 1);
        expect(result['sent'], 1);
        expect(result['waiting'], greaterThan(0));
        for (final entry in before.entries) {
          expect(
            await h.state.read(entry.key),
            entry.value,
            reason: 'evidence unchanged',
          );
        }
        expect(await h.state.read('head:campaign:2:campaign-row'), isNull);
        final requests = await h.state.entries('campaign_request:');
        expect(requests, hasLength(1));
        expect(
          ((requests.values.single['events'] as List).single
              as Map)['source_report_id'],
          'healthy',
        );
        expect(
          (await h.state.entries('campaign_target:')).values.single['event_id'],
          ((h.api.sent.single['events'] as List).single as Map)['event_id'],
        );
        final snapshot = jsonEncode(await h.state.entries('renewal:'));
        await h.reopen();
        final sent = h.api.sent.length,
            signs = h.signs,
            sequences = h.sequences;
        await h.worker().run(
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
        expect(h.api.sent.length, sent);
        expect(h.signs, signs);
        expect(h.sequences, sequences);
        expect(jsonEncode(await h.state.entries('renewal:')), snapshot);
      },
    );
  }
  test('I10e tracking+renewal ambiguity cannot enter receipt POST', () async {
    final h = cf.CampaignFixture();
    await h.open();
    addTearDown(h.close);
    await h.run();
    final original = h.api.sent.single;
    final first = (original['events'] as List).single as Map;
    final id = first['event_id'] as String;
    final other = {
      ...first.cast<String, Object?>(),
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
    final sends = h.api.sent.length, signs = h.signs, sequences = h.sequences;
    await h.worker().run(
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
    expect(
      h.api.sent
          .skip(sends)
          .map(
            (b) => ((b['events'] as List).single as Map)['source_report_id'],
          ),
      ['healthy'],
    );
    expect(h.signs - signs, 1);
    expect(h.sequences - sequences, 1);
    expect(h.api.receiptBatchSizes, [
      1,
    ], reason: 'only healthy may allocate/query a receipt request');
    expect(await h.state.read('receipt:$id'), isNull);
    expect((await h.state.read('receipt_due:$id'))!['ms'], 0);
  });
}
