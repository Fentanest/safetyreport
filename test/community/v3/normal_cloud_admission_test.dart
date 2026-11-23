import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show Transaction;
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import '../upload_control_test.dart' as outer;
import 'upload_test.dart' as wire;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late outer.Harness h;
  late CloudAvailability cloud;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    h = outer.Harness();
    await h.open();
    cloud = CloudAvailability(h.store, outer.url, now: () => h.now);
    CloudAvailability.shared = cloud;
    await cloud.failed(statusCode: 503, retryAfterSeconds: 60);
  });
  tearDown(() async {
    CloudAvailability.shared = null;
    cloud.dispose();
    await h.close();
  });
  test(
    'actual normal V3Upload HTTP path sends and consumes zero while shared cooldown is active',
    () async {
      var httpCalls = 0, budgetCalls = 0, signs = 0;
      final server = wire.Api()..receiptState = 'published';
      final client = MockClient((request) async {
        httpCalls++;
        final bytes = request.headers['Content-Encoding'] == 'gzip'
            ? gzip.decode(request.bodyBytes)
            : request.bodyBytes;
        final body = (jsonDecode(utf8.decode(bytes)) as Map)
            .cast<String, Object?>();
        final response = await server.post(
          request.url.path.endsWith('/receipts')
              ? 'community-ingest-v3/receipts'
              : 'community-ingest-v3',
          body,
          compressed: !request.url.path.endsWith('/receipts'),
        );
        return http.Response(jsonEncode(response), 200);
      });
      final state = SqlV3State(h.store.db, 'normal-cloud');
      await state.initialize();
      final event = {
        ...wire.input('normal-cloud-source'),
        'event_id': '77777777-7777-4777-8777-777777777777',
        'source_revision': 1,
      };
      final original = (await signV3Batch(
        v3Envelope(
          session: wire.issued(),
          events: [event],
          sequence: 1,
          runId: 'original',
          version: '2.7.6',
          trigger: 'realtime',
        ),
        (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      )).body;
      await state.write('batch:${event['event_id']}', original);
      final api = V3Http(
        origin: outer.url,
        publicKey: 'test-public',
        client: client,
        current: () async => true,
        token: ({rejected}) async => 'test-token',
        sendGate: () async {
          budgetCalls++;
          return true;
        },
      );
      Future<dynamic> run() =>
          V3Upload(
            api: api,
            now: () => h.now,
            state: state,
            session: () async => wire.issued(),
            sequence: (_) async => 2,
            sign: (_) async {
              signs++;
              return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
            },
            current: () async => true,
            runId: () async => 'original',
          ).run(
            inputs: [],
            version: '2.7.6',
            trigger: 'recovery',
            datasetKey: 'a' * 64,
          );
      await expectLater(
        CloudAvailability.withWriteExecutor(h.store.transaction, run),
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'local cloud refusal',
            'cloud_cooldown',
          ),
        ),
      );
      expect(httpCalls, 0);
      expect(budgetCalls, 0);
      expect(signs, 0);
      expect(await state.read('batch:${event['event_id']}'), original);
      expect(await state.read('ack:${event['event_id']}'), isNull);
      h.now = h.now.add(const Duration(hours: 1));
      await CloudAvailability.withWriteExecutor(h.store.transaction, run);
      expect(server.sent.length, 1);
      expect(server.sent.single, original);
      await CloudAvailability.withWriteExecutor(h.store.transaction, run);
      expect(server.sent.length, 1);
      expect(signs, 0);
      client.close();
    },
  );
  test(
    'normal V3 cloud without operation writer is a visible wiring error with HTTP and budget zero',
    () async {
      var actual = 0, budget = 0;
      final client = MockClient((request) async {
        actual++;
        return http.Response('{}', 200);
      });
      final api = V3Http(
        origin: outer.url,
        publicKey: 'test',
        client: client,
        current: () async => true,
        token: ({rejected}) async => 'test',
        sendGate: () async {
          budget++;
          return true;
        },
      );
      await expectLater(
        api.post('community-ingest-v3', {}),
        throwsA(isA<CloudWriteScopeMissing>()),
      );
      expect(actual, 0);
      expect(budget, 0);
      client.close();
    },
  );
  for (final cached in [false, true]) {
    test(
      'normal status cache=$cached rejects missing writer before token or Cloud repair SQL',
      () async {
        await h.store.setMeta('${cloud.key}:server_wait_v1', 'obsolete-policy');
        final before = await h.store.db.query(
          'meta',
          where: 'key LIKE ?',
          whereArgs: ['${cloud.key}%'],
          orderBy: 'key',
        );
        var actual = 0, tokens = 0, budget = 0;
        final client = MockClient((request) async {
          actual++;
          return http.Response('{}', 200);
        });
        addTearDown(client.close);
        final api = V3Http(
          origin: outer.url,
          publicKey: 'test',
          client: client,
          statusReads: cached ? StatusReadCache() : null,
          current: () async => true,
          token: ({rejected}) async {
            tokens++;
            return 'synthetic';
          },
          sendGate: () async {
            budget++;
            return true;
          },
        );
        await expectLater(
          api.post('community-account/status', {
            'protocol': 1,
          }, cloudWriteRequirement: CloudWriteRequirement.normalV3),
          throwsA(isA<CloudWriteScopeMissing>()),
        );
        expect(
          await h.store.db.query(
            'meta',
            where: 'key LIKE ?',
            whereArgs: ['${cloud.key}%'],
            orderBy: 'key',
          ),
          before,
        );
        expect([actual, tokens, budget], [0, 0, 0]);
        expect(await h.store.leaseRow('${cloud.key}:probe'), isNull);
      },
    );
  }
  for (final status in [429, 503]) {
    test(
      'actual normal $status is observed once and blocks the next raw and budget',
      () async {
        h.now = h.now.add(const Duration(hours: 1));
        var actual = 0, budget = 0, writes = 0;
        final client = MockClient((request) async {
          actual++;
          return http.Response(
            jsonEncode({
              'error': {
                'code': status == 429 ? 'rate_limited' : 'service_unavailable',
                'retry_after_seconds': 900,
              },
            }),
            status,
            headers: {'retry-after': '60'},
          );
        });
        addTearDown(client.close);
        final api = V3Http(
          origin: outer.url,
          publicKey: 'test',
          client: client,
          current: () async => true,
          token: ({rejected}) async => 'test',
          sendGate: () async {
            budget++;
            return true;
          },
        );
        Future<T> writer<T>(Future<T> Function(Transaction) body) {
          writes++;
          return h.store.transaction(body);
        }

        await CloudAvailability.withWriteExecutor(writer, () async {
          await expectLater(
            api.post('community-ingest-v3', {}),
            throwsA(
              isA<V3ServerFailure>().having(
                (e) => e.httpStatus,
                'actual status',
                status,
              ),
            ),
          );
          expect(actual, 1);
          expect(budget, 1);
          expect(await cloud.consecutiveFailures(), 2);
          expect(
            await cloud.deadline(),
            h.now.add(const Duration(seconds: 900)),
          );
          expect(await h.store.leaseRow('${cloud.key}:probe'), isNull);
          expect(
            writes,
            greaterThanOrEqualTo(3),
            reason: 'probe, failure and release use original writer',
          );
          final written = writes;
          await expectLater(
            api.post('community-ingest-v3', {}),
            throwsA(
              isA<V3Failure>().having(
                (e) => e.code,
                'local hold',
                'cloud_cooldown',
              ),
            ),
          );
          expect(actual, 1);
          expect(budget, 1);
          expect(writes, written);
          expect(await cloud.consecutiveFailures(), 2);
        });
      },
    );
  }
  test(
    'normal pre-send failure releases the expired probe without recording a wire failure',
    () async {
      h.now = h.now.add(const Duration(hours: 1));
      var actual = 0;
      final client = MockClient((request) async {
        actual++;
        return http.Response('{}', 200);
      });
      addTearDown(client.close);
      final api = V3Http(
        origin: outer.url,
        publicKey: 'test',
        client: client,
        current: () async => true,
        token: ({rejected}) async => throw StateError('token_unavailable'),
      );
      await expectLater(
        CloudAvailability.withWriteExecutor(
          h.store.transaction,
          () => api.post('community-ingest-v3', {}),
        ),
        throwsA(isA<StateError>()),
      );
      expect(actual, 0);
      expect(await h.store.leaseRow('${cloud.key}:probe'), isNull);
      expect(await cloud.consecutiveFailures(), 1);
    },
  );
  test(
    'outer CommunityUploader also sends zero and preserves pending rows under actual shared cooldown',
    () async {
      final id = await h.capture('R1');
      expect(await h.upload(), 'cooldown');
      expect(h.requests, isEmpty);
      expect(h.tokens.calls, isEmpty);
      expect((await h.row(id))!['state'], 'pending');
      expect((await h.row(id))!['attempt_count'], 0);
    },
  );
}
