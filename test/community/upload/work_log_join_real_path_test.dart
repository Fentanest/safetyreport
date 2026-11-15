import '../sharing_fixture.dart';
// M4c: the W3 `/logs/join` keys are produced by the REAL client paths and then
// observed, not assembled by the test.
//
//  - real `CommunityUploader` → real `UploadWorkLog` (K begin/finish through the
//    native channel boundary),
//  - real `AttestationHandshake` (the request body carries the `attempt_id`),
//    real `recordUploadSessionAttempt`, `prepareV3UploadSession`,
//    `issueV3UploadSession` (the exact function `V3AppRuntime.upload` uses),
//    real `V3Upload` (the envelope `run_id`, `request_id`, `session_id`),
//  - real `DiagnosticsDelivery` (health `attempt_id` from the prefs bridge and
//    the work_log batch rows).
// Only the network peer, the Android native layer and the report database are
// stand-ins. The observed rows are written to `build/m4c_join_<scenario>.json`
// so the fixed server function (`ops.v3_diagnostics_join`, map-ops 4bcc1e5) can
// be run on exactly those rows (see the status report).
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:community_attestation/community_attestation.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/attestation/handshake.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/diagnostics_delivery.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/run_identity.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../../contracts/community-ingest-v3/runtime/canonical.dart';

const account = '33333333-3333-4333-8333-333333333333';
const install = '22222222-2222-4222-8222-222222222222';
const dataset =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const connection = '55555555-5555-4555-8555-555555555555';
const grant = '66666666-6666-4666-8666-666666666666';

class _Gate implements CommunityGateCheck {
  @override
  Future<bool> requireFresh() async => true;
  @override
  String? get blockedState => null;
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'tok');
}

class _Provider implements AttestationProvider {
  final jwk = {'kty': 'EC', 'crv': 'P-256', 'x': 'A' * 43, 'y': 'B' * 43};
  @override
  Future<Map<String, Object?>> key() async => {'public_key_jwk': jwk};
  @override
  Future<Uint8List> sign(Uint8List b) async => b;
  @override
  Future<String> token({
    required int cloudProjectNumber,
    required String requestHash,
  }) async => 'synthetic-token';
}

class _Pending implements AttestationPendingStore {
  Map<String, Object?>? request;
  @override
  Future<Map<String, Object?>?> load(String s) async => request;
  @override
  Future<void> save(String s, Map<String, Object?> r) async {
    request = Map.from(r);
  }

  @override
  Future<void> clear(String s) async {
    request = null;
  }
}

/// The server peer. It only records what the client sent and answers in the
/// contract shape; nothing here invents a join key.
class _Peer implements V3Api, AttestationTransport {
  _Peer(this.provider);
  final _Provider provider;
  bool failSession = false;
  final sessionRequests = <Map<String, Object?>>[];
  final sessionIdByAttempt = <String, String>{}; // attempt_id -> session_id
  final ingest = <Map<String, Object?>>[];
  var _n = 0;

  @override
  Future<Map<String, Object?>> nonce(Map<String, Object?> r) async => {
    'protocol': 3,
    'challenge_id': '22222222-2222-4222-8222-${(++_n).toString().padLeft(12, '0')}',
    'key_id': '33333333-3333-4333-8333-333333333334',
    'request_hash': 'A' * 43,
    'key_fingerprint': sha256
        .convert(utf8.encode(canonicalV3(provider.jwk)))
        .toString(),
  };

  @override
  Future<Map<String, Object?>> session(Map<String, Object?> r) async {
    sessionRequests.add(Map.from(r));
    if (failSession) {
      throw const AttestationExchangeFailure(
        'attestation_failed',
        retryable: false,
      );
    }
    final sid = '11111111-1111-4111-8111-${(sessionRequests.length).toString().padLeft(12, '0')}';
    sessionIdByAttempt['${r['attempt_id']}'] = sid;
    return {
      'protocol': 3,
      'purpose': 'upload',
      'session_id': sid,
      'key_id': '33333333-3333-4333-8333-333333333334',
      'account_id': account,
      'challenge_id': r['challenge_id'],
      'policy_version': 'p1',
      'issued_at': '2026-11-03T00:00:00Z',
      'renew_after': '2026-11-03T00:50:00Z',
      'expires_at': '2026-11-03T01:00:00Z',
      'upload_scope': {
        'account_id': account,
        'dataset_key': dataset,
        'connection_id': connection,
        'consent_grant_id': grant,
        'consent_epoch': 3,
        'writer_epoch': 7,
        'policy_version': 'p1',
      },
    };
  }

  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route == 'community-account/status') {
      return {
        'account': {'consent_epoch': 3},
        'upload_allowed': {
          'can_issue_upload_session': {'allowed': true, 'code': 'allowed'},
          'can_upload_batch': {'allowed': true, 'code': 'allowed'},
        },
      };
    }
    if (route.endsWith('/receipts')) {
      final ids = (body['event_ids'] as List).cast<String>();
      return {
        'protocol': 3,
        'results': [
          for (final id in ids)
            {
              'event_id': id,
              'state': 'parse_pending',
              'attested': true,
              'receipt_id': '44444444-4444-4444-8444-444444444444',
              'content': _content(_event(id)),
              'not_public_reason': null,
            },
        ],
      };
    }
    ingest.add(body);
    final e = (body['events'] as List).single as Map;
    return {
      'protocol': 3,
      'request_id': body['request_id'],
      'request_digest': v3HashForRequest(body),
      'results': [
        {
          'event_id': e['event_id'],
          'status': 'stored',
          'durable': true,
          'attested': true,
          'receipt_id': '44444444-4444-4444-8444-444444444444',
          'content': _content(e),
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

  Map _event(String id) => ingest
      .expand((b) => (b['events'] as List).cast<Map>())
      .firstWhere((e) => e['event_id'] == id);
  Map<String, Object?> _content(Map e) => {
    'source_report_key': v3SourceKey(e['source_report_id'] as String),
    'raw_sha256': (e['raw'] as Map)['sha256'],
    'supplement_sha256': e['supplement_sha256'],
    'content_revision': e['source_revision'],
  };
}

class _Queue extends DiagnosticsQueue {
  final entries = <Map<String, dynamic>>[];
  bool held = false;
  @override
  Future<bool> claim(String o, String l) async => held = true;
  @override
  Future<void> release(String o, String l) async => held = false;
  @override
  Future<bool> owns(String o, String l) async => held;
  @override
  Future<Map<String, dynamic>?> next(String o) async => entries.firstOrNull;
  @override
  Future<void> ack(String o, Map<String, dynamic> a) async =>
      entries.removeAt(0);
  @override
  Future<Map<String, dynamic>?> probe(String o) async => null;
  @override
  Future<String> resolve(String o, String e, Map<String, dynamic> s) async =>
      'resolved';
  @override
  Future<void> requestProbe(String o) async {}
  @override
  Future<void> reject(String o, String c, int? i) async => entries.removeAt(0);
}

Map<String, Object?> _input() {
  final body = jsonEncode({
    'result': {'C_NO': 'synthetic', 'text': 'x' * 20},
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
    'source_report_id': 'synthetic',
    'captured_at': '2026-11-03T00:00:00Z',
    'raw': {
      'body': body,
      'sha256': sha256.convert(utf8.encode(body)).toString(),
      'size': utf8.encode(body).length,
      'fetched_at': '2026-11-03T00:00:00Z',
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

/// Server-side predicate of `ops.v3_diagnostics_join` (map-ops 4bcc1e5
/// 20261028125200:56-108), evaluated on **observed** rows only.
String joinState(Map<String, Object?> o) {
  final run = o['query_run_id'], attempt = o['query_attempt_id'];
  final wl = (o['client_logs'] as List).where((r) => r['run_id'] == run).toList();
  final rc = (o['receipts'] as List).where((r) => r['run_id'] == run).toList();
  final he = (o['health'] as List).where((r) => r['attempt_id'] == attempt).toList();
  // Same joins as the SQL: receipt→request on (user_id, request_id) and
  // request→session on (user_id, session_id), then the session's attempt.
  final linked = [
    for (final r in rc)
      for (final q in (o['requests'] as List))
        if (q['user_id'] == r['user_id'] && q['request_id'] == r['request_id'])
          for (final s in (o['sessions'] as List))
            if (s['user_id'] == q['user_id'] &&
                s['session_id'] == q['session_id'] &&
                s['attempt_id'] == attempt)
              s,
  ];
  final users = <Object?>{
    ...wl.map((r) => r['user_id']),
    ...rc.map((r) => r['user_id']),
    ...he.map((r) => r['user_id']),
    for (final s in (o['sessions'] as List))
      if (s['attempt_id'] == attempt) s['user_id'],
  };
  if (wl.isEmpty && rc.isEmpty && he.isEmpty && linked.isEmpty) return 'missing';
  if (wl.isNotEmpty && rc.isNotEmpty && he.isNotEmpty && linked.isNotEmpty && users.length == 1) {
    return 'matched';
  }
  return 'mismatch';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late _Peer peer;
  final natives = <Map<String, dynamic>>[]; // observed begin/finish calls in order
  Object? Function(String, Map<String, dynamic>)? nativeFault;

  Map<String, Object?> ctx() => {
        'contributor_fingerprint': 'fp1',
        'connection_id': connection,
        'writer_epoch': 7,
        'dataset_key': dataset,
        'consent_grant_id': grant,
        'policy_version': 'p1',
        'consent_text_sha256': 's1',
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      };

  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({'secureStorageV11Initialized': true});
    FlutterSecureStorage.setMockInitialValues({
      'community_session_v1': jsonEncode({
        'v': 1,
        'access_token': 't',
        'refresh_token': 'r',
        'expires_at': (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 3600,
        'user_id': account,
        'display_name': 't',
        'has_email': false,
        'connected_at': '2026-11-02T00:00:00.000Z',
        'state': 'active',
      }),
    });
    natives.clear();
    nativeFault = null;
    WorkLog.enabledForTest = true;
    var wire = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (call) async {
      final args = call.arguments is Map
          ? Map<String, dynamic>.from(call.arguments as Map)
          : <String, dynamic>{};
      if (call.method == 'workLogBegin') {
        final fault = nativeFault?.call(call.method, args);
        if (fault is Exception) throw fault;
        final corr = args['correlation_run_id'] as String?;
        final n = ++wire;
        final w = corr ?? '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';
        natives.add({'op': 'begin', 'exec': n, 'wire': w, 'corr': corr});
        return {
          'execution_id': '11111111-1111-4111-8111-111111111111:$n',
          'wire_run_id': w,
          'correlation_run_id': corr,
          'stream_epoch': '33333333-3333-4333-8333-333333333333',
          'start_seq': n,
        };
      }
      if (call.method == 'workLogFinish') {
        final exec = int.parse((args['execution_id'] as String).split(':').last);
        natives.add({'op': 'finish', 'exec': exec, 'code': args['result_code']});
      }
      return null;
    });
    dir = await Directory.systemTemp.createTemp('m4c-real-path-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
        path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    await store.setContext(ctx());
    await store.setMeta('local_dataset_id', 'local-1');
    CommunityUploader.stagingBranchForTest = true;
    peer = _Peer(_Provider());
  });

  tearDown(() async {
    CommunityUploader.stagingBranchForTest = null;
    CommunityUploader.v3RuntimeUploadForTest = null;
    WorkLog.enabledForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, null);
    final path = store.path;
    await store.db.close();
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  CommunityUploader uploader() => CommunityUploader(sharing: AllowedSharing(),
        gate: _Gate(),
        tokens: _Tokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'k',
        clientVersion: '2.7.0',
        httpClient: null,
        openStore: () async => store,
        random: Random(1),
      );

  /// What `V3AppRuntime.upload` does after the fences, with the production
  /// session function and the real V3Upload; only the report DB is skipped.
  void installRuntimePath() {
    CommunityUploader.v3RuntimeUploadForTest =
        (c, trigger, lease, fixedRunId, scope) async {
      final identity = (await CommunityAuthService.instance.workLogIdentity())!;
      final local = await store.localDatasetId();
      final state = SqlV3State(
        store.db,
        v3StateScope(owner: account, dataset: dataset, local: local),
      );
      await state.initialize();
      Future<bool> current() async => true;
      final result = await V3Upload(
        api: peer,
        state: state,
        current: current,
        runId: () async => fixedRunId,
        session: () => issueV3UploadSession(
          api: peer,
          state: state,
          context: c,
          owner: account,
          prove: (onAttemptId, binding) => AttestationHandshake(
            provider: peer.provider,
            transport: peer,
            pending: _Pending(),
            current: current,
            delay: (_) async {},
          ).run(
            nonceScope: {
              'purpose': 'upload',
              'account_id': identity.owner,
              'policy_version': c['policy_version'],
              'policy_sha256': c['consent_text_sha256'],
              'connection_id': c['connection_id'],
              'dataset_key': c['dataset_key'],
            },
            authGeneration: identity.loginEpoch,
            cloudProjectNumber: 1,
            device: const {},
            maxAttempts: 1,
            onRequest: (request) async {
              final id = await recordUploadSessionAttempt(
                store: store,
                identity: identity,
                context: c,
                request: request,
              );
              if (id != null) onAttemptId(id);
            },
          ),
          current: current,
          runId: () async => fixedRunId,
        ),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      ).run(
        inputs: [_input()],
        version: '2.7.0',
        trigger: trigger,
        datasetKey: dataset,
        accountId: account,
        binding: {
          'connection_id': connection,
          'consent_grant_id': grant,
          'writer_epoch': 7,
        },
      );
      return {for (final e in result.entries) e.key: e.value};
    };
  }

  /// Real DiagnosticsDelivery over the native rows the uploader produced.
  Future<Map<String, Object?>> deliverAndObserve(String scenario) async {
    // Native rows → one work_log batch, as the native queue would hand it over.
    final rows = <Map<String, dynamic>>[];
    final wireByExec = {
      for (final n in natives.where((n) => n['op'] == 'begin')) n['exec']: n['wire'],
    };
    var seq = 0;
    for (final n in natives) {
      rows.add({
        'seq': ++seq,
        'occurred_at_client': '2026-11-03T00:00:0${seq % 10}.000Z',
        'run_id': wireByExec[n['exec']],
        'category': 'upload',
        'stage': 'upload',
        'result_code': n['op'] == 'begin' ? 'started' : n['code'],
        'counts': {'attempted': 0},
        'duration_ms': 0,
        'app_version': '2.7.0',
      });
    }
    final queue = _Queue();
    if (rows.isNotEmpty) {
      queue.entries.add({
        'contract_version': 1,
        'kind': 'work_log',
        'owner_user_id': account,
        'install_id': install,
        'stream_epoch': '33333333-3333-4333-8333-333333333333',
        'batch_id': '44444444-4444-4444-8444-444444444444',
        'expected_ack_seq': 0,
        'rows': rows,
        'gaps': const [],
      });
    }
    final posted = <Map<String, dynamic>>[];
    final result = await DiagnosticsDelivery(
      base: Uri.parse('https://synthetic.invalid'),
      session: ({String? rejected}) async => (owner: account, token: 't'),
      queue: queue,
      client: MockClient((r) async {
        final b = (jsonDecode(utf8.decode(gzip.decode(r.bodyBytes))) as Map)
            .cast<String, dynamic>();
        posted.add(b);
        return http.Response(
          jsonEncode(
            b['kind'] == 'health'
                ? {
                    'contract_version': 1,
                    'kind': 'health',
                    'report_id': b['report_id'],
                    'received_at': '2026-11-03T00:00:00Z',
                  }
                : {
                    'contract_version': 1,
                    'kind': 'work_log',
                    'batch_id': b['batch_id'],
                    'ack_seq': rows.length,
                    'received_count': rows.length,
                    'lost_count': 0,
                    'server_time': '2026-11-03T00:00:00Z',
                  },
          ),
          200,
        );
      }),
      device: () async => {
        'install_id': install,
        'app_version': '2.7.0',
        'manufacturer': 'Synthetic',
        'model': 'Fixture',
        'android_version': '16',
        'sdk': 36,
        'security_patch': '2026-10-01',
      },
      now: () => DateTime.utc(2026, 11, 3),
    ).flush();
    expect(result, 'executed');
    final health = [
      for (final b in posted)
        if (b['kind'] == 'health')
          {'user_id': b['owner_user_id'], 'attempt_id': b['attempt_id']},
    ];
    final clientLogs = [
      for (final b in posted)
        if (b['kind'] == 'work_log')
          for (final r in (b['rows'] as List))
            {'user_id': b['owner_user_id'], 'run_id': (r as Map)['run_id']},
    ];
    // Server rows exist only if the client actually sent the request.
    final receipts = [
      for (final b in peer.ingest)
        {'user_id': account, 'run_id': b['run_id'], 'request_id': b['request_id']},
    ];
    final requests = [
      for (final b in peer.ingest)
        {'user_id': account, 'request_id': b['request_id'], 'session_id': b['session_id']},
    ];
    final sessions = [
      for (final e in peer.sessionIdByAttempt.entries)
        {'user_id': account, 'session_id': e.value, 'attempt_id': e.key},
    ];
    final healthAttempt = health.map((h) => h['attempt_id']).whereType<String>().firstOrNull;
    final obs = <String, Object?>{
      'scenario': scenario,
      'client_logs': clientLogs,
      'receipts': receipts,
      'requests': requests,
      'sessions': sessions,
      'health': health,
      'query_run_id': receipts.isNotEmpty
          ? receipts.first['run_id']
          : clientLogs.map((r) => r['run_id']).last,
      'query_attempt_id': healthAttempt ?? 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    };
    final out = File('build/m4c_join_$scenario.json');
    await out.parent.create(recursive: true);
    await out.writeAsString(const JsonEncoder.withIndent(' ').convert(obs));
    return obs;
  }

  test('normal path: observed keys satisfy the fixed join (matched)', () async {
    installRuntimePath();
    final r = await uploader().requestCommunityUpload('manual');
    expect(r.result, anyOf('sent', 'partial'));
    final obs = await deliverAndObserve('normal');
    expect(peer.sessionRequests, hasLength(1));
    expect(peer.ingest, hasLength(1));
    // K flows through every leg, produced by the real code:
    final k = r.runId;
    expect(peer.ingest.single['run_id'], k);
    expect((obs['client_logs'] as List).map((e) => e['run_id']), contains(k));
    expect((obs['health'] as List).single['attempt_id'],
        peer.sessionRequests.single['attempt_id']);
    expect(peer.ingest.single['session_id'],
        peer.sessionIdByAttempt['${peer.sessionRequests.single['attempt_id']}']);
    expect(joinState(obs), 'matched');
  });

  test('K missing from work_log (native writer down for the keyed begin) → not matched',
      () async {
    nativeFault = (m, a) =>
        (m == 'workLogBegin' && a['correlation_run_id'] != null)
            ? Exception('native writer down')
            : null;
    installRuntimePath();
    final r = await uploader().requestCommunityUpload('manual');
    expect(r.result, anyOf('sent', 'partial')); // upload outcome unaffected (MW5)
    final obs = await deliverAndObserve('k_missing');
    expect(joinState(obs), 'mismatch');
  });

  test('session issue fails after K begin → no receipt, never matched', () async {
    peer.failSession = true;
    installRuntimePath();
    final r = await uploader().requestCommunityUpload('manual');
    expect(r.result, isNot('sent'));
    expect(peer.ingest, isEmpty);
    final obs = await deliverAndObserve('session_fail');
    expect(joinState(obs), isNot('matched'));
    // the K log row exists and is closed as a failure/deferral, not completed
    final finishes = natives.where((n) => n['op'] == 'finish').map((n) => n['code']).toList();
    expect(finishes, isNot(contains('completed')));
  });

  test('other user health / swapped attempt / swapped K → not matched', () async {
    installRuntimePath();
    await uploader().requestCommunityUpload('manual');
    final base = await deliverAndObserve('variants_base');
    Map<String, Object?> clone() =>
        (jsonDecode(jsonEncode(base)) as Map).cast<String, Object?>();
    var o = clone();
    (o['health'] as List).first['user_id'] = '99999999-9999-4999-8999-999999999999';
    expect(joinState(o), 'mismatch');
    o = clone();
    o['query_attempt_id'] = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
    expect(joinState(o), 'mismatch');
    o = clone();
    o['query_run_id'] = '00000000-0000-4000-8000-000000000001'; // preflight wire id
    expect(joinState(o), isNot('matched'));
    // Differential (P3-A): only the request row's user differs — the fixed SQL
    // joins on (user_id, request_id) / (user_id, session_id), so this is not linked.
    o = clone();
    (o['requests'] as List).first['user_id'] = '99999999-9999-4999-8999-999999999999';
    expect(joinState(o), isNot('matched'));
    // and only the session row's user differs
    o = clone();
    (o['sessions'] as List).first['user_id'] = '99999999-9999-4999-8999-999999999999';
    expect(joinState(o), isNot('matched'));
  });
}
