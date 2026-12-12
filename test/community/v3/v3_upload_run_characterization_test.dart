import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';

import 'upload_test.dart' as wire;

/// Records every ingest request and can inject a typed failure for one send.
class _ScriptedApi implements V3Api {
  _ScriptedApi({this.failFirst});

  final V3Failure? failFirst;
  final sent = <Map<String, Object?>>[];
  final originals = <String, Map>{};
  final receiptBatchSizes = <int>[];
  String receiptState = 'published';
  int posts = 0;

  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route.endsWith('/receipts')) {
      final ids = (body['event_ids'] as List).cast<String>();
      receiptBatchSizes.add(ids.length);
      return {
        'protocol': 3,
        'results': [
          for (final id in ids)
            {
              'event_id': id,
              'state': receiptState,
              'attested': true,
              'receipt_id': _receiptId,
              'content': _content(originals[id]!, originals[id]!),
              'not_public_reason': null,
            },
        ],
      };
    }
    expect(compressed, true);
    posts++;
    sent.add(body);
    final event = (body['events'] as List).single as Map;
    originals[event['event_id'] as String] = event;
    final failure = failFirst;
    if (failure != null && posts == 1) throw failure;
    return {
      'protocol': 3,
      'request_id': body['request_id'],
      'request_digest': v3HashForRequest(body),
      'results': [
        {
          'event_id': event['event_id'],
          'status': 'stored',
          'durable': true,
          'attested': true,
          'receipt_id': _receiptId,
          'content': _content(event, event),
          'parse_status': 'pending',
          'publication_status': 'pending',
          'not_public_reason': null,
        },
      ],
      'challenge': null,
      'dataset_revision': '1',
      'eligibility_revision': '1',
    };
  }

  static const String _receiptId = '44444444-4444-4444-8444-444444444444';

  Map<String, Object?> _content(Map event, Map original) => {
    'source_report_key': v3SourceKey(event['source_report_id'] as String),
    'raw_sha256': (original['raw'] as Map)['sha256'],
    'supplement_sha256': original['supplement_sha256'],
    'content_revision': original['source_revision'],
  };
}

IssuedUploadSession _issued(int n) => IssuedUploadSession.fromJson({
  'protocol': 3,
  'purpose': 'upload',
  'session_id': '11111111-1111-4111-8111-00000000000$n',
  'key_id': '22222222-2222-4222-8222-22222222222$n',
  'account_id': '33333333-3333-4333-8333-333333333333',
  'policy_version': 'test',
  'issued_at': '2026-10-28T00:00:00Z',
  'renew_after': '2026-10-28T00:50:00Z',
  'expires_at': '2026-10-28T01:00:00Z',
  'upload_scope': {
    'account_id': '33333333-3333-4333-8333-333333333333',
    'dataset_key': 'a' * 64,
    'connection_id': '55555555-5555-4555-8555-555555555555',
    'consent_grant_id': '66666666-6666-4666-8666-666666666666',
    'consent_epoch': 3,
    'writer_epoch': 7,
    'policy_version': 'test',
  },
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  V3Upload uploader(
    wire.Memory state,
    V3Api api, {
    bool renewRejectedSession = false,
    Future<bool> Function()? current,
    int Function()? sequence,
    void Function()? onSession,
    void Function()? onSign,
    IssuedUploadSession Function()? session,
  }) => V3Upload(
    runId: () async => '11111111-1111-4111-8111-111111111111',
    api: api,
    state: state,
    session: () async {
      onSession?.call();
      return (session ?? wire.issued)();
    },
    sequence: (_) async => sequence?.call() ?? 1,
    sign: (_) async {
      onSign?.call();
      return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
    },
    current: current ?? () async => true,
    renewRejectedSession: renewRejectedSession,
  );

  Future<V3UploadResult> run(
    V3Upload worker,
    List<Map<String, Object?>> inputs,
  ) => worker.run(
    inputs: inputs,
    version: '2.7.9',
    trigger: 'manual',
    datasetKey: 'a' * 64,
  );

  test('one run sends at most twenty sources, one event per request, and '
      'polls receipts in twenty-item chunks', () async {
    final state = wire.Memory();
    final api = _ScriptedApi();
    final inputs = [for (var i = 0; i < 25; i++) wire.input('report-$i')];

    final first = await run(uploader(state, api), inputs);

    expect(api.posts, 20);
    expect(api.sent, hasLength(20));
    for (final body in api.sent) {
      expect((body['events'] as List), hasLength(1));
      expect(body['purpose'], 'upload');
    }
    expect(api.receiptBatchSizes, [20]);
    expect(first['acked'], 20);
    expect(first['waiting'], 0);
    expect(await state.entries('batch:'), isEmpty);

    final second = await run(uploader(state, api), inputs.sublist(20));

    expect(api.posts, 25);
    expect(api.receiptBatchSizes, [20, 5]);
    expect(second['acked'], 5);
    expect(second['waiting'], 0);
    expect(
      api.sent.map((body) => (body['events'] as List).single),
      hasLength(25),
    );
  });

  test('one rejected upload session renews the envelope and resends once, '
      'with the same event identity', () async {
    final state = wire.Memory();
    final api = _ScriptedApi(
      failFirst: const V3Failure(
        'upload_session_expired',
        retryable: true,
        httpStatus: 401,
      ),
    );
    var sessions = 0, signs = 0;
    final worker = uploader(
      state,
      api,
      renewRejectedSession: true,
      onSession: () => sessions++,
      onSign: () => signs++,
      session: () => _issued(sessions),
    );

    final result = await run(worker, [wire.input('renew')]);

    expect(result['acked'], 1);
    expect(sessions, 2);
    expect(signs, 2);
    expect(api.posts, 2);
    final first = (api.sent[0]['events'] as List).single as Map;
    final second = (api.sent[1]['events'] as List).single as Map;
    expect(first['event_id'], second['event_id']);
    expect(second['source_revision'], first['source_revision']);
    expect(api.sent[0]['session_id'], isNot(api.sent[1]['session_id']));
  });

  test('a payload-too-large refusal is surfaced without splitting the batch',
      () async {
    final state = wire.Memory();
    final api = _ScriptedApi(
      failFirst: const V3Failure(
        'payload_too_large',
        retryable: false,
        httpStatus: 413,
      ),
    );
    final inputs = [wire.input('too-large')];

    await expectLater(
      run(uploader(state, api), inputs),
      throwsA(
        isA<V3Failure>()
            .having((e) => e.code, 'code', 'payload_too_large')
            .having((e) => e.httpStatus, 'status', 413),
      ),
    );

    expect(api.posts, 1);
    expect(api.receiptBatchSizes, isEmpty);
    final batch = await state.entries('batch:');
    expect(batch, hasLength(1));
    expect(await state.read('renewal:${batch.keys.single.substring(6)}'), isNull);
  });

  test('a durable ACK settles on a later receipt read without resending',
      () async {
    final state = wire.Memory();
    final api = _ScriptedApi()..receiptState = 'parse_pending';
    final inputs = [wire.input('settle')];

    final first = await run(uploader(state, api), inputs);
    expect(first['acked'], 1);
    expect(first['published'], 0);
    expect(api.posts, 1);

    api.receiptState = 'published';
    final second = await run(uploader(state, api), inputs);
    expect(second['acked'], 1);
    expect(second['published'], 1);
    expect(api.posts, 1);
  });

  test('a lost upload context stops before session, signature or HTTP',
      () async {
    final state = wire.Memory();
    final api = _ScriptedApi();
    var sessions = 0, signs = 0;
    final worker = uploader(
      state,
      api,
      current: () async => false,
      onSession: () => sessions++,
      onSign: () => signs++,
    );

    await expectLater(
      run(worker, [wire.input('stale')]),
      throwsA(
        isA<V3Failure>().having((e) => e.code, 'code', 'context_mismatch'),
      ),
    );
    expect(sessions, 0);
    expect(signs, 0);
    expect(api.posts, 0);
    expect(await state.entries('batch:'), isEmpty);
  });

  test('raw backfill runtime exposes its fixed wake names, slice lengths and '
      'an unscheduled wake before start', () async {
    expect(rawBackfillWakeTaskName, 'community-raw-backfill-wake');
    expect(rawBackfillWakeUniqueName, 'community-raw-backfill-wake-v1');
    expect(RawBackfillRuntime.foregroundSlice, const Duration(seconds: 20));
    expect(RawBackfillRuntime.backgroundSlice, const Duration(minutes: 4));
    expect(RawBackfillRuntime.holdsWaitingWake, const Duration(minutes: 10));
    RawBackfillRuntime.stop();
    expect(RawBackfillRuntime.wake(), WakeResult.noEntry);
  });
}
