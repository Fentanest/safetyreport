import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/photo_capture_time.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sunwi_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/http_trace_recorder.dart';

const _contractPath = 'contracts/safepeople-read-vectors.json';
const _exifPath = 'contracts/exif-vectors.json';
const _snapshotPath =
    'test/refactor_baseline/snapshots/official_http_trace.json';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('공식 HTTP 요청 추적 스냅샷과 같다', () async {
    final expected =
        jsonDecode(File(_snapshotPath).readAsStringSync())
            as Map<String, dynamic>;
    final actual = await captureHttpTraceSnapshot();
    expect(actual, equals(expected));
  });
}

/// 기준 SHA의 외부 요청을 기록한다. 스냅샷 생성기는 이 함수를 그대로 부른다.
Future<Map<String, Object?>> captureHttpTraceSnapshot() async {
  final scenarios = <String, Object?>{};
  scenarios['portal_login_list_native_detail'] =
      await _portalLoginListNativeDetail();
  scenarios['portal_detail_401_relogin'] = await _portalDetail401Relogin();
  scenarios['portal_detail_429_exhausts_retries'] =
      await _portalDetail429();
  scenarios['satisfaction_submit_429_single_post'] =
      await _satisfactionSubmit429();
  scenarios['satisfaction_lookup_submit_verify'] =
      await _satisfactionLookupSubmitVerify();
  scenarios['photo_capture_request'] = await _photoCaptureRequest();
  scenarios['sunwi_region_request'] = await _sunwiRegionRequest();
  return {'scenarios': scenarios};
}

String _fixture(String path) => File(path).readAsStringSync();

Map<String, dynamic> _contractBase() =>
    (jsonDecode(_fixture(_contractPath)) as Map)['base']
        as Map<String, dynamic>;

void _resetServices() {
  StandaloneAuthService.invalidateOperations();
  StandaloneAuthService.loginOverride = null;
  StandaloneAuthService.passwordReaderOverride = null;
  StandaloneAuthService.httpClientFactoryForTest = null;
  StandaloneApiService.resetPacingForTest();
  StandaloneApiService.nowForTest = null;
  StandaloneApiService.sleepForTest = null;
  StandaloneApiService.httpClientFactoryForTest = null;
  StandaloneApiService.nativeEvidenceForTest = null;
  StandaloneApiService.abortWait = null;
  StandaloneApiService.rateLimitNotice = null;
  SafepeopleApiService.resetForTest();
  SafepeopleApiService.enabledForTest = false;
  SafepeopleApiService.httpClientFactoryForTest = null;
  SafepeopleApiService.sleepForTest = null;
  SafepeopleApiService.nowForTest = null;
}

void _mockPrefs({String? token, Map<String, String>? cookies}) {
  SharedPreferences.setMockInitialValues({
    AppPrefsKeys.standaloneUsername: 'tester',
    AppPrefsKeys.standalonePhoneNumber: '01012345678',
    AppPrefsKeys.appMode: 'standalone',
    AppPrefsKeys.secureStorageV10Migrated: true,
  });
  FlutterSecureStorage.setMockInitialValues({
    AppPrefsKeys.standalonePassword: 'password-secret',
    if (token != null)
      StandaloneAuthService.sessionStorageKey: OfficialSession(
        token: token,
        username: 'tester',
        epoch: '',
        expiresAt: DateTime.now()
            .add(const Duration(hours: 1))
            .millisecondsSinceEpoch,
        cookies: cookies ?? const {'JSESSIONID': 'fixture-cookie'},
      ).encode(),
  });
}

Map<String, Object?> _portalFields(String body) {
  final fields = Uri.splitQueryString(body);
  return {
    for (final key in (fields.keys.toList()..sort()))
      key: switch (key) {
        'C_PHONE2' => 'present',
        'STTEMNT_NO' || 'STSFDG_SCORE' || 'STSFDG_CAUSE' => fields[key],
        _ => 'present',
      },
  };
}

Future<List<Map<String, Object?>>> _portalLoginListNativeDetail() async {
  _resetServices();
  _mockPrefs();
  final recorder = HttpTraceRecorder();
  final auth = _AuthTrace(recorder);
  StandaloneAuthService.httpClientFactoryForTest = () => auth.client;
  await StandaloneAuthService.login('tester', 'password-secret');

  StandaloneApiService.nowForTest = () => recorder.now;
  StandaloneApiService.sleepForTest = (delay) async => recorder.sleep(delay);
  StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
    recorder.record(
      source: 'portal',
      method: req.method,
      uri: req.url,
      headers: req.headers,
    );
    final start = int.parse(req.url.queryParameters['startRowNum']!);
    final end = int.parse(req.url.queryParameters['endRowNum']!);
    final rows = <Map<String, Object?>>[
      for (var row = start; row <= end; row++)
        {
          'C_NO': 'SYN$row',
          'STTEMNT_NO': 'SPP-SYNTHETIC-$row',
          'C_A_TITLE': '(테스트) 합성 신고',
          'C_NOW': 1,
          'C_DATE': '2025-12-01',
        },
    ];
    return http.Response(
      jsonEncode({'result': rows, 'totalCnt': end}),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  });
  await StandaloneApiService.fetchReportList(
    startRow: 1,
    endRow: 2,
    years: const {2025},
  );

  final base = _contractBase();
  SafepeopleApiService.enabledForTest = true;
  SafepeopleApiService.nowForTest = () => recorder.now;
  SafepeopleApiService.sleepForTest = (delay) async => recorder.sleep(delay);
  SafepeopleClientIdentity.setDeviceForTest('30', 'Redmi K20 Pro');
  StandaloneApiService.nativeEvidenceForTest = (_) async =>
      base['previous'] as Map<String, dynamic>?;
  SafepeopleApiService.httpClientFactoryForTest = () => MockClient((req) async {
    final decoded = jsonDecode(req.body) as Map<String, dynamic>;
    final body = decoded['body'] as Map<String, dynamic>;
    recorder.record(
      source: 'app',
      method: req.method,
      uri: req.url,
      headers: req.headers,
      head: traceNativeHead(decoded['head'] as Map<String, dynamic>),
      fields: {
        for (final key in (body.keys.toList()..sort()))
          key: switch (key) {
            'cPass' || 'accessToken' => 'present',
            'cId' || 'cNo' || 'sttemntNo' => body[key],
            _ => 'present',
          },
      },
    );
    Map<String, dynamic> responseBody;
    switch (req.url.path) {
      case '/api/usr/login':
        responseBody = {
          'resCd': '0',
          'accessToken': 'native-token',
          'loginList': [
            {'cId': 'tester', 'cPhone2': '01012345678'},
          ],
        };
      case '/api/singo/mySingoDetail':
        responseBody = base['detail'] as Map<String, dynamic>;
      case '/api/singo/selectVhclSafeReport':
        responseBody = {
          'resCd': '0',
          'vhclData': base['vehicle'] as Map<String, dynamic>,
        };
      default:
        throw StateError('unexpected app route ${req.url.path}');
    }
    return http.Response(
      jsonEncode({
        'head': {'result_code': '200'},
        'body': responseBody,
      }),
      200,
      headers: {
        'content-type': 'application/json; charset=UTF-8',
        if (req.url.path == '/api/usr/login')
          'set-cookie': 'JSESSIONID=native-cookie; Path=/',
      },
    );
  });
  await StandaloneApiService.fetchReportDetail('SYN1');
  _resetServices();
  return recorder.entries;
}

Future<List<Map<String, Object?>>> _portalDetail401Relogin() async {
  _resetServices();
  _mockPrefs();
  final recorder = HttpTraceRecorder();
  final auth = _AuthTrace(recorder);
  StandaloneAuthService.httpClientFactoryForTest = () => auth.client;
  await StandaloneAuthService.login('tester', 'password-secret');

  StandaloneApiService.nowForTest = () => recorder.now;
  StandaloneApiService.sleepForTest = (delay) async => recorder.sleep(delay);
  var calls = 0;
  StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
    recorder.record(
      source: 'portal',
      method: req.method,
      uri: req.url,
      headers: req.headers,
    );
    calls++;
    if (calls == 1) {
      return http.Response(
        jsonEncode({
          'error': 'expired',
        }),
        401,
        headers: {'content-type': 'application/json'},
      );
    }
    return http.Response(
      jsonEncode({
        'result': {
          'C_NO': 'SYN1',
          'STTEMNT_NO': 'SPP-SYNTHETIC',
          'C_A_TITLE': '(테스트) 합성 신고',
          'C_NOW': 1,
          'C_DATE': '2025-12-01',
        },
      }),
      200,
      headers: {'content-type': 'application/json'},
    );
  });
  final detail = await StandaloneApiService.fetchReportDetail('SYN1');
  expect(detail.result['C_NO'], 'SYN1');
  _resetServices();
  return recorder.entries;
}

Future<List<Map<String, Object?>>> _portalDetail429() async {
  _resetServices();
  _mockPrefs(token: 'portal-token', cookies: const {'JSESSIONID': 'fixture'});
  final recorder = HttpTraceRecorder();
  await StandaloneAuthService.saveToken(
    'portal-token',
    username: 'tester',
    cookies: const {'JSESSIONID': 'fixture'},
  );
  StandaloneApiService.nowForTest = () => recorder.now;
  StandaloneApiService.sleepForTest = (delay) async => recorder.sleep(delay);
  StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
    recorder.record(
      source: 'portal',
      method: req.method,
      uri: req.url,
      headers: req.headers,
    );
    return http.Response(
      jsonEncode({'reason': 'detail_rate_limited'}),
      429,
      headers: {'content-type': 'application/json'},
    );
  });
  await expectLater(
    StandaloneApiService.fetchReportDetail('SYN1'),
    throwsA(isA<OfficialRateLimitedException>()),
  );
  _resetServices();
  return recorder.entries;
}

Future<List<Map<String, Object?>>> _satisfactionSubmit429() async {
  _resetServices();
  _mockPrefs(token: 'portal-token');
  final recorder = HttpTraceRecorder();
  await StandaloneAuthService.saveToken(
    'portal-token',
    username: 'tester',
    cookies: const {'JSESSIONID': 'fixture'},
  );
  StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
    final headers = Map<String, String>.of(req.headers);
    final referer = headers['Referer'] ?? headers['referer'];
    if (referer != null) {
      headers['Referer'] = referer.replaceAll('01012345678', '{phone}');
    }
    recorder.record(
      source: 'portal',
      method: req.method,
      uri: req.url,
      headers: headers,
      fields: req.method == 'POST' ? _portalFields(req.body) : null,
      path: req.url.path,
    );
    return http.Response('', 429);
  });
  await expectLater(
    StandaloneApiService.submitSatisfaction(
      'SPP-SYNTHETIC',
      score: 5,
      cause: '친절해요',
    ),
    throwsA(isA<OfficialRateLimitedException>()),
  );
  _resetServices();
  return recorder.entries;
}

Future<List<Map<String, Object?>>> _satisfactionLookupSubmitVerify() async {
  _resetServices();
  _mockPrefs(token: 'portal-token');
  final recorder = HttpTraceRecorder();
  await StandaloneAuthService.saveToken(
    'portal-token',
    username: 'tester',
    cookies: const {'JSESSIONID': 'fixture'},
  );
  var lookup = 0;
  StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
    final isPost = req.method == 'POST';
    final headers = Map<String, String>.of(req.headers);
    final referer = headers['Referer'] ?? headers['referer'];
    if (referer != null) {
      headers['Referer'] = referer.replaceAll('01012345678', '{phone}');
    }
    recorder.record(
      source: 'portal',
      method: req.method,
      uri: req.url,
      headers: headers,
      path: isPost
          ? '/api/v1/portal/statistics/satisfactionstatistics'
          : '/api/v1/portal/statistics/satisfactionstatistics/score/'
                'SPP-SYNTHETIC/{phone}',
      fields: isPost ? _portalFields(req.body) : null,
    );
    if (isPost) return http.Response('', 200);
    lookup++;
    return http.Response(
      jsonEncode({
        'result': lookup == 1
            ? {'STSFDG_SCORE': 0}
            : {'STSFDG_SCORE': 5, 'STSFDG_CAUSE': '친절해요'},
      }),
      200,
      headers: {'content-type': 'application/json'},
    );
  });
  final before = await StandaloneApiService.fetchSatisfactionStatus(
    'SPP-SYNTHETIC',
  );
  expect((before.score, before.exists), (null, true));
  await StandaloneApiService.submitSatisfaction(
    'SPP-SYNTHETIC',
    score: 5,
    cause: '친절해요',
  );
  final after = await StandaloneApiService.fetchSatisfactionStatus(
    'SPP-SYNTHETIC',
  );
  expect((after.score, after.cause), (5, '친절해요'));
  _resetServices();
  return recorder.entries;
}

Future<List<Map<String, Object?>>> _photoCaptureRequest() async {
  _resetServices();
  _mockPrefs(token: 'portal-token', cookies: const {'JSESSIONID': 'fixture'});
  final recorder = HttpTraceRecorder();
  await StandaloneAuthService.saveToken(
    'portal-token',
    username: 'tester',
    cookies: const {'JSESSIONID': 'fixture'},
  );
  final exif = (jsonDecode(_fixture(_exifPath)) as Map)['cases'] as List;
  final bytes = Uint8List.fromList([
    for (
      var i = 0;
      i < ((exif.first as Map)['hex'] as String).length;
      i += 2
    )
      int.parse(
        ((exif.first as Map)['hex'] as String).substring(i, i + 2),
        radix: 16,
      ),
  ]);
  final client = MockClient((req) async {
    recorder.record(
      source: 'portal',
      method: req.method,
      uri: req.url,
      headers: req.headers,
    );
    return http.Response.bytes(bytes, 200);
  });
  final captured = await fetchCaptureTime(
    'https://www.safetyreport.go.kr/fileDown/synthetic.jpg',
    client: client,
  );
  expect(captured, (exif.first as Map)['expect']);
  _resetServices();
  return recorder.entries;
}

Future<List<Map<String, Object?>>> _sunwiRegionRequest() async {
  _resetServices();
  _mockPrefs(token: 'portal-token');
  final recorder = HttpTraceRecorder();
  final requests = <Map<String, Object?>>[];
  final fake = _RecordingHttpClient((uri, headers) {
    requests.add({
      'method': 'GET',
      'path': uri.path,
      'query_keys': uri.queryParametersAll.keys.toList()..sort(),
      'headers': traceHeaders(headers),
    });
    return Uint8List.fromList(utf8.encode('{"result":[]}'));
  });
  final override = _FakeHttpOverrides(fake);
  final previous = HttpOverrides.current;
  HttpOverrides.global = override;
  try {
    final dataset = await SunwiService.fetchStandalone();
    expect(dataset.allRows, isEmpty);
    expect(dataset.payload.available, isFalse);
  } finally {
    HttpOverrides.global = previous;
  }
  recorder.record(
    source: 'portal',
    method: 'GET',
    uri: Uri.parse('https://www.safetyreport.go.kr/sunwi-first'),
    headers: const {},
    path: requests.isEmpty ? '' : requests.first['path'] as String,
    fields: {
      'request_count': requests.length,
      'query_keys': requests.isEmpty ? const [] : requests.first['query_keys'],
      'headers': requests.isEmpty ? const {} : requests.first['headers'],
    },
  );
  _resetServices();
  return recorder.entries;
}

class _AuthTrace {
  _AuthTrace(this.recorder);
  final HttpTraceRecorder recorder;
  late final HttpClient client = _TraceHttpClient((method, uri, headers, body) {
    final form = body == null ? const <String, String>{} : Uri.splitQueryString(body);
    recorder.record(
      source: 'auth',
      method: method,
      uri: uri,
      headers: headers,
      fields: {
        for (final key
            in <String>{
              ...uri.queryParametersAll.keys,
              ...form.keys,
            }.toList()
              ..sort())
          key: switch (key) {
            'password' => 'present',
            'grant_type' || 'username' || 'client_id' || 'loginType' =>
              uri.queryParameters[key] ?? form[key],
            _ => 'present',
          },
      },
    );
    if (uri.path.endsWith('getPublicKey')) {
      return _TraceResponse(
        200,
        jsonEncode({
          'RSAModulus': List.filled(128, 'c7').join(),
          'RSAExponent': '10001',
        }),
        [
          Cookie('JSESSIONID', 'rsa-cookie'),
        ],
      );
    }
    final refresh =
        uri.queryParameters['grant_type'] == 'refresh_token' ||
        form['grant_type'] == 'refresh_token';
    return _TraceResponse(
      200,
      jsonEncode({'token_type': 'bearer', 'expires_in': 3600}),
      [
        Cookie('JSESSIONID', refresh ? 'refreshed-cookie' : 'login-cookie'),
        Cookie(
          'safepeople.accessToken',
          refresh ? 'refreshed-token' : 'portal-token-1',
        )..maxAge = 1800,
        Cookie('safepeople.refreshToken', 'refresh-token')..maxAge = 1800,
      ],
    );
  });
}

class _TraceHeaders implements HttpHeaders {
  final values = <String, String>{};
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name.toLowerCase()] = '$value';
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name.toLowerCase()] = '$value';
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _TraceResponse extends StreamView<List<int>> implements HttpClientResponse {
  _TraceResponse(this.statusCode, String body, this.cookies)
    : super(Stream.value(utf8.encode(body)));
  @override
  final int statusCode;
  @override
  final List<Cookie> cookies;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _TraceRequest implements HttpClientRequest {
  _TraceRequest(this.uri, this.reply);
  @override
  final Uri uri;
  final _TraceResponse Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  )
  reply;
  @override
  final _TraceHeaders headers = _TraceHeaders();
  @override
  final List<Cookie> cookies = [];
  final body = StringBuffer();
  @override
  void write(Object? value) => body.write(value);
  @override
  Future<HttpClientResponse> close() async => reply(
    requestMethod ?? 'GET',
    uri,
    headers.values,
    body.isEmpty ? null : body.toString(),
  );
  String? requestMethod;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _TraceHttpClient implements HttpClient {
  _TraceHttpClient(this.reply);
  final _TraceResponse Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  )
  reply;
  @override
  Future<HttpClientRequest> getUrl(Uri uri) async {
    final request = _TraceRequest(uri, reply)..requestMethod = 'GET';
    return request;
  }

  @override
  Future<HttpClientRequest> postUrl(Uri uri) async {
    final request = _TraceRequest(uri, reply)..requestMethod = 'POST';
    return request;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpOverrides extends HttpOverrides {
  _FakeHttpOverrides(this.client);
  final HttpClient client;
  @override
  HttpClient createHttpClient(SecurityContext? context) => client;
}

class _RecordingHttpClient implements HttpClient {
  _RecordingHttpClient(this.respond);
  final Uint8List Function(Uri uri, Map<String, String> headers) respond;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _RecordingRequest(method, url, respond);
  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RecordingRequest implements HttpClientRequest {
  _RecordingRequest(this.method, this.uri, this.respond);
  @override
  final String method;
  @override
  final Uri uri;
  final Uint8List Function(Uri uri, Map<String, String> headers) respond;
  final _TraceHeaders headerMap = _TraceHeaders();
  @override
  HttpHeaders get headers => headerMap;
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await stream.drain<void>();
  }

  @override
  Future<HttpClientResponse> close() async =>
      _RecordingResponse(respond(uri, headerMap.values));
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RecordingResponse extends StreamView<List<int>>
    implements HttpClientResponse {
  _RecordingResponse(this.bytes) : super(Stream.value(bytes));
  final Uint8List bytes;
  @override
  int get statusCode => 200;
  @override
  int get contentLength => bytes.length;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;
  @override
  bool get isRedirect => false;
  @override
  bool get persistentConnection => false;
  @override
  String get reasonPhrase => 'OK';
  @override
  HttpHeaders get headers => _TraceHeaders();
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
