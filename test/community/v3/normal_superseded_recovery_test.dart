import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/community_store.dart'
    show CommunityStore, newUuidV4;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show compactRawEvent;
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_capture_bridge.dart';
import 'package:safetyreport/community/v3/normal_due.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/report_state.dart';
import 'package:safetyreport/community/v3/recovery_frozen_snapshot.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../fake_account.dart';
import 'normal_source_fixture.dart';
import 'upload_test.dart' as wire;

const _receipt = '44444444-4444-4444-8444-444444444444';
const _legacyReceipt = '88888888-8888-4888-8888-888888888888';
const _adoptedId = '77777777-7777-4777-8777-777777777777';
final _token = 'f' * 64;

class _Auth extends StubAuthService {
  @override
  Future<String?> sessionUserId() async => NormalSourceFixture.owner;
}

class _Server extends wire.Api {
  final probes = <Map<String, Object?>>[];
  final routes = <String>[];
  bool superseded = true;
  int? readStatus;
  int? writeStatus;
  Map<String, Object?> Function(Map)? reportState;

  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    routes.add(route);
    if (route == v3ReportStateRoute) {
      final item = (body['items'] as List).single as Map;
      probes.add(body);
      if (readStatus case final status?) {
        throw V3Failure(
          status == 404 ? 'route_unknown' : 'request_wait',
          retryable: status >= 500 || status == 429,
          httpStatus: status,
        );
      }
      return {
        'protocol': 3,
        'results': [
          {
            'source_report_key': item['source_report_key'],
            ...(reportState?.call(item) ??
                {
                  'decision': 'reissue_allowed',
                  'min_source_revision': 6000,
                  'cas_token': _token,
                }),
          },
        ],
      };
    }
    final response = await super.post(route, body, compressed: compressed);
    if (route == 'community-ingest-v3') {
      if (writeStatus case final status?) {
        throw V3Failure(
          'service_unavailable',
          retryable: status >= 500,
          httpStatus: status,
        );
      }
      if (superseded) {
        (response['results'] as List).single
          ..['status'] = 'superseded'
          ..['attested'] = false
          ..['receipt_id'] = null
          ..['parse_status'] = 'not_applicable';
      }
    }
    return response;
  }
}

Map<String, Object?> _adopt(
  Map item, {
  String id = _adoptedId,
  String state = 'published',
  Object? Function(Map)? observation,
}) {
  final latest = item['latest'] as Map;
  return {
    'decision': 'adopt_receipt',
    'receipt': {
      'event_id': id,
      'receipt_id': _receipt,
      'state': state,
      'attested': true,
      'not_public_reason': null,
      'client_observation_sha256': observation == null
          ? latest['client_observation_sha256']
          : observation(latest),
      'content': {
        'source_report_key': item['source_report_key'],
        'raw_sha256': latest['raw_sha256'],
        'supplement_sha256': latest['supplement_sha256'],
        'content_revision': 5081,
      },
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late _Server server;
  final signed = <String>[];

  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    final previous = CommunityAuthService.instance;
    CommunityAuthService.instance = _Auth();
    addTearDown(() => CommunityAuthService.instance = previous);
    await f.seed(1);
    server = _Server()..receiptState = 'published';
    f.server = server;
    signed.clear();
  });
  tearDown(() => f.close());

  Future<void> restart() async {
    final path = f.store.path;
    final scope = f.state.scope;
    await CommunityStore.closeForTest(path);
    f.store = await CommunityStore.open(path: path, scopeRoot: '$path.scope');
    f.state = SqlV3State(f.store.db, scope);
    await f.bind();
  }

  Future<NormalUploadBacklog> backlog() => readNormalUploadBacklog(
    db: f.store.db,
    namespace: f.scope.projectNamespace,
    local: f.scope.localDatasetId,
    context: f.context,
    owner: f.scope.ownerId,
  );

  Future<DateTime?> due() => normalJournalNextDue(
    db: f.store.db,
    scope: f.scope,
    context: f.context,
    now: f.now,
  );

  Future<V3UploadResult> run({bool recovery = true}) async {
    final drain = await f.collect();
    final result =
        await V3Upload(
          api: server,
          state: f.state,
          session: () async => wire.issued(overrides: f.context),
          sequence: (_) async => ++f.sequence,
          sign: (bytes) async {
            signed.add(utf8.decode(bytes));
            return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
          },
          current: f.source.current,
          now: () => f.now,
          runId: () async => '11111111-1111-4111-8111-111111111111',
          journalEvidence: f.bridge.journalEvidence,
          legacyRevisionFloor: recovery ? f.bridge.legacyRevisionFloor : null,
          recoverSuperseded: recovery
              ? (at) async =>
                    await f.bridge.recoverSuperseded(server, now: at) == 0
                    ? null
                    : f.collect()
              : null,
        ).run(
          inputs: drain.inputs,
          observations: drain.observations,
          version: '2.7.9',
          trigger: 'recovery',
          datasetKey: f.scope.datasetKey,
          accountId: f.scope.ownerId,
          binding: {
            for (final key in [
              'connection_id',
              'writer_epoch',
              'consent_grant_id',
            ])
              key: f.context[key],
          },
        );
    await f.queue.acknowledgeSettlements(result.settlements, state: f.state);
    return result;
  }

  Future<String> createSuperseded({
    int? revision,
    bool estimate = false,
  }) async {
    final journal = (await f.observe(
      1,
      'current observation',
      force: true,
    )).eventId!;
    String? payloadSha;
    if (estimate) {
      final row = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [journal],
      )).single;
      payloadSha = v3Hash(jsonDecode(row['payload_json'] as String));
    }
    if (revision != null || estimate) {
      await f.store.db.update(
        'source_journal',
        {
          'source_revision': ?revision,
          if (estimate) 'capture_trigger': fineEstimateResendTrigger,
          if (estimate) 'payload_sha256': payloadSha,
        },
        where: 'event_id=?',
        whereArgs: [journal],
      );
    }
    await run(recovery: false);
    final status = await backlog();
    expect((status.unconfirmed, status.completed), (1, 0));
    return server.originals.keys.last;
  }

  Future<Map<String, Object?>> history(String id) async => {
    for (final row in await f.store.db.rawQuery(
      'SELECT key,value FROM v3_client_state WHERE scope=? AND key IN (?,?,?,?,?,?)',
      [
        f.state.scope,
        for (final prefix in [
          'observation',
          'tracking',
          'ack',
          'qbatch',
          'qack',
          'quarantined',
        ])
          '$prefix:$id',
      ],
    ))
      row['key'] as String: row['value'],
  };

  Future<String> legacyRow(int revision, {bool factOnly = false}) async {
    final old = (await f.observe(1, 'earlier raw at $revision')).eventId!;
    await f.store.db.update(
      'source_journal',
      {
        'source_revision': revision,
        'ack_status': 'stored',
        'receipt_id': _legacyReceipt,
        if (factOnly) 'raw_event_json': null,
      },
      where: 'event_id=?',
      whereArgs: [old],
    );
    await f.store.db.delete('outbox', where: 'event_id=?', whereArgs: [old]);
    return old;
  }

  for (final publication in ['published', 'not_public']) {
    test(
      'proved legacy ancestor, signed CAS, $publication and restart',
      () async {
        final legacy = await legacyRow(5000);
        if (publication == 'not_public') {
          final row = (await f.store.db.query(
            'source_journal',
            where: 'event_id=?',
            whereArgs: [legacy],
          )).single;
          await f.store.db.update(
            'source_journal',
            {
              'raw_event_json': compactRawEvent(
                row['raw_event_json'] as String,
              ),
            },
            where: 'event_id=?',
            whereArgs: [legacy],
          );
          await f.personal.update('reports', {
            '신고명': 'first line\nsecond line',
          });
        }
        final old = await createSuperseded(revision: 5001);
        final before = await history(old);
        if (publication == 'published') {
          await f.state.write('rev:${f.id(1)}', {'max': 6500});
        }
        server.superseded = false;
        server.receiptState = publication;
        await run();
        final body = server.sent.last;
        final event = (body['events'] as List).single as Map;
        expect(event['event_id'], isNot(old));
        expect(
          event['source_revision'],
          publication == 'published' ? 6501 : 6000,
        );
        expect(event['expected_state_token'], _token);
        final probe = (server.probes.single['items'] as List).single as Map;
        expect(event['captured_at'], (probe['latest'] as Map)['captured_at']);
        expect(probe['ancestors'], contains(containsPair('event_id', legacy)));
        expect(signed.last, contains('"expected_state_token":"$_token"'));
        final changed = {
          ...body,
          'events': [
            {...event, 'expected_state_token': 'e' * 64},
          ],
        };
        expect(v3HashForRequest(changed), isNot(v3HashForRequest(body)));
        final status = await backlog();
        expect(
          (
            status.pending,
            status.unconfirmed,
            status.completed,
            status.published,
          ),
          (0, 0, 1, publication == 'published' ? 1 : 0),
        );
        expect(await history(old), before);
        await restart();
        await run();
        expect(server.sent, hasLength(2));
      },
    );
  }

  for (final tamper in [false, true]) {
    test(
      '2.7.9 original quarantine is verified before recovery, tamper=$tamper',
      () async {
        final old = await createSuperseded();
        final body = server.sent.single;
        final ack = (await f.state.read('ack:$old'))!;
        final original = (body['events'] as List).single as Map;
        await quarantineEntry(
          f.state,
          keyId: old,
          body: body,
          cachedAck: tamper ? {...ack, 'request_digest': '0' * 64} : ack,
          reason: 'ack_batch_mismatch',
          sourceReportId: f.id(1),
          rawSha256: (original['raw'] as Map)['sha256'],
          supplementSha256: original['supplement_sha256'],
          connectionId: body['connection_id'],
          consentGrantId: body['consent_grant_id'],
          writerEpoch: body['writer_epoch'],
          observation: await f.state.read('observation:$old'),
        );
        await f.state.remove('ack:$old');
        await f.state.remove('tracking:$old');
        final before = await history(old);
        server.superseded = false;
        await run();
        expect(server.probes, hasLength(tamper ? 0 : 1));
        expect(server.sent, hasLength(tamper ? 1 : 2));
        expect((await backlog()).completed, tamper ? 0 : 1);
        final after = await history(old);
        expect({for (final key in before.keys) key: after[key]}, before);
      },
    );
  }

  test(
    'terminal receipts-only fallback uses a different proved local send',
    () async {
      server.superseded = false;
      final journal = (await f.observe(1, 'same observation')).eventId!;
      await run(recovery: false);
      final candidate = server.originals.keys.single;
      // Retain the immutable ACK/tracking but model an older client's replacement
      // head and new queue item for the same saved observation.
      await f.state.remove('head:${f.id(1)}');
      await f.state.remove('${f.bridge.linkPrefix}$journal');
      server.superseded = true;
      await run(recovery: false);
      final oldHead = await f.state.read('head:${f.id(1)}');
      server.reportState = (item) => _adopt(item, observation: (_) => '9' * 64);
      await run();
      expect((await backlog()).completed, 0);
      expect(server.sent, hasLength(2));
      f.now = f.now.add(const Duration(minutes: 20));
      final routeStart = server.routes.length;
      server.readStatus = 404;
      await run();
      expect(server.routes.skip(routeStart), [
        'community-ingest-v3/receipts',
        v3ReportStateRoute,
      ]);
      expect(await f.state.entries('superseded_adopted:'), hasLength(1));
      expect((await backlog()).completed, 1);
      expect((await backlog()).published, 1);
      expect(server.sent, hasLength(2));
      final evidence = await f.state.entries('superseded_adopted:');
      expect((evidence.values.single['receipt'] as Map)['event_id'], candidate);
      expect(await f.state.read('head:${f.id(1)}'), oldHead);
      await f.observe(1, 'new observation');
      expect((await backlog()).completed, 0);
      server.superseded = false;
      await run();
      expect(server.sent, hasLength(3));
    },
  );

  test(
    'an original batch without an ACK can be adopted without replay',
    () async {
      final old = await createSuperseded();
      final id = f.id(1);
      final before = await history(old);
      final head = (await f.state.read('head:$id'))!;
      final rev = (await f.state.read('rev:$id'))!;
      final latest = (await readNormalObservation(f.store.db, f.scope, id))!;
      await f.state.remove('head:$id');
      await f.state.remove('${f.bridge.linkPrefix}${latest.eventId}');
      server.superseded = false;
      server.writeStatus = 503;
      await expectLater(run(recovery: false), throwsA(isA<V3Failure>()));
      final candidate = server.originals.keys.last;
      final candidateBody = (await f.state.read('batch:$candidate'))!;
      expect(await f.state.read('ack:$candidate'), isNull);
      await f.state.write('head:$id', head);
      await f.state.write('rev:$id', rev);
      f.now = f.now.add(const Duration(minutes: 20));
      server.writeStatus = null;
      server.readStatus = 404;
      final start = server.routes.length;
      await run();
      expect(server.routes.skip(start), [
        'community-ingest-v3/receipts',
        v3ReportStateRoute,
      ]);
      expect(server.sent, hasLength(2));
      expect(await f.state.read('adopted_batch:$candidate'), candidateBody);
      expect(await f.state.read('batch:$candidate'), isNull);
      expect(await f.state.read('ack:$candidate'), isNull);
      expect(await f.state.read('head:$id'), head);
      expect(await history(old), before);
      expect((await backlog()).completed, 1);
      await restart();
      await run();
      expect(server.sent, hasLength(2));
    },
  );

  test(
    'an estimate observation requires a match to the actual server value',
    () async {
      await createSuperseded(estimate: true);
      final receiptCalls = server.receiptCalls;
      server.readStatus = 404;
      await run();
      expect(server.receiptCalls, receiptCalls);
      expect((await backlog()).completed, 0);
      server.readStatus = null;
      f.now = f.now.add(const Duration(hours: 2));
      server.reportState = (item) => _adopt(item, observation: (_) => '0' * 64);
      await run();
      expect((await backlog()).completed, 0);
      final latest =
          ((server.probes.last['items'] as List).single as Map)['latest']
              as Map;
      expect(latest['client_observation_sha256'], isNotNull);
      f.now = f.now.add(const Duration(minutes: 20));
      server.reportState = (item) => _adopt(item);
      await run();
      expect((await backlog()).completed, 1);
      expect(server.sent, hasLength(1));
    },
  );

  for (final replacement in [false, true]) {
    test(
      'pending adoption re-proves original storage on restart, replacement=$replacement',
      () async {
        final original = await createSuperseded();
        server.reportState = (item) => _adopt(item, state: 'parse_pending');
        await run();
        expect(await f.state.entries('superseded_adopted:'), hasLength(1));
        final status = await backlog();
        expect(
          (status.completed, status.serverProcessing, status.pending),
          (0, 1, 0),
        );
        expect(
          await f.state.read('adopted_receipt_poll:$_adoptedId'),
          isNotNull,
        );
        final frozen = await inspectRecoveryFrozenSnapshot(f.store.db);
        expect(
          frozen.issues.map((issue) => issue.code),
          isNot(contains('tracking_origin_missing')),
        );
        expect(
          frozen.issues.map((issue) => issue.code),
          isNot(contains('adopted_receipt_due_origin_invalid')),
        );

        if (!replacement) {
          final key = 'receipt_due:$_adoptedId';
          final original = (await f.state.read(key))!;
          await f.state.write(key, {...original, 'ms': 'invalid'});
          final damaged = await inspectRecoveryFrozenSnapshot(f.store.db);
          expect(
            damaged.issues.map((issue) => issue.code),
            contains('adopted_receipt_due_origin_invalid'),
          );
          await f.state.write(key, original);
        }
        expect(
          (await due())?.millisecondsSinceEpoch,
          f.now.add(const Duration(minutes: 15)).millisecondsSinceEpoch,
        );
        await restart();
        f.now = f.now.add(const Duration(minutes: 15));
        server.reportState = (item) => _adopt(
          item,
          id: replacement ? newUuidV4() : _adoptedId,
          state: 'not_public',
        );
        await run();
        final after = await backlog();
        expect((
          after.completed,
          after.published,
          after.unconfirmed,
        ), replacement ? (0, 0, 1) : (1, 0, 0));
        expect(await f.state.read('adopted_receipt_poll:$_adoptedId'), isNull);
        expect(
          (await f.state.read('head:${f.id(1)}'))?['event'],
          containsPair('event_id', original),
        );
        expect(server.sent, hasLength(1));
        expect(server.receiptCalls, 0);
      },
    );
  }

  test(
    'concurrent requests, restart and a superseded CAS child consume one budget',
    () async {
      final old = await createSuperseded();
      final attempts = await Future.wait([
        f.bridge.recoverSuperseded(server, now: f.now),
        f.bridge.recoverSuperseded(server, now: f.now),
      ]);
      expect(attempts.fold(0, (a, b) => a + b), 1);
      final reservation = (await f.state.entries(
        'reissue_reservation:',
      )).values.single;
      final id = reservation['event_id'];
      expect(id, isNot(old));
      await restart();
      await run();
      expect(server.originals.keys.last, id);
      expect((await backlog()).unconfirmed, 1);
      await run();
      await restart();
      await run();
      expect(server.sent, hasLength(2));
      expect(await f.state.entries('superseded_budget:'), hasLength(1));
    },
  );

  test(
    'hold, dormant route, unavailable service and revision ceiling do not spend budget',
    () async {
      await createSuperseded();
      server.reportState = (_) => {'decision': 'hold'};
      await run();
      expect(await f.state.entries('superseded_budget:'), isEmpty);
      f.now = f.now.add(const Duration(minutes: 20));
      server.readStatus = 404;
      await run();
      final probes = server.probes.length;
      await run();
      expect(server.probes.length, probes);
      f.now = f.now.add(const Duration(hours: 2));
      server.readStatus = 503;
      await run();
      expect(await f.state.entries('superseded_budget:'), isEmpty);
      f.now = f.now.add(const Duration(hours: 2));
      server.readStatus = null;
      server.reportState = null;
      await f.state.write('rev:${f.id(1)}', {'max': maxV3SourceRevision});
      await run();
      expect(await f.state.entries('superseded_budget:'), isEmpty);
      expect(server.sent, hasLength(1));
    },
  );

  test(
    'legacy ancestors distinguish original receipts and journal order',
    () async {
      server.superseded = false;
      await f.observe(1, 'proved V3 prior');
      await run(recovery: false);
      final v3Id = server.originals.keys.single;
      final v2 = await legacyRow(103);
      final v1 = await legacyRow(104, factOnly: true);
      final stale = await legacyRow(105);
      final duplicate = await legacyRow(106);
      for (final (id, status) in [
        (stale, 'stale_ignored'),
        (duplicate, 'duplicate'),
        (v2, 'duplicate'),
      ]) {
        await f.store.db.update(
          'source_journal',
          {'ack_status': status},
          where: 'event_id=?',
          whereArgs: [id],
        );
      }
      await f.store.setMeta('raw_receipt:$v2', 'accepted');
      server.superseded = true;
      await createSuperseded(revision: 200);
      final latest = (await readNormalObservation(
        f.store.db,
        f.scope,
        f.id(1),
      ))!;
      await f.store.db.update(
        'source_journal',
        {'ack_status': 'stored', 'receipt_id': _receipt},
        where: 'event_id=?',
        whereArgs: [latest.eventId],
      );
      server.reportState = (_) => {'decision': 'hold'};
      await run();
      final item = (server.probes.single['items'] as List).single as Map;
      final all = {
        for (final row in item['ancestors'] as List)
          row['event_id']: row as Map,
      };
      expect(all.keys, unorderedEquals([v3Id, v2, v1, latest.eventId]));
      expect(
        all[v3Id],
        allOf(
          containsPair('contract', 'community-ingest-v3'),
          containsPair('v3_receipt_id', _receipt),
          containsPair('relation', 'prior'),
          isNot(contains('ingest_receipt_id')),
        ),
      );
      expect(
        all[v2],
        allOf(
          containsPair('contract', 'community-ingest-v2'),
          containsPair('ingest_receipt_id', _legacyReceipt),
          containsPair('relation', 'prior'),
        ),
      );
      expect(
        all[v1],
        allOf(
          containsPair('contract', 'community-ingest-v1'),
          contains('payload_sha256'),
          isNot(contains('raw_sha256')),
        ),
      );
      expect(all[latest.eventId], containsPair('relation', 'same_v2_promote'));
      expect(await f.state.entries('superseded_budget:'), isEmpty);

      // A later same-scope row on another connection cannot be offered as a
      // prior ancestor or authorize a probe on behalf of the earlier journal.
      final later = await legacyRow(201);
      await f.store.db.update(
        'source_journal',
        {'connection_id': newUuidV4()},
        where: 'event_id=?',
        whereArgs: [later],
      );
      f.now = f.now.add(const Duration(minutes: 20));
      expect(await f.bridge.recoverSuperseded(server, now: f.now), 0);
      expect(server.probes, hasLength(1));
    },
  );

  for (final code in [401, 403]) {
    test(
      'report-state HTTP $code stops without bearer or write retry',
      () async {
        await createSuperseded();
        var attempts = 0;
        final client = MockClient((request) async {
          attempts++;
          expect(request.url.path, '/functions/v1/$v3ReportStateRoute');
          expect(request.headers['authorization'], 'Bearer synthetic');
          return http.Response('{"error":{"code":"denied"}}', code);
        });
        addTearDown(client.close);
        final api = V3Http(
          origin: 'https://example.invalid',
          publicKey: 'synthetic',
          client: client,
          token: ({rejected}) async => 'synthetic',
          current: f.source.current,
        );
        await expectLater(
          f.bridge.recoverSuperseded(api, now: f.now),
          throwsA(
            isA<V3Failure>().having((e) => e.httpStatus, 'httpStatus', code),
          ),
        );
        expect(attempts, 1);
        expect((await backlog()).unconfirmed, 1);
        expect(await f.state.entries('superseded_budget:'), isEmpty);
      },
    );
  }

  for (final code in [404, 422, 503]) {
    test(
      'CAS request retains original bytes after receiver status $code',
      () async {
        await createSuperseded();
        server.superseded = false;
        server.writeStatus = code;
        await expectLater(run(), throwsA(isA<V3Failure>()));
        final sent = server.sent.last;
        final event = (sent['events'] as List).single as Map;
        expect(event['expected_state_token'], _token);
        await restart();
        f.now = f.now.add(const Duration(hours: 2));
        server.writeStatus = null;
        await run();
        expect(server.sent.last, sent);
        expect(server.sent, hasLength(3));
        expect((await backlog()).completed, 1);
      },
    );
  }
}
