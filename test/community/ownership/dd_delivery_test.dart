import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/v3/canonical.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/ownership_pending.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../v3/upload_test.dart' as f;
import 'common_status_test.dart' as c;
import 'support_summary_test.dart' show blocked;

const _owner = '33333333-3333-4333-8333-333333333333';
const _origin = 'https://delivery.invalid';
const _rawRoute = '/functions/v1/community-ingest-v3';

class _Delivery {
  _Delivery({this.refuseFirst = false}) {
    peer.lose = !refuseFirst;
    // A receipt check in the lost-response cases must leave the result unknown.
    peer.receiptState = 'parse_pending';
  }

  final bool refuseFirst;
  final peer = f.Api();
  final issued = f.issued();
  final packets = <({List<int> bytes, Map<String, Object?> body})>[];
  final reads = <String>[];
  final refusals = <Map<String, Object?>>[];
  late final Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  late SqlV3State state;
  var control = c.allowedCtl('9');
  var snapshot = 0;
  var sessions = 0, sequence = 0, signatures = 0;
  var now = DateTime.utc(2026, 11, 4, 12);

  String get path => '${dir.path}/community.db';
  ({int sessions, int sequence, int signatures}) get preparation =>
      (sessions: sessions, sequence: sequence, signatures: signatures);

  Future<CommunityStore> openDb() => CommunityStore.open(
    scopeRoot: '$path.scope',
    path: path,
    factory: databaseFactoryFfi,
  );

  Future<void> bind() async {
    gate = (await OwnershipUploadGate.forStore(
      store,
      readIdentity: () async => const auth.AuthSessionIdentity(
        owner: _owner,
        loginInstance: 'login-b',
      ),
    ))!;
    state = SqlV3State(store.db, 'delivery');
  }

  Future<void> initialize() async {
    dir = await Directory.systemTemp.createTemp('own-delivery-');
    addTearDown(() async {
      await CommunityStore.closeForTest(path);
      await dir.delete(recursive: true);
    });
    store = await openDb();
    await store.setMeta('db_incarnation', 'db-fixture');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-fixture',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': _owner,
      'login_instance': 'login-b',
    });
    await bind();
    await state.initialize();
    expect(await allow('9'), isTrue);
  }

  Future<bool> allow(String revision) async {
    final next = c.allowedCtl(revision);
    final accepted = await gate.acceptSnapshot(
      OwnershipSnapshot('${++snapshot}', next, const [], const []),
    );
    if (accepted) control = next;
    return accepted;
  }

  Future<void> reopen() async {
    await CommunityStore.closeForTest(path);
    store = await openDb();
    await bind();
  }

  Future<V3UploadResult> run({String origin = _origin}) async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path == '/functions/v1/community-account/status') {
        reads.add(path);
        return http.Response(jsonEncode({'account_upload': control}), 200);
      }
      expect(request.method, 'POST');
      final bytes = List<int>.unmodifiable(request.bodyBytes);
      final compressed = request.headers['content-encoding'] == 'gzip';
      final body =
          (jsonDecode(utf8.decode(compressed ? gzip.decode(bytes) : bytes))
                  as Map)
              .cast<String, Object?>();
      if (path == _rawRoute) {
        expect(compressed, isTrue);
        packets.add((bytes: bytes, body: body));
        if (refuseFirst && packets.length == 1) {
          control = {...blocked(), 'revision': '10'};
          final proof = <String, Object?>{
            'version': 1,
            'outcome': 'not_stored',
            'route': '/community-ingest-v3',
            'request_id': body['request_id'],
            'request_digest': v3HashForRequest(body),
            'blocked_revision': '10',
          };
          refusals.add(proof);
          return http.Response(
            jsonEncode({
              'error': {
                'code': 'ownership_blocked',
                'request_id': 'synthetic-trace',
                'retryable': false,
              },
              'account_upload': control,
              'write_refusal': proof,
            }),
            403,
          );
        }
      } else {
        reads.add(path);
        if (path == '$_rawRoute/ownership-status') {
          return http.Response(
            jsonEncode(c.page(rev: '$snapshot', account: control)),
            200,
          );
        }
        expect(path, '$_rawRoute/receipts');
      }
      return http.Response(
        jsonEncode(
          await peer.post(
            path.substring('/functions/v1/'.length),
            body,
            compressed: compressed,
          ),
        ),
        200,
      );
    });
    try {
      return await V3Upload(
        runId: () async => '11111111-1111-4111-8111-111111111111',
        state: state,
        api: V3Http(
          origin: origin,
          publicKey: 'public',
          client: client,
          token: ({rejected}) async => 'synthetic',
          current: () async => true,
          ownershipGate: gate,
        ),
        session: () async {
          sessions++;
          return issued;
        },
        sequence: (_) async => ++sequence,
        sign: (_) async {
          signatures++;
          return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
        },
        current: () async => true,
        now: () => now,
      ).run(
        inputs: [f.input('r')],
        version: '2.7.6',
        trigger: 'manual',
        datasetKey: issued.scope.fields['dataset_key'] as String,
        accountId: _owner,
        binding: {
          for (final key in [
            'connection_id',
            'consent_grant_id',
            'writer_epoch',
          ])
            key: issued.scope.fields[key],
        },
      );
    } finally {
      client.close();
      now = now.add(const Duration(minutes: 10));
    }
  }
}

Map<Object?, Object?> _event(Map<String, Object?> body) =>
    (body['events'] as List).single as Map;

Future<void> _expectLostResponse(_Delivery delivery) async {
  await expectLater(
    delivery.run(),
    throwsA(
      isA<TimeoutException>().having(
        (error) => error.message,
        'message',
        'synthetic unknown outcome',
      ),
    ),
  );
  expect(delivery.packets, hasLength(1));
  expect(delivery.packets.single.body['account_control_revision'], '9');
  expect(delivery.preparation, (sessions: 1, sequence: 1, signatures: 1));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'lost response at unchanged ACR replays exact HTTP bytes once',
    () async {
      final delivery = _Delivery();
      await delivery.initialize();
      await _expectLostResponse(delivery);
      final original = delivery.packets.single;
      final id = _event(original.body)['event_id'] as String;
      await delivery.reopen();
      expect(await delivery.gate.signingRevision(), '9');
      expect(await delivery.state.read('batch:$id'), original.body);

      final resumed = await delivery.run();
      expect(resumed['acked'], 1);
      expect(delivery.packets, hasLength(2));
      expect(delivery.packets.last.bytes, orderedEquals(original.bytes));
      expect(delivery.packets.last.body, original.body);
      final ack = (await delivery.state.read('ack:$id'))!;
      expect(
        () =>
            validateV3Ack(ack, original.body, v3HashForRequest(original.body)),
        returnsNormally,
      );
      expect(await delivery.state.read('batch:$id'), isNull);
      expect(await delivery.state.entries(v3OwnershipUnconfirmed), isEmpty);
      expect(delivery.peer.originals.keys, [id]);

      await delivery.reopen();
      expect((await delivery.run())['sent'], 0);
      expect(delivery.packets, hasLength(2));
      expect(delivery.preparation, (sessions: 1, sequence: 1, signatures: 1));
    },
  );

  test(
    'lost response at moved ACR preserves the original across DB restart',
    () async {
      final delivery = _Delivery();
      await delivery.initialize();
      await _expectLostResponse(delivery);
      final original = delivery.packets.single;
      final body = original.body;
      final event = _event(body);
      final id = event['event_id'] as String;
      final digest = v3HashForRequest(body);
      final attempt = (await delivery.state.read('$v3WriteAttempt$id'))!;
      expect(attempt['phase'], 'possible');
      expect(attempt['request_digest'], digest);
      expect(attempt['request_id'], body['request_id']);
      expect(await delivery.allow('10'), isTrue);

      // Reopen before the hold exists, then reopen again with the committed hold.
      for (var run = 0; run < 2; run++) {
        await delivery.reopen();
        expect(await delivery.gate.signingRevision(), '10');
        final result = await delivery.run();
        expect(result['ownership_unconfirmed'], 1);
        expect(result['sent'], 0);
        expect(result['acked'], 0);
        expect(result.settlements, isEmpty);
        expect(delivery.packets, hasLength(1));
        expect(delivery.preparation, (sessions: 1, sequence: 1, signatures: 1));
        final state = delivery.state;
        final retained = (await state.read('batch:$id'))!;
        expect(retained, body);
        expect(
          utf8.encode(canonicalV3(retained)),
          orderedEquals(gzip.decode(original.bytes)),
        );
        expect(v3HashForRequest(retained), digest);
        expect(await state.read('$v3WriteAttempt$id'), attempt);
        expect((await state.entries(v3OwnershipUnconfirmed)).keys, [
          '$v3OwnershipUnconfirmed$id',
        ]);
        final hold = (await state.read('$v3OwnershipUnconfirmed$id'))!;
        final expected = {
          'event_id': id,
          'source_id': event['source_report_id'],
          'request_id': body['request_id'],
          'request_digest': digest,
          'raw_sha256': (event['raw'] as Map)['sha256'],
          'supplement_sha256': event['supplement_sha256'],
          for (final key in [
            'account_id',
            'dataset_key',
            'consent_grant_id',
            'connection_id',
            'writer_epoch',
          ])
            key: body[key],
        };
        for (final entry in expected.entries) {
          expect(hold[entry.key], entry.value, reason: entry.key);
        }
        expect(hold['receipt_confirmed'], isNot(true));
        expect(await state.entries('renewal:'), isEmpty);
        expect(await state.read('ack:$id'), isNull);
        expect(await state.read('binding_recovery:$id'), isNull);
        expect(await v3NextDue(state, now: delivery.now), isNull);
      }
      expect(
        delivery.reads.where((path) => path == '$_rawRoute/receipts'),
        hasLength(1),
      );
      expect(delivery.peer.originals.keys, [id]);
    },
  );

  for (final foreignOrigin in [false, true]) {
    test(
      'a bound refusal requires complete release in its original origin (foreign=$foreignOrigin)',
      () async {
        final delivery = _Delivery(refuseFirst: true);
        await delivery.initialize();
        final refused = await delivery.run();
        expect(refused['ownership_blocked'], 1);
        expect(delivery.packets, hasLength(1));
        final original = delivery.packets.single.body;
        final id = _event(original)['event_id'] as String;
        final renewal = (await delivery.state.read('renewal:$id'))!;
        expect(renewal['body'], original);
        expect(renewal['write_refusal'], delivery.refusals.single);
        expect((renewal['scope'] as Map)['origin'], _origin);
        expect(delivery.peer.sent, isEmpty);

        expect(await delivery.allow('10'), isFalse);
        await delivery.run();
        expect(delivery.packets, hasLength(1));
        expect(delivery.preparation, (sessions: 1, sequence: 1, signatures: 1));

        expect(await delivery.allow('11'), isTrue);
        await delivery.reopen();
        expect(await delivery.gate.signingRevision(), '11');
        final released = await delivery.run(
          origin: foreignOrigin ? 'https://foreign-delivery.invalid' : _origin,
        );
        if (foreignOrigin) {
          expect(released['sent'], 0);
          expect(released['acked'], 0);
          expect(delivery.packets, hasLength(1));
          expect(delivery.preparation, (
            sessions: 1,
            sequence: 1,
            signatures: 1,
          ));
          expect(await delivery.state.read('renewal:$id'), renewal);
          expect(await delivery.state.read('batch:$id'), isNull);
          expect(await delivery.state.read('ack:$id'), isNull);
          return;
        }
        expect(released['acked'], 1);
        expect(delivery.packets, hasLength(2));
        expect(delivery.preparation, (sessions: 2, sequence: 2, signatures: 2));
        final replacement = delivery.packets.last.body;
        expect(replacement['account_control_revision'], '11');
        expect(replacement['request_id'], isNot(original['request_id']));
        expect(replacement['sequence'], isNot(original['sequence']));
        expect(
          v3HashForRequest(replacement),
          isNot(v3HashForRequest(original)),
        );
        expect(replacement['events'], original['events']);
        expect(delivery.peer.sent, [replacement]);
        expect(delivery.peer.originals.keys, [id]);
        expect((await delivery.run())['sent'], 0);
        expect(delivery.packets, hasLength(2));
      },
    );
  }
}
