import 'package:safetyreport/community/auth/auth_commit_fence.dart'
    show AuthFreshSharingRequired;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';

class Memory implements V3State {
  final rows = <String, Map<String, Object?>>{};
  @override
  Future<Map<String, Object?>?> read(String key) async => rows[key] == null
      ? null
      : (jsonDecode(jsonEncode(rows[key])) as Map).cast<String, Object?>();
  @override
  Future<void> write(String key, Map<String, Object?> value) async {
    rows[key] = (jsonDecode(jsonEncode(value)) as Map).cast<String, Object?>();
  }

  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) async => {
    for (final key in rows.keys.where((k) => k.startsWith(prefix)))
      key: (await read(key))!,
  };
  @override
  Future<void> remove(String key) async {
    rows.remove(key);
  }
}

class Api implements V3Api {
  final sent = <Map<String, Object?>>[];
  final originals = <String, Map>{};
  final receiptBatchSizes = <int>[];
  bool lose = false, badAck = false, badReceipt = false;
  String receiptState = 'parse_pending';
  int get receiptCalls => receiptBatchSizes.length;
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
            () {
              final e = originals[id]!;
              return {
                'event_id': id,
                'state': receiptState,
                'attested': true,
                'receipt_id': '44444444-4444-4444-8444-444444444444',
                'content': content(e, badReceipt),
                'not_public_reason': null,
              };
            }(),
        ],
      };
    }
    expect(compressed, true);
    sent.add(body);
    final e = (body['events'] as List).single as Map;
    originals[e['event_id'] as String] = e;
    if (lose && sent.length == 1) {
      throw TimeoutException('synthetic unknown outcome');
    }
    return {
      'protocol': 3,
      'request_id': body['request_id'],
      'request_digest': badAck ? '0' * 64 : v3HashForRequest(body),
      'results': [
        {
          'event_id': e['event_id'],
          'status': 'stored',
          'durable': true,
          'attested': true,
          'receipt_id': '44444444-4444-4444-8444-444444444444',
          'content': content(e, false),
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

  Map<String, Object?> content(Map e, bool bad) => {
    'source_report_key': v3SourceKey(e['source_report_id'] as String),
    'raw_sha256': bad ? '0' * 64 : (e['raw'] as Map)['sha256'],
    'supplement_sha256': e['supplement_sha256'],
    'content_revision': e['source_revision'],
  };
}

/// ACK 저장 뒤 batch 제거 직전에 한 번만 실패시키는 wrapper (P2-C 경계용).
class FailRemove implements V3State {
  FailRemove(this.base);
  final V3State base;
  var failed = false;
  @override
  Future<Map<String, Object?>?> read(String key) => base.read(key);
  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) =>
      base.entries(prefix);
  @override
  Future<void> write(String key, Map<String, Object?> value) =>
      base.write(key, value);
  @override
  Future<void> remove(String key) async {
    if (key.startsWith('batch:') && !failed) {
      failed = true;
      throw StateError('crash after ACK saved before batch cleanup');
    }
    await base.remove(key);
  }
}

/// tracking 쓰기에서 한 번만 실패시키는 wrapper (원자성·typed wait 경계용).
class FailTrackingWrite implements V3State {
  FailTrackingWrite(this.base);
  final V3State base;
  var failed = false;
  @override
  Future<Map<String, Object?>?> read(String key) => base.read(key);
  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) =>
      base.entries(prefix);
  @override
  Future<void> write(String key, Map<String, Object?> value) async {
    if (key.startsWith('tracking:') && !failed) {
      failed = true;
      throw StateError('crash during finalize tracking write');
    }
    await base.write(key, value);
  }

  @override
  Future<void> remove(String key) => base.remove(key);
}

/// ingest POST에서 지정된 실패를 던지는 Api (R7 전이표용). receipts는 호출되면
/// 실패한다 (해당 시험에서는 호출되지 않아야 한다).
class ThrowApi implements V3Api {
  ThrowApi({this.ingestError, this.receiptError});
  final Object? ingestError;
  final Object? receiptError;
  final sent = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route.endsWith('/receipts')) {
      if (receiptError != null) throw receiptError!;
      throw StateError('unexpected receipts call');
    }
    sent.add(body);
    if (ingestError != null) throw ingestError!;
    throw StateError('ThrowApi needs ingestError');
  }
}

/// event() 단위 시험용 더미 Api. event 경로는 state만 쓰므로 호출되면 실패한다.
class NoApi implements V3Api {
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) => throw StateError('unexpected api call: $route');
}

Map<String, Object?> input([String id = 'synthetic', int length = 20]) {
  final body = jsonEncode({
    'result': {'C_NO': id, 'text': 'x' * length},
  });
  final vector =
      (jsonDecode(
                File(
                  'contracts/community-ingest-v3/vectors/composed.json',
                ).readAsStringSync(),
              )
              as List)
          .firstWhere((v) => v['name'] == 'envelope');
  final supplement = vector['envelope']['events'][0]['supplement'];
  return {
    'event_type': 'completed_observation',
    'source_system': 'safetyreport',
    'source_report_id': id,
    'captured_at': '2026-10-28T00:00:00Z',
    'raw': {
      'body': body,
      'sha256': sha256.convert(utf8.encode(body)).toString(),
      'size': utf8.encode(body).length,
      'fetched_at': '2026-10-28T00:00:00Z',
      'source': 'crawl',
    },
    'supplement': supplement,
    'supplement_sha256': v3Hash(supplement),
    'metadata': {
      'collection_purpose': 'stored_backfill',
      'freshly_fetched': false,
      'collected_at': null,
      'original_client_version': null,
    },
  };
}

IssuedUploadSession issued({Map<String, Object?> overrides = const {}}) =>
    IssuedUploadSession.fromJson({
      'protocol': 3,
      'purpose': 'upload',
      'session_id': '11111111-1111-4111-8111-111111111111',
      'key_id': '22222222-2222-4222-8222-222222222222',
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
        ...overrides,
      },
    });
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final loss in [false, true]) {
    test('auth central v3 codes match server-owned error table', () {
      final central =
          (jsonDecode(
                    File(
                      'contracts/community-client/vectors/account-errors.json',
                    ).readAsStringSync(),
                  )
                  as Map)['central_codes']
              as Map;
      final errors =
          jsonDecode(
                File(
                  'contracts/community-ingest-v3/errors.json',
                ).readAsStringSync(),
              )
              as Map;
      for (final code in [
        'attestation_failed',
        'attestation_unavailable',
        'client_upgrade_required',
        'consent_required',
        'consent_revoked',
        'consent_outdated',
        'upgrade_reconsent_required',
        'recovery_required',
      ]) {
        expect(central[code], {
          'http_status': errors[code]['status'],
          'retryable': errors[code]['retryable'],
        });
      }
    });
    test('signed upload durable ACK/receipt and restart loss=$loss', () async {
      final state = Memory(), api = Api()..lose = loss;
      var sessions = 0, signs = 0;
      V3Upload create() => V3Upload(
        runId: () async => '11111111-1111-4111-8111-111111111111',
        api: api,
        state: state,
        session: () async {
          sessions++;
          return issued();
        },
        sequence: (_) async => 1,
        sign: (_) async {
          signs++;
          return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
        },
        current: () async => true,
      );
      Future<Map<String, int>> run() => create().run(
        inputs: [input()],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      if (loss) await expectLater(run(), throwsA(isA<TimeoutException>()));
      final first = await run();
      expect(first['acked'], 1);
      expect(first['waiting'], 1);
      expect(first['published'], 0);
      api.receiptState = 'published';
      final second = await run();
      expect(second['published'], 1);
      expect(sessions, 1);
      expect(signs, 1);
      if (loss) expect(jsonEncode(api.sent[0]), jsonEncode(api.sent[1]));
      expect((api.sent.first['events'] as List).single['writer_epoch'], 7);
    });
  }
  V3Upload uploader(
    Memory state,
    Api api, {
    IssuedUploadSession Function()? session,
    DateTime Function()? now,
    Future<void> Function()? freshnessCheckpoint,
    Future<bool> Function()? current,
  }) => V3Upload(
    runId: () async => '11111111-1111-4111-8111-111111111111',
    state: state,
    api: api,
    session: () async => (session ?? issued)(),
    sequence: (_) async => 1,
    sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    current: current ?? () async => true,
    now: now,
    freshnessCheckpoint: freshnessCheckpoint,
  );
  Future<Map<String, int>> send(
    V3Upload u,
    List<Map<String, Object?>> rows, {
    Map<String, Object?>? binding,
  }) => u.run(
    inputs: rows,
    version: '2.7.0',
    trigger: 'recovery',
    datasetKey: 'a' * 64,
    binding: binding,
  );
  test('expiry after server receipt keeps the exact durable envelope', () async {
    final state = Memory(), api = Api();
    var expireAfterSend = true;
    final worker = uploader(
      state, api,
      freshnessCheckpoint: () async {},
      current: () async {
        if (expireAfterSend && api.sent.isNotEmpty) {
          throw const AuthFreshSharingRequired();
        }
        return true;
      },
    );
    final rows = [input('one', 20)];
    final interrupted = await send(worker, rows);
    expect(interrupted['yielded_for_fresh_status'], 1);
    expect(interrupted['acked'], 0);
    final original = api.sent.single;
    final event = (original['events'] as List).single as Map;
    final id = event['event_id'];
    expect(await state.read('batch:$id'), original);
    expect(await state.read('tracking:$id'), isNull);

    expireAfterSend = false;
    final recovered = await send(worker, rows);
    expect(recovered['acked'], 1);
    expect(api.sent, [original, original]);
    expect(api.originals, hasLength(1));
    expect(await state.read('batch:$id'), isNull);
    expect(await state.read('tracking:$id'), isNotNull);
  });

  test(
    'a status yield preserves the committed ACK and skips later HTTP',
    () async {
      final state = Memory(), api = Api();
      final rows = [input('first', 20), input('second', 20)];
      var waitAfterFirst = true;
      final worker = uploader(
        state,
        api,
        freshnessCheckpoint: () async {
          if (waitAfterFirst && api.sent.isNotEmpty) {
            throw const AuthFreshSharingRequired();
          }
        },
      );
      final first = await send(worker, rows);
      expect(first['yielded_for_fresh_status'], 1);
      expect(first['acked'], 1);
      expect(api.sent, hasLength(1));
      expect(api.receiptCalls, 0);
      waitAfterFirst = false;
      await send(worker, rows);
      expect(api.sent, hasLength(2));
      expect(api.originals, hasLength(2));
    },
  );

  test(
    'A -> B -> A sends new revisions; only unchanged head reuses ACK',
    () async {
      final state = Memory(), api = Api();
      for (final size in [20, 21, 20, 20]) {
        await send(uploader(state, api), [input('same', size)]);
      }
      final events = api.sent
          .map((b) => (b['events'] as List).single as Map)
          .toList();
      expect(events.map((e) => e['source_revision']), [1, 2, 3]);
      expect(events.map((e) => e['event_id']).toSet(), hasLength(3));
    },
  );
  for (final changed in ['consent_grant_id', 'connection_id', 'writer_epoch']) {
    test('immutable event is reissued after $changed changes', () async {
      final state = Memory(), api = Api();
      var session = issued();
      Map<String, Object?> binding() => {
        for (final k in ['consent_grant_id', 'connection_id', 'writer_epoch'])
          k: session.scope.fields[k],
      };
      await send(uploader(state, api), [input()], binding: binding());

      // Use the response fixture so the session carries the new binding itself.
      final scope = Map<String, Object?>.from(session.scope.fields);
      scope[changed] = changed == 'writer_epoch'
          ? 8
          : '77777777-7777-4777-8777-777777777777';
      session = issued(overrides: scope);
      await send(uploader(state, api, session: () => session), [
        input(),
      ], binding: binding());
      final first = (api.sent.first['events'] as List).single as Map;
      final last = (api.sent.last['events'] as List).single as Map;
      expect(last['event_id'], isNot(first['event_id']));
      expect(last['source_revision'], 2);
      expect(await state.read('ack:${first['event_id']}'), isNotNull);
    });
  }
  test(
    'unknown old content is replayed unchanged before a new observation',
    () async {
      final state = Memory(), api = Api()..lose = true;
      await expectLater(
        send(uploader(state, api), [input()]),
        throwsA(isA<TimeoutException>()),
      );
      final exact = jsonEncode(api.sent.first);
      await send(uploader(state, api), [input('synthetic', 21)]);
      expect(jsonEncode(api.sent[1]), exact);
      expect(
        ((api.sent[2]['events'] as List).single as Map)['source_revision'],
        2,
      );
    },
  );
  test(
    'same grant keeps original binding bytes while its receipt is pending',
    () async {
      final state = Memory(), api = Api()..lose = true;
      final oldBinding = {
        for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
          k: issued().scope.fields[k],
      };
      await expectLater(
        send(uploader(state, api), [input()], binding: oldBinding),
        throwsA(isA<TimeoutException>()),
      );
      final original = jsonEncode(api.sent.single);
      final next = {...oldBinding, 'writer_epoch': 8};
      await send(
        uploader(
          state,
          api,
          session: () => issued(overrides: {'writer_epoch': 8}),
        ),
        [input()],
        binding: next,
      );
      expect(api.sent, hasLength(1));
      final first = (api.sent.first['events'] as List).single as Map;
      expect(jsonEncode(await state.read('batch:${first['event_id']}')), original);
      expect(await state.read('superseded:${first['event_id']}'), isNull);
      final recovery = await state.read('binding_recovery:${first['event_id']}');
      expect((recovery!['receipt'] as Map)['state'], 'parse_pending');
      expect(recovery['binding'], oldBinding);
      expect(await state.read('ack:${first['event_id']}'), isNull);

    },
  );
  test('same bytes retransmission sends once and reuses the durable ACK',
      () async {
    final state = Memory(), api = Api();
    Future<Map<String, int>> run() => uploader(state, api).run(
          inputs: [input()],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
    final first = await run();
    expect(first['acked'], 1);
    final second = await run();
    expect(second['acked'], 1);
    expect(api.sent, hasLength(1));
    expect(second['sent'], 0);
  });
  test('envelopes carry the provided keyed run id (B2 join key)', () async {
    final state = Memory(), api = Api();
    await uploader(state, api).run(
      inputs: [input()],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(api.sent, hasLength(1));
    expect(api.sent.single['run_id'], '11111111-1111-4111-8111-111111111111');
  });
  test('waiting receipts are re-polled when due and honor the poll interval',
      () async {
    final state = Memory(), api = Api();
    var tick = DateTime.utc(2026, 10, 28);
    V3Upload create() => V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
          api: api,
          state: state,
          session: () async => issued(),
          sequence: (_) async => 1,
          sign: (_) async =>
              Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          now: () => tick,
        );
    Future<Map<String, int>> run(List<Map<String, Object?>> inputs) =>
        create().run(
          inputs: inputs,
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
    final first = await run([input()]);
    expect(first['acked'], 1);
    expect(first['waiting'], 1);
    // 5분 뒤에는 아직 due가 아니다. 재조회 결과는 별도 키에 든다.
    tick = tick.add(const Duration(minutes: 5));
    final idle = await run([]);
    expect(idle['repolled_waiting'], isNull);
    expect(idle['waiting'], 0);
    // 15분이 지나면 due: 영수증만 다시 조회하고 envelope은 보내지 않는다.
    tick = tick.add(const Duration(minutes: 11));
    final repolled = await run([]);
    expect(repolled['repolled_waiting'], 1);
    expect(repolled['waiting'], 0);
    expect(repolled['sent'], 0);
    expect(api.sent, hasLength(1));
    // 공개로 바뀌면 repolled_published에 들고, 그 뒤에는 다시 묻지 않는다.
    api.receiptState = 'published';
    tick = tick.add(const Duration(minutes: 16));
    final published = await run([]);
    expect(published['repolled_published'], 1);
    final quiet = await run([]);
    expect(quiet['repolled_published'], isNull);
    expect(quiet['repolled_waiting'], isNull);
  });
  test('old receipt rows without due keys are polled once after migration',
      () async {
    final state = Memory(), api = Api();
    var tick = DateTime.utc(2026, 10, 28);
    V3Upload create() => V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
          api: api,
          state: state,
          session: () async => issued(),
          sequence: (_) async => 1,
          sign: (_) async =>
              Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          now: () => tick,
        );
    Future<Map<String, int>> run(List<Map<String, Object?>> inputs) =>
        create().run(
          inputs: inputs,
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
    await run([input()]);
    final id = ((api.sent.single['events'] as List).single
        as Map)['event_id'] as String;
    // 옛 형식 행을 흉내: due 키와 이관 표시를 지우고 시각을 과거로 둔다.
    await state.remove('receipt_due:$id');
    await state.remove('receipt_due_backfilled');
    final row = (await state.read('receipt:$id'))!;
    await state.write('receipt:$id', {
      ...row,
      '_next_poll_ms': tick.millisecondsSinceEpoch,
    });
    tick = tick.add(const Duration(hours: 1));
    final repolled = await run([]);
    expect(repolled['repolled_waiting'], 1);
    expect(await state.read('receipt_due:$id'), isNotNull);
  });
  test('a run stays within the uid 60/min budget with batched receipts',
      () async {
    final state = Memory(), api = Api();
    var sessions = 0;
    final u = V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
      api: api,
      state: state,
      session: () async {
        sessions++;
        return issued();
      },
      sequence: (_) async => 1,
      sign: (_) async =>
          Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    final rows = [for (var i = 0; i < 20; i++) input('batch-$i')];
    final first = await u.run(
      inputs: rows,
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(first['acked'], 20);
    // session(nonce+session) 2 + ingest 20 + receipts 1(inline 20건 일괄).
    expect(api.sent, hasLength(20));
    expect(api.receiptCalls, 1);
    expect(api.receiptBatchSizes.single, 20);
    expect(sessions, 1);
    expect(api.sent.length + api.receiptCalls + 2, lessThanOrEqualTo(30));
  });
  test('wrong ACK never commits; wrong receipt cannot publish', () async {
    final state = Memory(), api = Api()..badAck = true;
    final uploader = V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
      api: api,
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    Future<Map<String, int>> run() => uploader.run(
      inputs: [input()],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    final rejected = await run();
    expect(rejected['quarantined'], 1);
    expect(state.rows.keys.where((k) => k.startsWith('ack:')), isEmpty);
    state.rows.clear(); // A separate observation exercises receipt validation.
    api.badAck = false;
    api.badReceipt = true;
    api.receiptState = 'published';
    await expectLater(run(), throwsFormatException);
    expect(state.rows.keys.where((k) => k.startsWith('receipt:')), isEmpty);
  });
  test('oversized raw is isolated and following report reaches ACK', () async {
    final state = Memory(), api = Api();
    final uploader = V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
      api: api,
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    final result = await uploader.run(
      inputs: [input('too_big', 1048576), input('valid')],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(result['blocked'], 1);
    expect(result['acked'], 1);
    expect(api.sent.length, 1);
  });
  test('changed context prevents token/signature/network activity', () async {
    final api = Api();
    final uploader = V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
      api: api,
      state: Memory(),
      session: () async => throw StateError('not called'),
      sequence: (_) async => throw StateError('not called'),
      sign: (_) async => throw StateError('not called'),
      current: () async => false,
    );
    await expectLater(
      uploader.run(
        inputs: [input()],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      ),
      throwsA(isA<V3Failure>()),
    );
    expect(api.sent, isEmpty);
  });
  test('actual emitted request satisfies owner JSON schemas', () async {
    final state = Memory(), api = Api();
    final uploader = V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
      api: api,
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    await uploader.run(
      inputs: [input()],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    final dir = await Directory.systemTemp.createTemp('v3-schema-');
    try {
      final file = File('${dir.path}/synthetic.json');
      await file.writeAsString(jsonEncode(api.sent.single));
      final r = await Process.run('python3', [
        '-W',
        'ignore',
        '-c',
        "import json,sys,pathlib,jsonschema; p=pathlib.Path('contracts/community-ingest-v3').resolve(); s=json.loads((p/'envelope.schema.json').read_text()); docs=[json.loads(f.read_text()) for f in p.glob('*.schema.json')]; store={d[chr(36)+'id']:d for d in docs}; store.update({'https://safemap.worklazy.net/contracts/community-ingest-v3/'+f.name:json.loads(f.read_text()) for f in p.glob('*.schema.json')}); resolver=jsonschema.RefResolver(base_uri=p.as_uri()+'/',referrer=s,store=store,handlers={'https':lambda u:(_ for _ in ()).throw(ValueError('remote schema forbidden'))}); jsonschema.Draft202012Validator(s,resolver=resolver).validate(json.loads(pathlib.Path(sys.argv[1]).read_text())); print('schema PASS')",
        file.path,
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
    } finally {
      await dir.delete(recursive: true);
    }
  }, tags: ['v3-external']);
  test(
    'native DER conversion verifies with independent Node P256 verifier',
    () async {
      final r = await Process.run('node', [
        '-e',
        "const c=require('crypto');let k=c.generateKeyPairSync('ec',{namedCurve:'prime256v1'});console.log(JSON.stringify({key:k.publicKey.export({type:'spki',format:'pem'}),der:c.sign('sha256',Buffer.from('wire-test'),k.privateKey).toString('base64')}));",
      ]);
      expect(r.exitCode, 0);
      final fixture = jsonDecode(r.stdout as String) as Map;
      final p1363 = p1363FromDer(base64Decode(fixture['der'] as String));
      expect(p1363.length, 64);
      final verified = await Process.run('node', [
        '-e',
        "const c=require('crypto');console.log(c.verify('sha256',Buffer.from('wire-test'),{key:process.argv[1],dsaEncoding:'ieee-p1363'},Buffer.from(process.argv[2],'base64')))",
        '--',
        fixture['key'] as String,
        base64Encode(p1363),
      ]);
      expect((verified.stdout as String).trim(), 'true');
      expect(
        () => p1363FromDer([0x30, 6, 2, 1, 0, 2, 1, 1]),
        throwsFormatException,
      );
    },
    tags: ['v3-external'],
  );
  test('resume_inactive_precedes_ack_and_receipt', () async {
    // marker × ACK 유무/일치 × receipt 없음/pending/published/not_public →
    // marker 우선, HTTP·서명 0, healthy 진행 (v3 §2 Skip).
    final state = Memory(), api = Api();
    var signs = 0;
    V3Upload create() => V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
      api: api,
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async {
        signs++;
        return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
      },
      current: () async => true,
    );
    Future<Map<String, int>> run(List<Map<String, Object?>> inputs) =>
        create().run(
          inputs: inputs,
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
    // q1: 정상 캐시 쌍을 만든 뒤 marker+active 공존·published receipt로 둔다.
    // ACK 유무·일치·receipt 상태와 무관하게 marker가 우선해야 한다.
    await run([input('q1src')]);
    final qId =
        ((api.sent.single['events'] as List).single as Map)['event_id']
            as String;
    final qBody = (api.sent.single as Map).cast<String, Object?>();
    await state.write('batch:$qId', qBody);
    await state.write('quarantined:$qId', {
      'reason': 'test_marker_precedence',
      'request_id': qBody['request_id'],
      'quarantined_at_ms': DateTime.now().toUtc().millisecondsSinceEpoch,
    });
    await state.write('receipt:$qId', {
      'state': 'published',
      'attested': true,
      'receipt_id': '44444444-4444-4444-8444-444444444444',
      '_next_poll_ms': DateTime.now().toUtc().millisecondsSinceEpoch,
    });
    for (final ackKind in ['none', 'bound', 'mismatch']) {
      for (final receiptKind in [
        'none',
        'parse_pending',
        'published',
        'not_public',
      ]) {
        final id = 'matrix-$ackKind-$receiptKind';
        final ev = Map<String, Object?>.from(
          (qBody['events'] as List).single as Map,
        )..['event_id'] = id;
        final body = {
          ...qBody,
          'events': [ev],
        };
        await state.write('batch:$id', body);
        if (ackKind != 'none') {
          final template = (await state.read('ack:$qId'))!;
          await state.write('ack:$id', {
            ...template,
            'request_id': body['request_id'],
            'request_digest': ackKind == 'bound'
                ? v3HashForRequest(body)
                : '0' * 64,
            'results': [
              {
                ...((template['results'] as List).single as Map)
                    .cast<String, Object?>(),
                'event_id': id,
              },
            ],
          });
        }
        if (receiptKind != 'none') {
          await state.write('receipt:$id', {
            'state': receiptKind,
            'attested': true,
          });
        }
        await state.write('quarantined:$id', {'reason': 'matrix'});
        await state.write('receipt_due:$id', {'ms': 0});
      }
    }
    // good: ACK 없는 유효 pending (원본 보존 → ResendExact 후보).
    // Api.lose는 첫 ingest에만 발동하므로 직접 batch를 쓴다.
    final goodEvent = await V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
      api: NoApi(),
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    ).event(input('goodsrc'));
    final goodId = goodEvent['event_id'] as String;
    final goodEnvelope = v3Envelope(
      session: issued(),
      events: [goodEvent],
      sequence: 1,
      runId: '11111111-1111-4111-8111-111111111111',
      version: '2.7.0',
      trigger: 'manual',
    );
    final goodSigned = await signV3Batch(
      goodEnvelope,
      (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    );
    await state.write('batch:$goodId', goodSigned.body);
    final signsBefore = signs;
    final sentBefore = api.sent.length;
    final receiptCallsBefore = api.receiptCalls;
    final resumed = await run([]);
    expect(
      resumed['quarantined'],
      13,
      reason: 'marker dominates all 12 ACK/receipt combinations plus original',
    );
    expect(resumed['sent'], 1, reason: 'healthy ResendExact 계속');
    expect(resumed['acked'], 1);
    expect(api.sent, hasLength(sentBefore + 1));
    expect(
      ((api.sent.last['events'] as List).single as Map)['event_id'],
      goodId,
      reason: '격리 건의 새 서명·새 envelope 금지, healthy만 전송',
    );
    expect(signs, signsBefore, reason: '격리 0서명 + exact replay 0서명');
    expect(
      api.receiptCalls,
      receiptCallsBefore + 1,
      reason: '격리 receipt 조회 0, healthy만 1회',
    );
    expect(
      (await state.read('receipt:$qId'))!['state'],
      'published',
      reason: 'marker가 receipt 관찰보다 우선하고 덮어쓰지 않음',
    );
    expect(
      await state.read('batch:$qId'),
      isNotNull,
      reason: '원본 보존 (in-place 유지, marker로만 제외)',
    );
    expect(await state.read('quarantined:$qId'), isNotNull);
  });

  test('resume_cached_ack_finalizes_without_network_budget', () async {
    // ACK + HTTP budget/backoff/auth 대기 → 로컬 finalize 가능, HTTP 0,
    // 관찰 작업 보존 (v3 §1-9 분리: envelope 예산과 finalize 예산 분리).
    final base = Memory(), api = Api();
    V3Upload failWorker() => V3Upload(
      runId: () async => 'run-id',
      api: api,
      state: FailRemove(base),
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    await expectLater(
      failWorker().run(
        inputs: [input('budgetsrc')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      ),
      throwsA(isA<V3StorageWait>()),
    );
    final id =
        ((api.sent.single['events'] as List).single as Map)['event_id']
            as String;
    expect(await base.read('ack:$id'), isNotNull);
    expect(await base.read('batch:$id'), isNotNull);
    // 네트워크 예산 소진: retry clock을 미래로 둔다.
    await base.write('retry', {
      'after_ms': DateTime.now()
          .toUtc()
          .add(const Duration(hours: 1))
          .millisecondsSinceEpoch,
    });
    final httpBefore = api.sent.length;
    final receiptsBefore = api.receiptCalls;
    V3Upload resumeWorker() => V3Upload(
      runId: () async => 'run-id',
      api: api,
      state: base,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    final resumed = await resumeWorker().run(
      inputs: const [],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(resumed['acked'], 1, reason: '캐시 ACK 로컬 finalize');
    expect(resumed['sent'], 0, reason: '재전송 0');
    expect(api.sent, hasLength(httpBefore), reason: '추가 HTTP 0');
    expect(api.receiptCalls, receiptsBefore, reason: 'receipt 조회 HTTP 0');
    expect(
      await base.read('batch:$id'),
      isNull,
      reason: '검증된 캐시 쌍은 active 정리 (P2-C)',
    );
    expect(await base.read('ack:$id'), isNotNull, reason: 'ACK 보존');
    expect(
      await base.read('tracking:$id'),
      isNotNull,
      reason: '불변 tracking 저장',
    );
    expect(
      await base.read('receipt_due:$id'),
      isNotNull,
      reason: '관찰 작업 보존 (due 인계, HTTP 없이 멱등)',
    );
    expect(resumed['waiting'], 1, reason: 'receipt 조회 대기');
  });

  test('resume_decode_failure_is_per_row', () async {
    // malformed JSON·events 0/복수·타입·version → 전량 decode 중단 없음,
    // 원문 보존, healthy 진행 (v3 §2 QuarantineIntegrity, 행별 안전 열거).
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    const scope = 'owner/dataset/local';
    final state = SqlV3State(db, scope);
    await state.initialize();
    final api = Api();
    V3Upload worker() => V3Upload(
      runId: () async => 'run-id',
      api: api,
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    // healthy pending (Timeout 뒤 원본 보존 → ResendExact).
    api.lose = true;
    await expectLater(
      worker().run(
        inputs: [input('healthysrc')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      ),
      throwsA(isA<TimeoutException>()),
    );
    api.lose = false;
    // 손상 JSON 행: entries()에서 건너뛰고 원본을 지우지 않는다.
    await db.insert('v3_client_state', {
      'scope': scope,
      'key': 'batch:badjson',
      'value': '{invalid json',
    });
    // shape 오류 행들: events 0·복수·event_id 타입 오류.
    await state.write('batch:bad0', {'request_id': 'r0', 'events': []});
    await state.write('batch:badmulti', {
      'request_id': 'rm',
      'events': [
        {'event_id': 'badmulti-a'},
        {'event_id': 'badmulti-b'},
      ],
    });
    await state.write('batch:badtype', {
      'request_id': 'rt',
      'events': [
        {'event_id': 123},
      ],
    });
    await state.write('batch:badver', {
      'request_id': 'rv',
      'storage_version': 999,
      'events': [
        {'event_id': 'badver'},
      ],
    });
    final sentBefore = api.sent.length;
    final resumed = await worker().run(
      inputs: const [],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(resumed['sent'], 1, reason: 'healthy ResendExact 계속');
    expect(
      resumed['quarantined'],
      5,
      reason: 'JSON 1 + shape 3 + version 1 모두 inactive',
    );
    expect(api.sent, hasLength(sentBefore + 1));
    final badRaw = await db.query(
      'v3_client_state',
      columns: ['value'],
      where: 'scope=? AND key=?',
      whereArgs: [scope, 'batch:badjson'],
    );
    expect(badRaw.single['value'], '{invalid json', reason: '손상 원본 보존, 삭제 없음');
    expect(
      (await state.read('quarantined:bad0'))!['reason'],
      'decode_failure_shape',
    );
    expect(
      (await state.read('quarantined:badver'))!['reason'],
      'unsupported_version',
      reason: '손상과 미지원 version은 서로 다른 reason',
    );
  });

  test('resume_ack_classification_is_exclusive', () async {
    // rejected/null receipt·unknown enum·결합 오류 동시 → 거부 조회 0,
    // unknown wait, 결합 오류 우선 (v3 §1-6).
    final state = Memory();
    final api = Api();
    V3Upload eventWorker() => V3Upload(
      runId: () async => 'run-id',
      api: NoApi(),
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    Future<String> setupBatch(String src) async {
      final e = await eventWorker().event(input(src));
      final id = e['event_id'] as String;
      final envelope = v3Envelope(
        session: issued(),
        events: [e],
        sequence: 1,
        runId: 'run-id',
        version: '2.7.0',
        trigger: 'manual',
      );
      final signed = await signV3Batch(
        envelope,
        (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      );
      await state.write('batch:$id', signed.body);
      return id;
    }

    Map<String, Object?> ackFor(
      Map<String, Object?> body,
      String status, {
      bool badRequest = false,
      bool badDigest = false,
      Object? receiptId = 'receipt-x',
    }) => {
      'protocol': 3,
      'request_id': badRequest ? '0' * 32 : body['request_id'],
      'request_digest': badDigest ? '0' * 64 : v3HashForRequest(body),
      'dataset_revision': '1',
      'eligibility_revision': '1',
      'challenge': null,
      'results': [
        {
          'event_id': (body['events'] as List).single['event_id'],
          'status': status,
          'durable': true,
          'attested': true,
          'receipt_id': receiptId,
          'content': {
            'source_report_key': v3SourceKey(
              ((body['events'] as List).single as Map)['source_report_id']
                  as String,
            ),
            'raw_sha256':
                (((body['events'] as List).single as Map)['raw']
                    as Map)['sha256'],
            'supplement_sha256':
                ((body['events'] as List).single as Map)['supplement_sha256'],
            'content_revision': 1,
          },
          'parse_status': 'parsed',
          'publication_status': 'published',
          'not_public_reason': null,
        },
      ],
    };
    // A: 유효 rejected (receipt_id null 가능) → 전송 종결, 거부 조회로 이어가지 않음.
    final aId = await setupBatch('srcA');
    final aBody = (await state.read('batch:$aId'))!;
    await state.write('ack:$aId', ackFor(aBody, 'rejected', receiptId: null));
    // B: 결합 검증 통과 + 미지 enum → unknown wait.
    final bId = await setupBatch('srcB');
    final bBody = (await state.read('batch:$bId'))!;
    await state.write('ack:$bId', ackFor(bBody, 'mystery_unknown'));
    // C: 결합 불일치 + 미지 enum 동시 → 결합 오류 우선 (격리, wait 아님).
    final cId = await setupBatch('srcC');
    final cBody = (await state.read('batch:$cId'))!;
    await state.write(
      'ack:$cId',
      ackFor(cBody, 'mystery_unknown', badRequest: true, badDigest: true),
    );
    V3Upload resumeWorker() => V3Upload(
      runId: () async => 'run-id',
      api: api,
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    final resumed = await resumeWorker().run(
      inputs: const [],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(resumed['blocked'], 1, reason: '유효 rejected 종결');
    expect(resumed['waiting'], 1, reason: 'unknown은 wait');
    expect(resumed['quarantined'], 1, reason: '결합 오류 우선 격리');
    expect(api.sent, isEmpty, reason: '재전송·새 서명 0');
    expect(api.receiptCalls, 0, reason: '거부 조회 0·불일치 receipt 0');
    expect(
      await state.read('receipt:$cId'),
      isNull,
      reason: '불일치 batch로 receipt를 쓰지 않음',
    );
  });

  test('resume_response_transition_matrix', () async {
    // R7 각 code/HTTP/mode 및 모순 조합 → exact replay/갱신/대기/격리 중 하나,
    // 새 서명 허용 조건 명시 (v3 §2 R7 우선 규칙).
    Future<(Memory, Api, String, int)> setupPending() async {
      final state = Memory(), api = Api()..lose = true;
      V3Upload create() => V3Upload(
        runId: () async => 'run-id',
        api: api,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
      );
      await expectLater(
        create().run(
          inputs: [input('rsrc')],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        ),
        throwsA(isA<TimeoutException>()),
      );
      final id =
          ((api.sent.single['events'] as List).single as Map)['event_id']
              as String;
      final bodyBefore = jsonEncode(api.sent.single);
      return (state, api, id, bodyBefore.hashCode);
    }

    // 1) 계약상 확정적인 session 갱신 → 명시 갱신 경로 (새 envelope 허용).
    {
      final (state, api, id, _) = await setupPending();
      final beforeBody = jsonEncode((await state.read('batch:$id'))!);
      final renewApi = ThrowApi(
        ingestError: const V3Failure(
          'upload_session_expired',
          retryable: false,
        ),
      );
      V3Upload create() => V3Upload(
        runId: () async => 'run-id',
        api: renewApi,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
      );
      await expectLater(
        create().run(
          inputs: const [],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        ),
        throwsA(isA<V3Failure>()),
      );
      expect(
        await state.read('batch:$id'),
        isNull,
        reason: '확정적 갱신만 새 envelope 허용 (batch 제거)',
      );
      expect(beforeBody, isNotEmpty);
    }
    // 2) batch-local 결정적 거부 → durable 격리, 자동 재서명 우회 없음.
    {
      final (state, api, id, _) = await setupPending();
      final signsBefore = 1;
      final rejectApi = ThrowApi(
        ingestError: const V3Failure('signature_invalid', retryable: false),
      );
      var signs = signsBefore;
      V3Upload create() => V3Upload(
        runId: () async => 'run-id',
        api: rejectApi,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async {
          signs++;
          return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
        },
        current: () async => true,
      );
      final resumed = await create().run(
        inputs: const [],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(resumed['quarantined'], 1);
      expect(await state.read('quarantined:$id'), isNotNull);
      expect(await state.read('qbatch:$id'), isNotNull, reason: '원본 보존 (q 이동)');
      expect(signs, signsBefore, reason: '무조건 재서명 금지');
      expect(rejectApi.sent, hasLength(1), reason: '1회 시도 뒤 durable 격리, 재시도 0');
    }
    // 3) 응답 유실·429/5xx·budget 소진 → 원 bytes 보존, exact replay.
    {
      final (state, api, id, _) = await setupPending();
      final exactBefore = jsonEncode((await state.read('batch:$id'))!);
      final retryApi = ThrowApi(
        ingestError: const V3Failure('rate_limited', retryable: true),
      );
      V3Upload create() => V3Upload(
        runId: () async => 'run-id',
        api: retryApi,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async => throw StateError('no new signature'),
        current: () async => true,
      );
      await expectLater(
        create().run(
          inputs: const [],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        ),
        throwsA(isA<V3Failure>()),
      );
      expect(
        jsonEncode((await state.read('batch:$id'))!),
        exactBefore,
        reason: '원 bytes 보존, 영구 quarantine 금지',
      );
    }
    // 4) 모순 조합: 결정적 거부 code + reattest mode → code 우선 격리,
    //    mode만으로 갱신하지 않음.
    {
      final (state, api, id, _) = await setupPending();
      final contraApi = ThrowApi(
        ingestError: const V3Failure(
          'request_conflict',
          retryable: false,
          mode: AttestationRetryMode.reattest,
        ),
      );
      var signed = false;
      V3Upload create() => V3Upload(
        runId: () async => 'run-id',
        api: contraApi,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async {
          signed = true;
          return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
        },
        current: () async => true,
      );
      await expectLater(
        create().run(
          inputs: const [],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        ),
        throwsA(isA<V3Failure>()),
      );
      expect(signed, false);
      expect(await state.read('quarantined:$id'), isNull);
      expect(await state.read('batch:$id'), isNotNull);
    }
  });

  test('resume_guard_precedes_revision_allocation', () async {
    // 같은 관측 + head 삭제/교체 + lane 전환 → 새 ID/floor 증가로 guard 우회 불가.
    final state = Memory();
    V3Upload normal() => V3Upload(
      runId: () async => 'run-id',
      api: NoApi(),
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    V3Upload campaign() => V3Upload(
      runId: () async => 'run-id',
      api: NoApi(),
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
      headNamespace: 'campaign:1:',
    );
    final first = await normal().event(input('gsrc'));
    final firstId = first['event_id'] as String;
    expect(first['source_revision'], 1);
    // 같은 intent를 격리한다 (guard 기록).
    final raw = (first['raw'] as Map);
    await quarantineEntry(
      state,
      keyId: firstId,
      reason: 'test_guard',
      sourceReportId: 'gsrc',
      rawSha256: raw['sha256'],
      supplementSha256: first['supplement_sha256'],
    );
    // head가 사라져도 같은 미해결 관측인지 확인할 영속 근거가 guard에 남는다.
    await state.remove('head:gsrc');
    // 같은 A 반복: guard 적중 → 재발급 차단.
    await expectLater(
      normal().event(input('gsrc')),
      throwsA(predicate((e) => e is StateError && e.message == 'quarantined')),
    );
    // The retired lane is rejected before allocation as well. The normal
    // quarantine check above remains required, and no old guard is changed.
    final beforeRetiredLane = jsonEncode(state.rows);
    await expectLater(
      campaign().event(input('gsrc')),
      throwsA(predicate((e) => e is StateError && e.message == 'feature_retired')),
    );
    expect(jsonEncode(state.rows), beforeRetiredLane);
    // revision이 올라가지 않았고 새 head가 생기지 않았다.
    expect(await state.read('head:gsrc'), isNull);
    expect(await state.read('head:campaign:1:gsrc'), isNull);
    expect((await state.read('rev:gsrc'))?['max'], 1);
  });

  test('resume_inactive_cursor_does_not_starve_live_work', () async {
    // marker 다수 뒤 healthy batch/due → 유효 query 기준 예산, cursor 전진,
    // batch/head nextDue 일치 (v3 §2 Skip + P2-B).
    final state = Memory(), api = Api();
    V3Upload create() => V3Upload(
      runId: () async => 'run-id',
      api: api,
      state: state,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    // marker 5건이 앞에 있어도 뒤의 정상 batch가 진행해야 한다.
    for (var i = 0; i < 5; i++) {
      await state.write('batch:bad$i', {
        'request_id': 'r$i',
        'events': [
          {'event_id': 'bad$i'},
        ],
      });
      await state.write('quarantined:bad$i', {'reason': 'test_cursor'});
    }
    api.lose = true;
    await expectLater(
      create().run(
        inputs: [input('livesrc')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      ),
      throwsA(isA<TimeoutException>()),
    );
    api.lose = false;
    final dueBefore = await v3NextDue(state, now: DateTime.now().toUtc());
    expect(dueBefore, isNotNull, reason: '격리는 제외하고 healthy batch/head는 due');
    final resumed = await create().run(
      inputs: const [],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(resumed['quarantined'], 5);
    expect(resumed['sent'], 1, reason: 'cursor가 marker를 건너뛰고 live 진행');
    expect(resumed['acked'], 1);
    final dueAfter = await v3NextDue(state, now: DateTime.now().toUtc());
    expect(dueAfter, isNotNull, reason: 'receipt pending due 유지');
    expect(
      dueAfter!.isAfter(DateTime.now().toUtc()),
      true,
      reason: 'batch/head nextDue 일치 (즉시 재실행 없음)',
    );
  });

  test('resume_receipt_repair_preserves_not_public_due', () async {
    // not_public due 저장 중단·attested=false → 24시간 due 유지,
    // 문자열만으로 종결 금지 (v3 §2·§5).
    final state = Memory();
    final now = DateTime.now().toUtc();
    // not_public (attested) : 저장된 다음 시각으로 due 유지/복구.
    await state.write('head:x1', {
      'revision': 1,
      'content': 'c1',
      'binding': null,
      'event': {'event_id': 'x1'},
    });
    await state.write('ack:x1', {
      'results': [
        {'status': 'stored', 'receipt_id': 'r1'},
      ],
    });
    final nextMs = now.add(const Duration(hours: 24)).millisecondsSinceEpoch;
    await state.write('receipt:x1', {
      'state': 'not_public',
      'attested': true,
      'receipt_id': 'r1',
      '_next_poll_ms': nextMs,
    });
    // receipt_due 행 없이도 (저장 중단 시뮬레이션) receipt 시각으로 due 복구.
    final due1 = await v3NextDue(state, now: now);
    expect(due1, isNotNull, reason: 'not_public은 due 제거가 아님');
    expect(due1!.millisecondsSinceEpoch, nextMs);
    // attested=false는 terminal 문자열만으로 종결하지 않는다.
    await state.write('head:x2', {
      'revision': 1,
      'content': 'c2',
      'binding': null,
      'event': {'event_id': 'x2'},
    });
    await state.write('ack:x2', {
      'results': [
        {'status': 'stored', 'receipt_id': 'r2'},
      ],
    });
    await state.write('receipt:x2', {
      'state': 'published',
      'attested': false,
      'receipt_id': 'r2',
      '_next_poll_ms': now.millisecondsSinceEpoch,
    });
    final due2 = await v3NextDue(state, now: now);
    expect(due2, isNotNull, reason: 'attested=false는 문자열만으로 종결 금지');

    // Real receipt-save/due-write failure: SQLite must roll back both rows.
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('v3-notpublic-');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/state.db';
    var db = await databaseFactoryFfi.openDatabase(path);
    var sql = SqlV3State(db, 'scope');
    await sql.initialize();
    final api = InterveningApi()..receiptState = 'not_public';
    var tick = DateTime.utc(2026, 11, 2);
    V3Upload worker() => V3Upload(api: api, state: sql, session: () async => issued(),
      sequence: (_) async => 1, sign: (_) async => Uint8List.fromList([0x30,6,2,1,1,2,1,1]),
      current: () async => true, runId: () async => 'run', now: () => tick);
    api.beforeReceiptReturn = (_) async {
      await db.execute("CREATE TRIGGER receipt_failure BEFORE INSERT ON v3_client_state WHEN substr(NEW.key,1,12)='receipt_due:' BEGIN SELECT RAISE(FAIL,'synthetic'); END");
    };
    await expectLater(worker().run(inputs: [input('notpublic')], version: '2.7.0', trigger: 'manual', datasetKey: 'a' * 64),
      throwsA(isA<V3StorageWait>()));
    final id = ((api.sent.single['events'] as List).single as Map)['event_id'] as String;
    expect(await sql.read('receipt:$id'), isNull, reason: 'receipt and due commit together');
    expect(await sql.read('tracking:$id'), isNotNull); expect(await sql.read('batch:$id'), isNull);
    await db.close();
    db = await databaseFactoryFfi.openDatabase(path);
    addTearDown(db.close);
    sql = SqlV3State(db, 'scope');
    await db.execute('DROP TRIGGER receipt_failure');
    api.beforeReceiptReturn = null;
    await sql.remove('retry');
    await worker().run(inputs: const [], version: '2.7.0', trigger: 'manual', datasetKey: 'a' * 64);
    final next = tick.add(const Duration(hours: 24)).millisecondsSinceEpoch;
    expect((await sql.read('receipt_due:$id'))!['ms'], next);
    // A legacy crash after receipt save but before due write restores EXACT time,
    // even after the one-time migration marker has already been written.
    await sql.remove('receipt_due:$id');
    final calls = api.receiptCalls;
    await worker().run(inputs: const [], version: '2.7.0', trigger: 'manual', datasetKey: 'a' * 64);
    expect((await sql.read('receipt_due:$id'))!['ms'], next);
    expect(api.receiptCalls, calls, reason: 'not_public fresh query is suppressed');
    tick = tick.add(const Duration(hours: 25));
    api.receiptState = 'published';
    await worker().run(inputs: const [], version: '2.7.0', trigger: 'manual', datasetKey: 'a' * 64);
    expect((await sql.read('receipt:$id'))!['state'], 'published');
    expect(await sql.read('receipt_due:$id'), isNull);
  });

  test('resume_legacy_quarantine_and_late_response', () async {
    // marker+active / marker+q 누락 / 기존 q 충돌 / 늦은 응답 → 비전송 복구,
    // evidence_missing 보존, no-replace·비활성 유지 (v3 §2·§6·§8).
    // (a) marker+active 공존: HTTP 없이 idempotent, healthy 계속.
    {
      final state = Memory(), api = Api();
      V3Upload create() => V3Upload(
        runId: () async => 'run-id',
        api: api,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
      );
      await create().run(
        inputs: [input('legacysrc')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      final id =
          ((api.sent.single['events'] as List).single as Map)['event_id']
              as String;
      final body = (api.sent.single as Map).cast<String, Object?>();
      await state.write('batch:$id', body);
      await state.write('quarantined:$id', {'reason': 'legacy_marker_active'});
      final sentBefore = api.sent.length;
      final resumed = await create().run(
        inputs: const [],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(resumed['quarantined'], 1);
      expect(api.sent, hasLength(sentBefore), reason: '비전송 복구, HTTP 0');
      expect(await state.read('batch:$id'), isNotNull, reason: '원본 삭제 0');
    }
    // (b) marker+q 누락: evidence_missing으로 보존, 자동 해제 금지.
    {
      final state = Memory(), api = Api();
      V3Upload create() => V3Upload(
        runId: () async => 'run-id',
        api: api,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
      );
      await state.write('quarantined:evm', {
        'reason': 'legacy_evidence_missing',
        'quarantined_at_ms': DateTime.now().toUtc().millisecondsSinceEpoch,
      });
      final resumed = await create().run(
        inputs: const [],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(
        await state.read('quarantined:evm'),
        isNotNull,
        reason: '자동 해제 금지',
      );
      expect(api.sent, isEmpty);
      expect(resumed['sent'], 0);
      expect((await state.read('quarantined:evm'))!['evidence'], 'missing');
    }
    // (c) 기존 q 충돌: no-replace, 새 증거를 삭제하지 않는 비파괴 경로.
    {
      final state = Memory(), api = Api();
      await state.write('qbatch:kq', {'old': 'evidence'});
      await state.write('batch:kq', {
        'request_id': 'new-r',
        'connection_id': '55555555-5555-4555-8555-555555555555',
        'consent_grant_id': '66666666-6666-4666-8666-666666666666',
        'writer_epoch': 7,
        'events': [
          {'event_id': 'kq'},
        ],
      });
      await state.write('ack:kq', {
        'protocol': 3,
        'request_id': 'other-r',
        'request_digest': '0' * 64,
        'dataset_revision': '1',
        'eligibility_revision': '1',
        'challenge': null,
        'results': [
          {
            'event_id': 'kq',
            'status': 'stored',
            'durable': true,
            'attested': true,
            'receipt_id': 'rx',
            'content': {},
            'parse_status': 'p',
            'publication_status': 'p',
            'not_public_reason': null,
          },
        ],
      });
      V3Upload create() => V3Upload(
        runId: () async => 'run-id',
        api: api,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
      );
      final resumed = await create().run(
        inputs: const [],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(resumed['quarantined'], 1);
      expect(
        (await state.read('qbatch:kq'))!['old'],
        'evidence',
        reason: '기존 q 증거 no-replace',
      );
      expect(
        await state.read('batch:kq'),
        isNotNull,
        reason: '새 증거를 삭제하지 않음 (비파괴)',
      );
      expect(api.sent, isEmpty);
    }
    // (d) 늦은 응답: marker 뒤 늦은 ACK는 active queue/marker를 되살리지 않음.
    {
      final state = Memory(), api = Api();
      await state.write('batch:late1', {
        'request_id': 'rlate',
        'events': [
          {'event_id': 'late1'},
        ],
      });
      await state.write('quarantined:late1', {'reason': 'early_marker'});
      // 늦게 도착한 ACK (결합이 맞아도 marker가 우선).
      await state.write('ack:late1', {
        'protocol': 3,
        'request_id': 'rlate',
        'request_digest': v3HashForRequest((await state.read('batch:late1'))!),
        'dataset_revision': '1',
        'eligibility_revision': '1',
        'challenge': null,
        'results': [
          {
            'event_id': 'late1',
            'status': 'stored',
            'durable': true,
            'attested': true,
            'receipt_id': 'rlate-r',
            'content': {
              'source_report_key': 'k',
              'raw_sha256': 'r',
              'supplement_sha256': 's',
              'content_revision': 1,
            },
            'parse_status': 'p',
            'publication_status': 'p',
            'not_public_reason': null,
          },
        ],
      });
      V3Upload create() => V3Upload(
        runId: () async => 'run-id',
        api: api,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
      );
      final resumed = await create().run(
        inputs: const [],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(resumed['quarantined'], 1, reason: '역사 증거와 활성화 분리');
      expect(api.sent, isEmpty);
      expect(api.receiptCalls, 0);
      expect(await state.read('receipt:late1'), isNull);
      expect(await state.read('quarantined:late1'), isNotNull);
    }
  });

  test('resume_quarantine_minimum_storage_rules', () async {
    // D32 최소 규칙: marker 16KiB 이내·raw 원문 금지·반복 증거 중복 복사 금지·
    // 자동 삭제 금지·저장 실패 typed wait·원본 삭제 0 (v3 §9).
    final state = Memory();
    // 16KiB·raw 금지: marker에는 원문을 넣지 않고 해시·ID만 둔다.
    await quarantineEntry(
      state,
      keyId: 'min1',
      body: {
        'request_id': 'rmin1',
        'events': [
          {'event_id': 'min1'},
        ],
      },
      reason: 'test_min',
      sourceReportId: 'smin1',
      rawSha256: 'a' * 64,
      supplementSha256: 'b' * 64,
    );
    final marker = (await state.read('quarantined:min1'))!;
    expect(jsonEncode(marker).length, lessThan(16 * 1024));
    expect(marker.containsKey('raw'), false);
    expect(marker.containsKey('body'), false);
    expect(marker['raw_sha256'], 'a' * 64);
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final sql = SqlV3State(db, 'metadata-limit');
    await sql.initialize();
    await expectLater(
      quarantineEntry(
        sql,
        keyId: 'overflow',
        body: {'request_id': 'r'},
        reason: 'test',
        sourceReportId: '가' * 7000,
      ),
      throwsA(isA<V3StorageWait>()),
    );
    expect(
      await sql.entries(''),
      isEmpty,
      reason: '16KiB is UTF8 bytes; no partial evidence on failure',
    );
    // 중복: 같은 K 반복 격리는 증거를 중복 복사하지 않는다 (idempotent·no-replace).
    final qBefore = await state.read('qbatch:min1');
    await quarantineEntry(
      state,
      keyId: 'min1',
      body: {
        'request_id': 'rmin1-different',
        'events': [
          {'event_id': 'min1'},
        ],
      },
      reason: 'test_min_repeat',
      sourceReportId: 'smin1',
      rawSha256: 'a' * 64,
      supplementSha256: 'b' * 64,
    );
    expect(await state.read('qbatch:min1'), qBefore, reason: '동일 증거 재복사 없음');
    // 자동 삭제 금지: 나이와 무관하게 marker·q가 남아 있다.
    expect(await state.read('quarantined:min1'), isNotNull);
    expect(await state.read('qbatch:min1'), isNotNull);
    // 저장 실패: tracking 쓰기 실패 시 원본 삭제 0·성공 계수 0 (typed wait).
    // batch+ACK는 직접 써서 tracking 없는 상태로 만든다 (FailRemove 경유 시
    // tracking이 먼저 쓰여 원자성 전제가 깨진다).
    final base = Memory(), api = Api();
    final setupEvent = await V3Upload(
      runId: () async => 'run-id',
      api: NoApi(),
      state: base,
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    ).event(input('storagesrc'));
    final sid = setupEvent['event_id'] as String;
    final setupEnvelope = v3Envelope(
      session: issued(),
      events: [setupEvent],
      sequence: 1,
      runId: 'run-id',
      version: '2.7.0',
      trigger: 'manual',
    );
    final setupSigned = await signV3Batch(
      setupEnvelope,
      (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    );
    await base.write('batch:$sid', setupSigned.body);
    final setupDigest = v3HashForRequest(setupSigned.body);
    await base.write('ack:$sid', {
      'protocol': 3,
      'request_id': setupSigned.body['request_id'],
      'request_digest': setupDigest,
      'dataset_revision': '1',
      'eligibility_revision': '1',
      'challenge': null,
      'results': [
        {
          'event_id': sid,
          'status': 'stored',
          'durable': true,
          'attested': true,
          'receipt_id': '44444444-4444-4444-8444-444444444444',
          'content': {
            'source_report_key': v3SourceKey('storagesrc'),
            'raw_sha256': (setupEvent['raw'] as Map)['sha256'],
            'supplement_sha256': setupEvent['supplement_sha256'],
            'content_revision': setupEvent['source_revision'],
          },
          'parse_status': 'pending',
          'publication_status': 'pending',
          'not_public_reason': null,
        },
      ],
    });
    V3Upload failFinalize() => V3Upload(
      runId: () async => 'run-id',
      api: api,
      state: FailTrackingWrite(base),
      session: () async => issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    await expectLater(
      failFinalize().run(
        inputs: const [],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      ),
      throwsA(isA<V3StorageWait>()),
    );
    expect(await base.read('batch:$sid'), isNotNull, reason: '실패 시 원본 삭제 0');
    expect(await base.read('tracking:$sid'), isNull);
  });
  test('resume_session_renewal_keeps_event_and_origin', () async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('v3-session-renewal-');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/state.db';
    var db = await databaseFactoryFfi.openDatabase(path);
    var state = SqlV3State(db, 'scope');
    await state.initialize();
    var signs = 0;
    V3Upload worker(V3Api api, String operationRun) => V3Upload(api: api, state: state, session: () async => issued(),
      sequence: (_) async => signs + 1, sign: (_) async { signs++; return Uint8List.fromList([0x30,6,2,1,1,2,1,1]); },
      current: () async => true, runId: () async => operationRun);
    final lost = Api()..lose = true;
    await expectLater(worker(lost, '11111111-1111-4111-8111-111111111111').run(inputs: [input('renew-source')], version: '2.7.0', trigger: 'manual',
      datasetKey: 'a' * 64), throwsA(isA<TimeoutException>()));
    final original = lost.sent.single;
    final event = (original['events'] as List).single as Map;
    final id = event['event_id'] as String;
    await expectLater(worker(ThrowApi(ingestError: const V3Failure('upload_session_expired', retryable: false, httpStatus: 401)), '22222222-2222-4222-8222-222222222222').run(
      inputs: const [], version: '2.7.0', trigger: 'manual', datasetKey: 'a' * 64), throwsA(isA<V3Failure>()));
    expect(await state.read('batch:$id'), isNull);
    expect((await state.read('renewal:$id'))!['body'], original);
    await state.remove('head:renew-source');
    await db.close();
    db = await databaseFactoryFfi.openDatabase(path);
    addTearDown(db.close);
    state = SqlV3State(db, 'scope');
    expect(await v3NextDue(state, now: DateTime.now()), isNotNull, reason: 'renewal is discoverable work without a head');
    final api = Api()..receiptState = 'published';
    final result = await worker(api, '22222222-2222-4222-8222-222222222222').run(inputs: const [], version: '2.7.0', trigger: 'manual', datasetKey: 'a' * 64);
    expect(result['sent'], 1); expect(signs, 2, reason: 'only definitive renewal authorizes a new envelope');
    final replacement = api.sent.single;
    expect(replacement['events'], original['events']); expect(replacement['request_id'], isNot(original['request_id']));
    expect(replacement['purpose'], 'upload'); expect(replacement['campaign_generation'], isNull);
    expect(replacement['manifest_version'], isNull); expect(replacement['run_id'], original['run_id']);
    expect((await state.read('receipt:$id'))!['_head_namespace'], '');
    expect(await state.read('head:renew-source'), isNull); expect(await v3NextDue(state, now: DateTime.now()), isNull);
  });

  test('resume_http_status_code_mode_matrix', () async {
    final cases = <(V3Failure, String)>[
      (
        const V3Failure(
          'upload_session_expired',
          retryable: false,
          httpStatus: 401,
        ),
        'renew',
      ),
      (
        const V3Failure(
          'upload_session_expired',
          retryable: true,
          httpStatus: 500,
        ),
        'wait',
      ),
      (
        const V3Failure(
          'upload_session_expired',
          retryable: false,
          httpStatus: 401,
          mode: AttestationRetryMode.sameRequest,
        ),
        'wait',
      ),
      (
        const V3Failure(
          'upload_session_expired',
          retryable: false,
          httpStatus: 409,
        ),
        'wait',
      ),
      (
        const V3Failure('signature_invalid', retryable: false, httpStatus: 403),
        'quarantine',
      ),
      (
        const V3Failure('signature_invalid', retryable: true, httpStatus: 503),
        'wait',
      ),
      (
        const V3Failure(
          'signature_invalid',
          retryable: false,
          httpStatus: 403,
          mode: AttestationRetryMode.reattest,
        ),
        'wait',
      ),
      (
        const V3Failure('request_conflict', retryable: false, httpStatus: 409),
        'quarantine',
      ),
      (
        const V3Failure('request_conflict', retryable: true, httpStatus: 429),
        'wait',
      ),
      (
        const V3Failure('needs_auth', retryable: false, httpStatus: 401),
        'wait',
      ),
      (
        const V3Failure(
          'future_error',
          retryable: false,
          httpStatus: 400,
          mode: AttestationRetryMode.reattest,
        ),
        'wait',
      ),
    ];
    for (final (error, expected) in cases) {
      final state = Memory();
      final setup = Api()..lose = true;
      V3Upload worker(V3Api api) => V3Upload(
        api: api,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        runId: () async => 'run',
      );
      await expectLater(
        worker(setup).run(
          inputs: [input()],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        ),
        throwsA(isA<TimeoutException>()),
      );
      final body = setup.sent.single;
      final id = ((body['events'] as List).single as Map)['event_id'] as String;
      final api = ThrowApi(ingestError: error);
      final pending = worker(api).run(
        inputs: const [],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      if (expected == 'quarantine') {
        expect((await pending)['quarantined'], 1);
      } else {
        await expectLater(pending, throwsA(isA<V3Failure>()));
      }
      expect(
        api.sent.single,
        body,
        reason: '${error.code} uses exact original bytes',
      );
      if (expected == 'renew') {
        expect(await state.read('batch:$id'), isNull);
        expect(await state.read('renewal:$id'), isNotNull);
      } else {
        expect(await state.read('batch:$id'), body);
      }
      expect(
        await state.read('quarantined:$id'),
        expected == 'quarantine' ? isNotNull : isNull,
      );
    }
  });

  test(
    'resume_late_responses_cannot_reactivate_or_delete_replaced_batch',
    () async {
      for (final change in ['marker', 'replacement', 'unknown_replacement', 'mismatch_replacement']) {
        final state = Memory();
        final api = InterveningApi()
          ..unknownAck = change == 'unknown_replacement'
          ..badAck = change == 'mismatch_replacement';
        api.afterIngest = (body) async {
          final id =
              ((body['events'] as List).single as Map)['event_id'] as String;
          if (change == 'marker') {
            await state.write('quarantined:$id', {'reason': 'concurrent'});
          } else {
            await state.write('batch:$id', {...body, 'run_id': 'replacement'});
          }
        };
        final result =
            await V3Upload(
              api: api,
              state: state,
              session: () async => issued(),
              sequence: (_) async => 1,
              sign: (_) async =>
                  Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
              current: () async => true,
              runId: () async => 'run',
            ).run(
              inputs: [input()],
              version: '2.7.0',
              trigger: 'manual',
              datasetKey: 'a' * 64,
            );
        final id =
            ((api.sent.single['events'] as List).single as Map)['event_id']
                as String;
        expect(result['sent'], 0);
        expect(await state.read('tracking:$id'), isNull);
        expect(await state.read('ack:$id'), isNull);
        expect(await state.read('receipt_due:$id'), isNull);
        expect(await state.read('batch:$id'), isNotNull);
        expect(await state.entries('late_ack:$id:'), hasLength(1));
        expect(api.receiptCalls, 0);
      }
      final state = Memory(), api = InterveningApi();
      api.beforeReceiptReturn = (id) async =>
          state.write('quarantined:$id', {'reason': 'late_receipt'});
      await V3Upload(
        api: api,
        state: state,
        session: () async => issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        runId: () async => 'run',
      ).run(
        inputs: [input()],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      final id =
          ((api.sent.single['events'] as List).single as Map)['event_id']
              as String;
      expect(await state.read('receipt:$id'), isNull);
      expect(await state.entries('late_receipt:$id:'), hasLength(1));
      expect(await v3NextDue(state, now: DateTime.now()), isNull);
    },
  );
}

class InterveningApi extends Api {
  bool unknownAck = false;
  Future<void> Function(Map<String, Object?> body)? afterIngest;
  Future<void> Function(String id)? beforeReceiptReturn;
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    final result = await super.post(route, body, compressed: compressed);
    if (route.endsWith('/receipts')) {
      for (final id in (body['event_ids'] as List).cast<String>()) {
        await beforeReceiptReturn?.call(id);
      }
    } else {
      if (unknownAck) ((result['results'] as List).single as Map)['status'] = 'future_status';
      await afterIngest?.call(body);
    }
    return result;
  }
}
