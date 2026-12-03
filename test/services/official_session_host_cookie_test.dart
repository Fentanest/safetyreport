// 2026-12-03: 포털이 세션 쿠키 이름을 JSESSIONID에서 __Host-JSESSIONID로 바꿨다.
// 키 응답이 새 이름만 줄 때 로그인·갱신·저장 세션 판정이 새 이름을 쓰는지 확인한다.
// 실제 계정이나 안전신문고 서버에 요청하지 않는다(가짜 응답만 사용).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Headers implements HttpHeaders {
  final values = <String, String>{};
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name.toLowerCase()] = '$value';
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _Response extends StreamView<List<int>> implements HttpClientResponse {
  _Response(this.statusCode, String body, this.cookies)
    : super(Stream.value(utf8.encode(body)));
  @override
  final int statusCode;
  @override
  final List<Cookie> cookies;
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _Request implements HttpClientRequest {
  _Request(this.uri, this.reply);
  @override
  final Uri uri;
  final _Response Function(_Request) reply;
  @override
  final _Headers headers = _Headers();
  @override
  final List<Cookie> cookies = [];
  final body = StringBuffer();
  @override
  void write(Object? value) => body.write(value);
  @override
  Future<HttpClientResponse> close() async => reply(this);
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _Client implements HttpClient {
  _Client(this.reply);
  final _Response Function(_Request) reply;
  @override
  Future<HttpClientRequest> getUrl(Uri uri) async => _Request(uri, reply);
  @override
  Future<HttpClientRequest> postUrl(Uri uri) async => _Request(uri, reply);
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

Map<String, String> get _rsaKey => {
  'RSAModulus': List.filled(128, 'c7').join(),
  'RSAExponent': '10001',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({
      AppPrefsKeys.standalonePassword: 'pw-secret',
    });
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.secureStorageV10Migrated: true,
    });
    StandaloneAuthService.invalidateOperations();
    StandaloneAuthService.transientRetryDelay = Duration.zero;
  });

  tearDown(() {
    StandaloneAuthService.httpClientFactoryForTest = null;
    StandaloneApiService.httpClientFactoryForTest = null;
  });

  test('새 세션 쿠키만 받은 키 응답으로 로그인하고 그 쿠키를 그대로 보낸다', () async {
    final tokenRequests = <_Request>[];
    StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
      if (req.uri.path.endsWith('getPublicKey')) {
        return _Response(200, jsonEncode(_rsaKey), [
          Cookie(OfficialSession.sessionCookie, 'host-rsa-secret'),
          Cookie('WMONID', 'monitor-secret'),
        ]);
      }
      expect(req.uri.path, '/oauth/token');
      tokenRequests.add(req);
      return _Response(
        200,
        jsonEncode({'access_token': 'host-token', 'expires_in': 599}),
        [Cookie(OfficialSession.sessionCookie, 'host-session-1')],
      );
    });

    expect(
      await StandaloneAuthService.login('tester', 'pw-secret'),
      'host-token',
    );
    expect(tokenRequests, hasLength(1));
    expect(
      tokenRequests.single.cookies.map((c) => '${c.name}=${c.value}'),
      containsAll([
        '${OfficialSession.sessionCookie}=host-rsa-secret',
        'WMONID=monitor-secret',
      ]),
    );
    expect(
      tokenRequests.single.cookies.map((c) => c.name),
      isNot(contains(OfficialSession.legacySessionCookie)),
    );

    final session = (await StandaloneAuthService.storedSession())!;
    expect(session.ready, isTrue);
    expect(session.cookies[OfficialSession.sessionCookie], 'host-session-1');
    expect(
      session.cookieHeader,
      contains('${OfficialSession.sessionCookie}=host-session-1'),
    );
    expect(
      await StandaloneAuthService.readReauthenticationSession('tester'),
      isNotNull,
    );

    // 저장된 이름 그대로 상세 조회에도 보낸다.
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((req) async {
          expect(
            req.headers['Cookie'],
            contains('${OfficialSession.sessionCookie}=host-session-1'),
          );
          return http.Response('{}', 200);
        });
    expect(
      (await StandaloneApiService.fetchOfficialAttachment(
        Uri.parse('https://www.safetyreport.go.kr/fileDown/synthetic'),
      )).statusCode,
      200,
    );
  });

  test('옛 세션 쿠키만 받아도 예전처럼 로그인한다', () async {
    final tokenRequests = <_Request>[];
    StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
      if (req.uri.path.endsWith('getPublicKey')) {
        return _Response(200, jsonEncode(_rsaKey), [
          Cookie(OfficialSession.legacySessionCookie, 'legacy-rsa-secret'),
        ]);
      }
      expect(req.uri.path, '/oauth/token');
      tokenRequests.add(req);
      return _Response(
        200,
        jsonEncode({'access_token': 'legacy-token', 'expires_in': 599}),
        [Cookie(OfficialSession.legacySessionCookie, 'legacy-session-1')],
      );
    });

    expect(
      await StandaloneAuthService.login('tester', 'pw-secret'),
      'legacy-token',
    );
    expect(
      tokenRequests.single.cookies.map((c) => '${c.name}=${c.value}'),
      contains('${OfficialSession.legacySessionCookie}=legacy-rsa-secret'),
    );
    final session = (await StandaloneAuthService.storedSession())!;
    expect(session.ready, isTrue);
    expect(
      session.cookieHeader,
      contains('${OfficialSession.legacySessionCookie}=legacy-session-1'),
    );
    expect(
      await StandaloneAuthService.readReauthenticationSession('tester'),
      isNotNull,
    );
  });

  test('새 세션 쿠키만 저장돼 있어도 토큰 갱신과 저장 세션 판정이 통과한다', () async {
    await StandaloneAuthService.saveToken(
      'stale-token',
      username: 'tester',
      expiresAt: DateTime.now()
          .add(const Duration(minutes: 1))
          .millisecondsSinceEpoch,
      cookies: {
        OfficialSession.sessionCookie: 'host-session-0',
        OfficialSession.refreshCookie: 'refresh-0',
      },
      cookieExpiry: {
        OfficialSession.refreshCookie: DateTime.now()
            .add(const Duration(minutes: 30))
            .millisecondsSinceEpoch,
      },
    );
    expect(
      await StandaloneAuthService.readReauthenticationSession('tester'),
      isNotNull,
    );

    final refreshRequests = <_Request>[];
    StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
      expect(req.uri.path, '/oauth/token');
      refreshRequests.add(req);
      expect(req.body.toString(), contains('grant_type=refresh_token'));
      return _Response(
        200,
        jsonEncode({'access_token': 'refreshed-token', 'expires_in': 599}),
        [
          Cookie(OfficialSession.sessionCookie, 'host-session-1'),
          Cookie(OfficialSession.refreshCookie, 'refresh-1')..maxAge = 1800,
        ],
      );
    });

    final result = await StandaloneAuthService.relogin();
    expect(result.outcome, ReloginOutcome.success);
    expect(result.token, 'refreshed-token');
    expect(refreshRequests, hasLength(1));
    expect(
      refreshRequests.single.cookies.map((c) => '${c.name}=${c.value}'),
      contains('${OfficialSession.sessionCookie}=host-session-0'),
    );
    final session = (await StandaloneAuthService.storedSession())!;
    expect(session.ready, isTrue);
    expect(session.sessionCookieLive, isTrue);
    expect(session.cookies[OfficialSession.sessionCookie], 'host-session-1');
    expect(
      await StandaloneAuthService.readReauthenticationSession('tester'),
      isNotNull,
    );
  });

  test('세션 쿠키가 살아 있다는 판정은 만료 시각과 두 이름을 모두 본다', () {
    final past = DateTime.now()
        .subtract(const Duration(seconds: 1))
        .millisecondsSinceEpoch;
    final expired = OfficialSession(
      token: 't',
      username: 'tester',
      epoch: '',
      cookies: {OfficialSession.sessionCookie: 'expired'},
      cookieExpiry: {OfficialSession.sessionCookie: past},
    );
    expect(expired.ready, isTrue);
    expect(expired.sessionCookieLive, isFalse);
    expect(
      OfficialSession(
        token: 't',
        username: 'tester',
        epoch: '',
        cookies: {OfficialSession.legacySessionCookie: 'still-here'},
      ).sessionCookieLive,
      isTrue,
    );
  });
}
