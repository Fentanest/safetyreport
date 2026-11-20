import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import '../v3/upload_test.dart' as fixture;

class OwnershipApi extends fixture.Api implements OwnershipAwareV3Api {
  bool held = false, fail = false, excluded = false;
  bool definitive = false, misleadingPending = false;
  String code = 'ownership_blocked';
  @override
  Future<void> checkOwnership(
    Map<String, Object?> context, {
    bool refresh = true,
  }) async {
    if (held) {
      throw const V3Failure(
        'ownership_blocked',
        retryable: false,
        queueHold: true,
      );
    }
  }

  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route == 'community-ingest-v3' && fail) {
      throw V3Failure(
        code,
        retryable: false,
        queueHold: true,
        definitiveOwnershipRejection: definitive,
        httpStatus: 403,
        retryAfter: const Duration(seconds: 60),
      );
    }
    final response = await super.post(route, body, compressed: compressed);
    if (route == 'community-ingest-v3' && excluded) {
      final row = (response['results'] as List).single as Map;
      row.addAll(<String, Object?>{
        'status': 'rejected',
        'durable': false,
        'receipt_id': null,
        'content': null,
        'error': {'code': 'ownership_excluded'},
        'parse_status': 'not_applicable',
        'publication_status': 'not_public',
      });
    }
    if (route.endsWith('/receipts') && held) {
      for (final row in response['results'] as List) {
        (row as Map).addAll(<String, Object?>{
          'state': misleadingPending ? 'parse_pending' : 'not_public',
          'not_public_reason': 'ownership_review',
        });
      }
    }
    return response;
  }
}

void main() {
  for (final code in ['ownership_blocked', 'unknown_future_403']) {
    test(
      '$code retains exact pending body/event; resume does not forge identity',
      () async {
        final state = fixture.Memory(),
            api = OwnershipApi()
              ..fail = true
              ..code = code;
        var now = DateTime.now();
        V3Upload uploader() => V3Upload(
          api: api,
          state: state,
          session: () async => fixture.issued(),
          sequence: (_) async => 1,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          runId: () async => '11111111-1111-4111-8111-111111111111',
          now: () => now,
        );
        Future<V3UploadResult> run() => uploader().run(
          inputs: [fixture.input()],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
        if (code == 'ownership_blocked') {
          final stopped = await run();
          expect(stopped['ownership_blocked'], 1);
          expect(stopped['ownership_unconfirmed'], 1);
        } else {
          await expectLater(
            run(),
            throwsA(isA<V3Failure>().having((e) => e.queueHold, 'hold', true)),
          );
        }
        final body = (await state.entries('batch:')).values.single;
        final canonical = jsonEncode(body),
            event = ((body['events'] as List).single as Map)['event_id'];
        expect(await state.entries('ack:'), isEmpty);
        expect(await state.entries('quarantine:'), isEmpty);
        expect(
          (await state.entries('head:')).values.single['event'],
          Map<String, Object?>.from((body['events'] as List).single as Map)
            ..remove('writer_epoch'),
        );
        api.fail = false;
        now = now.add(const Duration(minutes: 2));
        if (code == 'ownership_blocked') {
          expect((await run())['ownership_unconfirmed'], 1);
          expect(api.sent, isEmpty);
          expect((await state.entries('batch:')).values.single, body);
          return;
        }
        expect((await run())['acked'], 1);
        expect(jsonEncode(api.sent.single), canonical);
        expect(
          ((api.sent.single['events'] as List).single as Map)['event_id'],
          event,
        );
      },
    );
  }
  test(
    'a caller flag cannot authorize a new request without actual write_refusal',
    () async {
      final state = fixture.Memory(),
          api = OwnershipApi()
            ..fail = true
            ..definitive = true;
      var now = DateTime.now(), sequence = 0;
      V3Upload uploader() => V3Upload(
        api: api,
        state: state,
        session: () async => fixture.issued(),
        sequence: (_) async => ++sequence,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        runId: () async => '11111111-1111-4111-8111-111111111111',
        now: () => now,
      );
      Future<V3UploadResult> run() => uploader().run(
        inputs: [fixture.input()],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect((await run())['ownership_unconfirmed'], 1);
      final original = (await state.entries('batch:')).values.single;
      expect(await state.entries('renewal:'), isEmpty);
      expect(await state.entries('ack:'), isEmpty);
      api.fail = false;
      now = now.add(const Duration(minutes: 2));
      expect((await run())['acked'], 0);
      expect(api.sent, isEmpty);
      expect((await state.entries('batch:')).values.single, original);
    },
  );
  for (final pending in [false, true]) {
    test(
      'blocked lane polls receipts without new inputs; pending=$pending',
      () async {
        final state = fixture.Memory(),
            api = OwnershipApi()..misleadingPending = pending;
        var now = DateTime.now();
        V3Upload uploader() => V3Upload(
          api: api,
          state: state,
          session: () async => fixture.issued(),
          sequence: (_) async => 1,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          runId: () async => '11111111-1111-4111-8111-111111111111',
          now: () => now,
        );
        await uploader().run(
          inputs: [fixture.input('old')],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
        final acks = jsonEncode(await state.entries('ack:'));
        final sent = api.sent.length;
        api.held = true;
        now = now.add(const Duration(minutes: 16));
        final result = await uploader().run(
          inputs: [fixture.input('new')],
          version: '2.7.0',
          trigger: 'recovery',
          datasetKey: 'a' * 64,
        );
        expect(result['ownership_blocked'], 1);
        expect(api.sent.length, sent);
        expect(await state.read('head:new'), isNull);
        expect(jsonEncode(await state.entries('ack:')), acks);
        expect(
          (await state.entries('receipt:')).values.single['not_public_reason'],
          'policy_or_quality',
        );
        expect((await state.read('ownership_receipt_note'))?['code'], isNull);
      },
    );
  }
  test(
    'ownership_excluded settles once, shows separate reason, no new account block',
    () async {
      final state = fixture.Memory(), api = OwnershipApi()..excluded = true;
      V3Upload uploader() => V3Upload(
        api: api,
        state: state,
        session: () async => fixture.issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        runId: () async => '11111111-1111-4111-8111-111111111111',
      );
      Future<V3UploadResult> run() => uploader().run(
        inputs: [fixture.input()],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect((await run())['ownership_excluded'], 1);
      expect(
        (await state.read('ownership_receipt_note'))!['code'],
        'ownership_excluded',
      );
      expect((await state.read('ownership_receipt_note'))!['source'], 'ack');
      expect(api.held, isFalse);
      await run();
      expect(api.sent.length, 1);
      final body = api.sent.single;
      final bad = Map<String, Object?>.from(
        (await state.entries('ack:')).values.single,
      );
      final row = (bad['results'] as List).single as Map;
      row['durable'] = true;
      expect(
        () => validateV3Ack(bad, body, v3HashForRequest(body)),
        throwsFormatException,
      );
    },
  );
}
