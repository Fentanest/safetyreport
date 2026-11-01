import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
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
  }) => V3Upload(
    runId: () async => '11111111-1111-4111-8111-111111111111',
    state: state,
    api: api,
    session: () async => (session ?? issued)(),
    sequence: (_) async => 1,
    sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    current: () async => true,
    now: now,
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
    'pending old binding is archived without rewriting signed bytes',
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
      expect(api.sent, hasLength(2));
      final first = (api.sent.first['events'] as List).single as Map;
      final last = (api.sent.last['events'] as List).single as Map;
      expect(last['event_id'], isNot(first['event_id']));
      expect(last['source_revision'], 2);
      expect(
        jsonEncode(await state.read('superseded:${first['event_id']}')),
        original,
      );
      expect(await state.read('batch:${first['event_id']}'), isNull);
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
    await expectLater(run(), throwsFormatException);
    expect(state.rows.keys.where((k) => k.startsWith('ack:')), isEmpty);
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
}
