import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_capture_bridge.dart';
import 'package:safetyreport/community/v3/report_state.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../fake_account.dart';
import 'normal_source_fixture.dart';
import 'upload_test.dart' as wire;

const _receipt = '44444444-4444-4444-8444-444444444444';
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
    if (route == 'community-ingest-v3' && superseded) {
      (response['results'] as List).single
        ..['status'] = 'superseded'
        ..['attested'] = false
        ..['receipt_id'] = null
        ..['parse_status'] = 'not_applicable';
    }
    return response;
  }
}

Map<String, Object?> _adopt(Map item, {String state = 'published'}) {
  final latest = item['latest'] as Map;
  return {
    'decision': 'adopt_receipt',
    'receipt': {
      'event_id': _adoptedId,
      'receipt_id': _receipt,
      'state': state,
      'attested': true,
      'not_public_reason': null,
      'client_observation_sha256': latest['client_observation_sha256'],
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

  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    final previous = CommunityAuthService.instance;
    CommunityAuthService.instance = _Auth();
    addTearDown(() => CommunityAuthService.instance = previous);
    await f.seed(1);
    server = _Server()..receiptState = 'published';
    f.server = server;
  });
  tearDown(() => f.close());

  Future<NormalUploadBacklog> backlog() => readNormalUploadBacklog(
    db: f.store.db,
    namespace: f.scope.projectNamespace,
    local: f.scope.localDatasetId,
    context: f.context,
    owner: f.scope.ownerId,
  );

  Future<V3UploadResult> run({bool recovery = true}) async {
    final drain = await f.collect();
    final result =
        await V3Upload(
          api: server,
          state: f.state,
          session: () async => wire.issued(overrides: f.context),
          sequence: (_) async => ++f.sequence,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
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

  Future<String> createSuperseded() async {
    await f.observe(1, 'current observation', force: true);
    await run(recovery: false);
    final status = await backlog();
    expect((status.unconfirmed, status.completed), (1, 0));
    return server.originals.keys.last;
  }

  test('no superseded work performs no report-state request', () async {
    expect(await f.bridge.recoverSuperseded(server, now: f.now), 0);
    expect(server.routes, isEmpty);
    expect(await f.state.entries('superseded_budget:'), isEmpty);
  });

  test('a hold probe keeps the original unresolved and spends no budget, '
      'then an allowed reissue sends a new signed revision', () async {
    final old = await createSuperseded();
    server.reportState = (_) => {'decision': 'hold'};

    await run();

    expect(server.probes, hasLength(1));
    expect(await f.state.entries('superseded_budget:'), isEmpty);
    final held = await backlog();
    expect((held.unconfirmed, held.completed), (1, 0));
    expect(server.sent, hasLength(1));
    expect(
      ((server.sent.single['events'] as List).single as Map)['event_id'],
      old,
    );

    f.now = f.now.add(const Duration(minutes: 20));
    server.superseded = false;
    server.reportState = null;
    await run();

    expect(server.probes, hasLength(2));
    final sent = server.sent.last;
    final event = (sent['events'] as List).single as Map;
    expect(event['event_id'], isNot(old));
    expect(event['source_revision'], 6000);
    expect(event['expected_state_token'], _token);
    final done = await backlog();
    expect((done.completed, done.published, done.unconfirmed), (1, 1, 0));
    expect(await f.state.entries('superseded_budget:'), hasLength(1));
  });

  test('an adopt-receipt decision settles without a new signed upload',
      () async {
    await createSuperseded();
    server.superseded = false;
    server.reportState = _adopt;

    await run();

    final status = await backlog();
    expect((status.completed, status.published, status.unconfirmed), (1, 1, 0));
    expect(server.sent, hasLength(1));
    final evidence = await f.state.entries('superseded_adopted:');
    expect(evidence, hasLength(1));
    expect(
      (evidence.values.single['receipt'] as Map)['event_id'],
      _adoptedId,
    );
  });

  test('a not-public adopt-receipt decision completes without publishing',
      () async {
    await createSuperseded();
    server.superseded = false;
    server.reportState = (item) => _adopt(item, state: 'not_public');

    await run();

    final status = await backlog();
    expect((status.completed, status.published, status.unconfirmed), (1, 0, 0));
    expect(server.sent, hasLength(1));
  });

  test('a 404 report-state route keeps the observation and spends no budget',
      () async {
    await createSuperseded();
    server.readStatus = 404;

    await run();

    expect(server.probes, hasLength(1));
    expect(await f.state.entries('superseded_budget:'), isEmpty);
    expect((await backlog()).unconfirmed, 1);

    final probes = server.probes.length;
    await run();
    expect(server.probes.length, probes);
  });

  for (final code in [401, 403]) {
    test('report-state HTTP $code stops without a write retry', () async {
      await createSuperseded();
      var attempts = 0;
      final client = MockClient((request) async {
        attempts++;
        expect(request.url.path, '/functions/v1/$v3ReportStateRoute');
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
    });
  }
}
