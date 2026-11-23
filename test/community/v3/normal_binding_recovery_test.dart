import 'dart:io';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/binding_recovery.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'upload_test.dart' as fixture;

class _TraceApi extends fixture.Api {
  final calls = <({String route, Map<String, Object?> body})>[];
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) {
    calls.add((route: route, body: body));
    return super.post(route, body, compressed: compressed);
  }
}

/// Models the existing RPC order: cached request lookup, active original
/// session, then binding under the account lock. A delayed original may commit
/// after the first lookup miss; the recovery must inspect its result again.
class _Peer {
  _Peer(this.origin);
  final Map<String, Object?> origin;
  Map<String, Object?>? ack;
  bool stored = false, expired = false, race = false;
  String? denial;
  int effects = 0, rawRequests = 0, reads = 0;
  Future<void> commitOriginal() async {
    if (stored) {
      return;
    }
    ack = await fixture.Api().post(
      'community-ingest-v3',
      origin,
      compressed: true,
    );
    stored = true;
    effects++;
  }

  late final client = MockClient((request) async {
    final bytes = request.headers['content-encoding'] == 'gzip'
        ? gzip.decode(request.bodyBytes)
        : request.bodyBytes;
    final body = (jsonDecode(utf8.decode(bytes)) as Map)
        .cast<String, Object?>();
    if (request.url.path.endsWith('/receipts')) {
      reads++;
      final event = (origin['events'] as List).single as Map;
      return http.Response(
        jsonEncode({
          'protocol': 3,
          'results': [
            {
              'event_id': event['event_id'],
              'state': stored ? 'published' : 'unknown',
              'attested': stored,
              'receipt_id': stored
                  ? '44444444-4444-4444-8444-444444444444'
                  : null,
              'content': stored
                  ? {
                      'source_report_key': v3SourceKey(
                        event['source_report_id'] as String,
                      ),
                      'raw_sha256': (event['raw'] as Map)['sha256'],
                      'supplement_sha256': event['supplement_sha256'],
                      'content_revision': event['source_revision'],
                    }
                  : null,
              'not_public_reason': null,
            },
          ],
        }),
        200,
      );
    }
    rawRequests++;
    expect(
      body,
      origin,
      reason: 'exact recovery must preserve the signed request',
    );
    if (ack != null) {
      return http.Response(jsonEncode(ack), 200);
    }
    if (race) {
      race = false;
      await commitOriginal();
      // The first context read already missed; this call can still return a
      // binding rejection. A post-rejection lookup must recover the real commit.
    }
    final code =
        denial ?? (expired ? 'upload_session_expired' : 'writer_superseded');
    return http.Response(
      jsonEncode({
        'error': {
          'code': code,
          'retryable': false,
          'request_id': '99999999-9999-4999-8999-999999999999',
        },
      }),
      {'writer_superseded', 'session_binding_mismatch'}.contains(code)
          ? 409
          : 403,
    );
  });
  V3Http transport() => V3Http(
    origin: 'https://example.invalid',
    publicKey: 'synthetic',
    client: client,
    token: ({rejected}) async => 'synthetic',
    current: () async => true,
  );
}

class _LocalRefusal implements V3Api {
  _LocalRefusal(this.inner);
  final V3Api inner;
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) {
    if (route == 'community-ingest-v3') {
      throw const V3Failure(
        'writer_superseded',
        httpStatus: 409,
        retryable: false,
      );
    }
    return inner.post(route, body, compressed: compressed);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late SqlV3State state;
  late fixture.Api api;
  final oldBinding = {
    'connection_id': '55555555-5555-4555-8555-555555555555',
    'consent_grant_id': '66666666-6666-4666-8666-666666666666',
    'writer_epoch': 7,
  };
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('normal-binding-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    state = SqlV3State(store.db, 'synthetic-scope');
    await state.initialize();
    api = fixture.Api()
      ..lose = true
      ..receiptState = 'published';
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  V3Upload worker() => V3Upload(
    api: api,
    state: state,
    session: () async => fixture.issued(),
    sequence: (_) async => 1,
    sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    current: () async => true,
    runId: () async => '11111111-1111-4111-8111-111111111111',
  );
  test(
    'stored C with neither ACK nor receiptId survives a binding rotation',
    () async {
      await expectLater(
        worker().run(
          inputs: [fixture.input()],
          version: '2.7.5',
          trigger: 'realtime',
          datasetKey: 'a' * 64,
          binding: oldBinding,
        ),
        throwsA(anything),
      );
      final batch = (await state.entries('batch:')).values.single;
      final event =
          ((batch['events'] as List).single as Map)['event_id'] as String;
      expect(await state.read('ack:$event'), isNull);
      expect(await state.read('receipt:$event'), isNull);
      api.lose = false;
      final rotated = {
        ...oldBinding,
        'connection_id': '77777777-7777-4777-8777-777777777777',
        'writer_epoch': 8,
      };
      await worker().run(
        inputs: [],
        version: '2.7.5',
        trigger: 'recovery',
        datasetKey: 'a' * 64,
        binding: rotated,
      );
      expect(
        api.sent,
        hasLength(1),
        reason:
            'the original server effect is recovered without another raw upload',
      );
      expect(api.receiptCalls, 1);
      expect(
        await state.read('superseded:$event'),
        isNull,
        reason: 'binding change cannot discard an unknown original result',
      );
    },
  );
  Future<(String, Map<String, Object?>)> lost() async {
    await expectLater(
      worker().run(
        inputs: [fixture.input()],
        version: '2.7.5',
        trigger: 'realtime',
        datasetKey: 'a' * 64,
        binding: oldBinding,
      ),
      throwsA(anything),
    );
    final body = (await state.entries('batch:')).values.single;
    return (
      ((body['events'] as List).single as Map)['event_id'] as String,
      body,
    );
  }

  final nextBinding = {
    ...oldBinding,
    'connection_id': '77777777-7777-4777-8777-777777777777',
    'writer_epoch': 8,
  };
  Future<V3BindingRecoveryResult> recover(String id, V3Api transport) =>
      V3BindingRecovery(
        state: state,
        api: transport,
        current: () async => true,
      ).resolve(id, dataset: 'a' * 64, owner: null, binding: nextBinding);

  for (final code in ['writer_superseded', 'session_binding_mismatch']) {
    test(
      'actual missing C uses exact server $code, with original bytes retained',
      () async {
        final (id, body) = await lost();
        final peer = _Peer(body)..denial = code;
        final outcome = await recover(id, peer.transport());
        expect(outcome.disposition, V3BindingDisposition.notReceived);
        expect(peer.rawRequests, 2);
        expect(peer.reads, 3);
        expect(peer.effects, 0);
        expect(await state.read('batch:$id'), body);
        expect(await state.read('ack:$id'), isNull);
        expect(
          (await state.read('binding_recovery:$id'))!['disposition'],
          'not_received',
        );
      },
    );
  }
  test(
    'delayed original commit wins between lookup and binding rejection',
    () async {
      final (id, body) = await lost();
      final peer = _Peer(body)..race = true;
      final outcome = await recover(id, peer.transport());
      expect(outcome.disposition, V3BindingDisposition.complete);
      expect(peer.effects, 1);
      expect(peer.rawRequests, 1);
      expect(peer.reads, 2);
      expect(await state.read('ack:$id'), isNull);
      expect(
        (await state.read('binding_recovery:$id'))!['binding'],
        oldBinding,
      );
    },
  );
  test('local pre-send code is not promoted to a server disposition', () async {
    final (id, body) = await lost();
    final peer = _Peer(body);
    final outcome = await recover(id, _LocalRefusal(peer.transport()));
    expect(outcome.disposition, V3BindingDisposition.unresolved);
    expect(peer.rawRequests, 0);
    expect(await state.read('ack:$id'), isNull);
    expect(await state.read('binding_recovery:$id'), isNull);
  });
  for (final denial in [
    'upload_session_expired',
    'signature_invalid',
    'http_403',
  ]) {
    test(
      'unknown plus $denial never proves missing/retained original evidence',
      () async {
        final (id, body) = await lost();
        final peer = _Peer(body)..denial = denial;
        final outcome = await recover(id, peer.transport());
        expect(outcome.disposition, V3BindingDisposition.unresolved);
        expect(peer.effects, 0);
        expect(await state.read('batch:$id'), body);
        expect(await state.read('binding_recovery:$id'), isNull);
      },
    );
  }
  test(
    'receipt-only recovery validates stored content again after restart',
    () async {
      final (id, body) = await lost();
      final peer = _Peer(body);
      await peer.commitOriginal();
      expect(
        (await recover(id, peer.transport())).disposition,
        V3BindingDisposition.complete,
      );
      expect(peer.rawRequests, 0);
      final saved = (await state.read('binding_recovery:$id'))!;
      ((saved['receipt'] as Map)['content'] as Map)['raw_sha256'] = '0' * 64;
      await state.write('binding_recovery:$id', saved);
      await expectLater(recover(id, peer.transport()), throwsFormatException);
      expect(await state.read('ack:$id'), isNull);
    },
  );
  test(
    'unrelated saved change sends its exact next JSON before old binding C receipt recovery',
    () async {
      final trace = _TraceApi()
        ..lose = true
        ..receiptState = 'published';
      api = trace;
      final (oldId, oldBody) = await lost();
      final original = jsonEncode(oldBody);
      trace.lose = false;
      trace.calls.clear();
      final fresh = fixture.input('fresh-unrelated', 31);
      await V3Upload(
        api: trace,
        state: state,
        session: () async => fixture.issued(overrides: nextBinding),
        sequence: (_) async => 2,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        runId: () async => '11111111-1111-4111-8111-111111111111',
      ).run(
        inputs: [fresh],
        version: '2.7.6',
        trigger: 'realtime',
        datasetKey: 'a' * 64,
        binding: nextBinding,
      );
      expect(trace.calls.first.route, 'community-ingest-v3');
      final sent = (trace.calls.first.body['events'] as List).single as Map;
      expect(sent['source_report_id'], 'fresh-unrelated');
      expect((sent['raw'] as Map)['sha256'], (fresh['raw'] as Map)['sha256']);
      expect(sent['supplement_sha256'], fresh['supplement_sha256']);
      expect(trace.calls.any((c) => c.route.endsWith('/receipts')), isTrue);
      expect(trace.sent, hasLength(2));
      expect(jsonEncode(await state.read('batch:$oldId')), original);
      expect(await state.read('superseded:$oldId'), isNull);
      expect(
        (await state.read('binding_recovery:$oldId'))!['receipt'],
        containsPair('_validated', true),
      );
      expect(await v3NextDue(state, now: DateTime.now()), isNull);
      final proof = (await state.read('binding_recovery:$oldId'))!;
      await state.write('binding_recovery:$oldId', {
        ...proof,
        'request_digest': 'damaged',
      });
      expect(await v3NextDue(state, now: DateTime.now()), isNotNull);
    },
  );
}
