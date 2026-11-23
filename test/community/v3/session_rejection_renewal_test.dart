import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import '../upload_session_cache_test.dart' as cache;
import 'upload_test.dart' as fixture;

class RejectOnce extends fixture.Api {
  final attempts = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route == 'community-ingest-v3') {
      attempts.add(
        (jsonDecode(jsonEncode(body)) as Map).cast<String, Object?>(),
      );
      if (attempts.length == 1) {
        throw const V3Failure(
          'upload_session_required',
          retryable: false,
          httpStatus: 401,
        );
      }
    }
    return super.post(route, body, compressed: compressed);
  }
}

class RejectExpiredSessions extends fixture.Api {
  RejectExpiredSessions(this.expired);
  final Set<String> expired;
  final attempts = <Map<String, Object?>>[];

  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route == 'community-ingest-v3') {
      attempts.add(body);
      if (expired.contains(body['session_id'])) {
        throw const V3Failure(
          'upload_session_expired',
          retryable: false,
          httpStatus: 401,
        );
      }
    }
    return super.post(route, body, compressed: compressed);
  }
}

void main() {
  test(
    'upload_session_required renews once, preserving event and rejected signed body',
    () async {
      final api = RejectOnce();
      var issued = 0, seq = 0;
      final worker = V3Upload(
        api: api,
        state: fixture.Memory(),
        renewRejectedSession: true,
        session: () async => IssuedUploadSession.fromJson(
          cache.response(
            cache.start,
            id: ++issued == 1
                ? '11111111-1111-4111-8111-111111111111'
                : '22222222-2222-4222-8222-222222222222',
          ),
        ),
        sequence: (_) async => ++seq,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        runId: () async => 'original-run',
      );
      final result = await worker.run(
        inputs: [fixture.input('source')],
        version: '2.7.1',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(result['sent'], 1);
      expect(issued, 2);
      expect(api.attempts, hasLength(2));
      final old = api.attempts.first, next = api.attempts.last;
      expect(next['events'], old['events']);
      expect(next['run_id'], old['run_id']);
      expect(next['session_id'], isNot(old['session_id']));
      expect(next['request_id'], isNot(old['request_id']));
      expect(next['sequence'], isNot(old['sequence']));
    },
  );

  test('two expired envelopes renew separately in one SQLite upload run', () async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('v3-mixed-expired-');
    final db = await databaseFactoryFfi.openDatabase('${dir.path}/v3.db');
    addTearDown(() async {
      await db.close();
      await dir.delete(recursive: true);
    });
    final state = SqlV3State(db, 'mixed');
    await state.initialize();
    const oldSession = '11111111-1111-4111-8111-111111111111';
    const newSession = '22222222-2222-4222-8222-222222222222';
    var seq = 0;
    V3Upload worker(V3Api api, {required bool recovering}) => V3Upload(
      api: api,
      state: state,
      renewRejectedSession: recovering,
      session: () async => recovering
          ? IssuedUploadSession.fromJson(cache.response(cache.start, id: newSession))
          : fixture.issued(),
      sequence: (_) async => ++seq,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
      runId: () async => 'original-run',
    );
    final originals = <Map<String, Object?>>[];
    for (final source in ['old-one', 'old-two']) {
      final lost = fixture.Api()..lose = true;
      await expectLater(
        worker(lost, recovering: false).run(
          inputs: [fixture.input(source)], version: '2.7.6',
          trigger: 'realtime', datasetKey: 'a' * 64,
        ),
        throwsA(isA<TimeoutException>()),
      );
      originals.add(lost.sent.single);
    }
    expect(await state.entries('batch:'), hasLength(2));

    final api = RejectExpiredSessions({oldSession})..receiptState = 'published';
    final result = await worker(api, recovering: true).run(
      inputs: const [], version: '2.7.6', trigger: 'realtime', datasetKey: 'a' * 64,
    );
    expect(result['sent'], 2);
    expect(result['acked'], 2);
    expect(api.attempts, hasLength(4));
    expect(api.attempts.where((body) => body['session_id'] == oldSession),
        unorderedEquals(originals));
    for (final original in originals) {
      final replacement = api.sent.singleWhere((body) =>
          jsonEncode(body['events']) == jsonEncode(original['events']));
      expect(replacement['session_id'], newSession);
      expect(replacement['request_id'], isNot(original['request_id']));
      expect(replacement['run_id'], original['run_id']);
      final event = (replacement['events'] as List).single as Map;
      expect((await state.read('receipt:${event['event_id']}'))?['state'], 'published');
    }
    expect(await state.entries('batch:'), isEmpty);
  });

  test('rejection of the replacement does not reissue the same event again', () async {
    const rejected = '11111111-1111-4111-8111-111111111111';
    final api = RejectExpiredSessions({rejected});
    final state = fixture.Memory();
    var seq = 0;
    final worker = V3Upload(
      api: api,
      state: state,
      renewRejectedSession: true,
      session: () async => fixture.issued(),
      sequence: (_) async => ++seq,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
      runId: () async => 'original-run',
    );
    await expectLater(
      worker.run(inputs: [fixture.input('still-expired')], version: '2.7.6',
          trigger: 'realtime', datasetKey: 'a' * 64),
      throwsA(isA<V3Failure>().having((e) => e.code, 'code', 'upload_session_expired')),
    );
    expect(api.attempts, hasLength(2));
    expect(api.attempts.last['events'], api.attempts.first['events']);
    expect(api.sent, isEmpty);
    expect(await state.entries('renewal:'), hasLength(1));
  });

}
