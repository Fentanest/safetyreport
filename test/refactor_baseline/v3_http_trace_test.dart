import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/models/app_mode.dart';

import '../community/sharing_fixture.dart';

final _snapshot = File(
  'test/refactor_baseline/snapshots/v3_http_trace.json',
);

const _receipt = '11111111-1111-4111-8111-111111111111';
final _url = 'https://example.supabase.co';
final _namespace = projectNamespace(_url);
const _context = {
  'contributor_fingerprint': 'ffffffffffffffffffffffffffffffff',
  'connection_id': '11111111-2222-4333-8444-555555555555',
  'writer_epoch': 1,
  'dataset_key': 'dddddddddddddddd',
  'consent_grant_id': '22222222-3333-4444-8444-666666666666',
  'policy_version': '2026-09-28.1',
  'consent_text_sha256': 'h',
  'source_app': 'safetyreport-mobile',
  'source_mode': 'standalone',
};

const _headerAllowlist = [
  'content-type',
  'content-encoding',
  'accept',
  'x-client-info',
  'apikey',
  'authorization',
];

String? _header(http.BaseRequest request, String name) {
  for (final entry in request.headers.entries) {
    if (entry.key.toLowerCase() == name) return entry.value;
  }
  return null;
}

String _bearer(String value) => value.replaceFirst(
  RegExp(r'^Bearer .+$'),
  'Bearer <token>',
);

Map<String, Object?> _headers(http.BaseRequest request) => {
  for (final name in _headerAllowlist)
    if ((_header(request, name) ?? '').isNotEmpty)
      name: name == 'authorization'
          ? _bearer(_header(request, name)!)
          : _header(request, name)!,
};

Map<String, Object?> _requestRecord(
  http.Request request, {
  required int batchCount,
}) => {
  'method': request.method,
  'path': request.url.path,
  'headers': _headers(request),
  'body_keys': (jsonDecode(utf8.decode(request.bodyBytes)) as Map)
      .keys
      .cast<String>()
      .toList()
    ..sort(),
  'batch_count': batchCount,
};

Map<String, Object?> _v3Body(String requestId, int events) => {
  'protocol': 3,
  'purpose': 'upload',
  'request_id': requestId,
  'events': [
    for (var i = 0; i < events; i++) {'event_id': 'event-$i'},
  ],
};

Future<Map<String, Object?>> _v3TransportTrace() async {
  final requests = <Map<String, Object?>>[];
  final tokens = <String>[];
  final responses = <http.Response Function(http.Request)>[
    (_) => http.Response(
      jsonEncode({'protocol': 3, 'results': []}),
      200,
    ),
    (_) => http.Response(
      jsonEncode({
        'error': {'code': 'auth_required', 'retryable': false},
      }),
      401,
    ),
    (_) => http.Response(
      jsonEncode({'protocol': 3, 'results': []}),
      200,
    ),
    (_) => http.Response(
      jsonEncode({
        'error': {'code': 'payload_too_large', 'retryable': false},
      }),
      413,
    ),
  ];
  var attempt = 0;
  final client = MockClient((request) async {
    final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
    requests.add(
      _requestRecord(
        request,
        batchCount: (body['events'] as List).length,
      ),
    );
    return responses[attempt++](request);
  });
  addTearDown(client.close);
  final api = V3Http(
    origin: _url,
    publicKey: 'synthetic',
    client: client,
    token: ({rejected}) async {
      tokens.add(rejected == null ? 'initial' : 'rejected:tok');
      return rejected == null ? 'tok' : 'tok2';
    },
    current: () async => true,
  );

  final normalStart = requests.length;
  final normalTokens = tokens.length;
  final normal = await api.post(
    'community-ingest-v3',
    _v3Body('request-normal', 1),
  );
  final normalRequests = requests.sublist(normalStart);
  final normalTokenCalls = tokens.sublist(normalTokens);

  final refreshStart = requests.length;
  final refreshTokens = tokens.length;
  final refreshed = await api.post(
    'community-ingest-v3',
    _v3Body('request-refresh', 1),
  );
  final refreshRequests = requests.sublist(refreshStart);
  final refreshTokenCalls = tokens.sublist(refreshTokens);

  final tooLargeStart = requests.length;
  final tooLargeTokens = tokens.length;
  Object? tooLarge;
  try {
    await api.post('community-ingest-v3', _v3Body('request-too-large', 1));
  } on V3Failure catch (error) {
    tooLarge = {'code': error.code, 'status': error.httpStatus};
  }
  final tooLargeRequests = requests.sublist(tooLargeStart);
  final tooLargeTokenCalls = tokens.sublist(tooLargeTokens);

  return {
    'normal': {
      'response_keys': normal.keys.toList()..sort(),
      'token_calls': normalTokenCalls,
      'requests': normalRequests,
    },
    '401_refresh': {
      'response_keys': refreshed.keys.toList()..sort(),
      'token_calls': refreshTokenCalls,
      'requests': refreshRequests,
    },
    '413_too_large': {
      'error': tooLarge,
      'token_calls': tooLargeTokenCalls,
      'requests': tooLargeRequests,
    },
  };
}

class _Recorder {
  final requests = <Map<String, Object?>>[];
  _Reply Function(Map<String, dynamic>, Map<String, String>)? responder;

  late final http.Client client = MockClient((request) async {
    final body = jsonDecode(request.body) as Map<String, dynamic>;
    requests.add(
      _requestRecord(request, batchCount: (body['events'] as List).length),
    );
    final reply = responder!(
      body,
      {for (final entry in request.headers.entries) entry.key: entry.value},
    );
    return http.Response.bytes(
      utf8.encode(reply.$3),
      reply.$1,
      headers: reply.$2,
    );
  });
}

typedef _Reply = (int, Map<String, String>, String);

_Reply _ack(List events) => (
  200,
  const {},
  jsonEncode({
    'protocol': 1,
    'request_id': 'request-ack',
    'results': [
      for (final event in events)
        {
          'event_id': (event as Map)['event_id'],
          'status': 'accepted',
          'durable': true,
          'receipt_id': _receipt,
          'projection_status': 'published',
        },
    ],
  }),
);

_Reply _error(int status, String code) => (
  status,
  const {},
  jsonEncode({
    'error': {'code': code, 'message': 'synthetic', 'retryable': false},
  }),
);

class _Gate implements CommunityGateCheck {
  @override
  Future<bool> requireFresh() async => true;
  @override
  String? get blockedState => null;
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  final calls = <String>[];
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async {
    calls.add(rejected == null ? 'initial' : 'rejected:tok');
    return CommunityTokenResult(
      CommunityTokenStatus.ok,
      rejected == null ? 'tok' : 'tok2',
    );
  }
}

class _ZeroRandom implements Random {
  static final _ids = Random(7);
  @override
  double nextDouble() => 0.0;
  @override
  int nextInt(int max) => _ids.nextInt(max);
  @override
  bool nextBool() => false;
}

Map<String, Object?> _adapter(int index) => {
  'processing_status': '수용',
  'penalty_amount': '과태료: 40,000원',
  'report_date': '2026-09-01',
  'response_date': '2026-09-10',
  'processing_agency': '서울특별시 중구청',
  'person_in_charge': '홍길동',
  'car_number': '12가3456',
  'violation_location': '서울특별시 중구 세종대로 110',
  'entry_value': '불법주정차신고',
  'penalty_points': '',
  'geocode': {'status': 'pending'},
  'progress_status': '처리완료 $index',
};

Future<Map<String, Object?>> _uploaderTrace() async {
  sqfliteFfiInit();
  final directory = await Directory.systemTemp.createTemp('sr_v3_trace_');
  addTearDown(() => directory.delete(recursive: true));
  final path = '${directory.path}/community.db';
  final store = await CommunityStore.open(
    scopeRoot: '$path.scope',
    path: path,
    factory: databaseFactoryFfi,
  );
  addTearDown(() => CommunityStore.closeForTest(path));
  await store.setContext(_context);

  final recorder = _Recorder();
  addTearDown(recorder.client.close);
  final tokens = _Tokens();
  CommunityUploader uploader() => CommunityUploader(
    sharing: AllowedSharing(),
    gate: _Gate(),
    tokens: tokens,
    appMode: () async => AppMode.standalone,
    supabaseUrl: _url,
    publishableKey: 'sb_publishable_x',
    clientVersion: '1.3.5',
    httpClient: recorder.client,
    openStore: () async => store,
    random: _ZeroRandom(),
    now: () => DateTime.utc(2026, 9, 27),
    sleep: (_) async {},
    requestBudget: 25,
    bodyLimit: maxBodyBytes,
  );
  Future<void> captureReport(int index) async {
    final result = await captureFn(
      _adapter(index),
      sourceReportId: 'R$index',
      trigger: 'realtime',
      store: store,
      scope: await UploadScope.read(
        store: store,
        projectNamespace: _namespace,
      ),
    );
    await markPersonalSave(result.eventId, true, store: store);
  }

  for (var index = 0; index < 20; index++) {
    await captureReport(index);
  }
  recorder.responder = (body, _) => _ack(body['events'] as List);
  final normalTokens = tokens.calls.length;
  await uploader().requestCommunityUpload('manual');
  final normal = [...recorder.requests];
  final normalTokenCalls = tokens.calls.sublist(normalTokens);

  recorder.requests.clear();
  await captureReport(99);
  recorder.responder = (body, headers) =>
      headers['Authorization'] == 'Bearer tok2'
      ? _ack(body['events'] as List)
      : _error(401, 'auth_required');
  final refreshTokens = tokens.calls.length;
  await uploader().requestCommunityUpload('recovery');
  final refresh = [...recorder.requests];
  final refreshTokenCalls = tokens.calls.sublist(refreshTokens);

  recorder.requests.clear();
  for (var index = 0; index < 20; index++) {
    await captureReport(1000 + index);
  }
  recorder.responder = (body, _) => (body['events'] as List).length > 10
      ? _error(413, 'payload_too_large')
      : _ack(body['events'] as List);
  await uploader().requestCommunityUpload('manual');
  final bisect = [...recorder.requests];

  return {
    'normal_twenty': {
      'token_calls': normalTokenCalls,
      'requests': normal,
    },
    '401_refresh': {
      'token_calls': refreshTokenCalls,
      'requests': refresh,
    },
    '413_bisect': bisect,
  };
}

const captureFn = capture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late bool diagnostics;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    diagnostics = RuntimeDiagnostics.enabled;
    RuntimeDiagnostics.enabled = false;
  });
  tearDown(() => RuntimeDiagnostics.enabled = diagnostics);

  test('v3 ingest and legacy batch uploads keep their exact HTTP trace',
      () async {
    final expected =
        jsonDecode(_snapshot.readAsStringSync()) as Map<String, Object?>;
    final actual = <String, Object?>{
      'v3_transport': await _v3TransportTrace(),
      'uploader': await _uploaderTrace(),
    };
    expect(actual, equals(expected));
  });
}
