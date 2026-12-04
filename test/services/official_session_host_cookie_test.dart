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

const _hostSession = '__Host-JSESSIONID';
const _legacySession = 'JSESSIONID';
const _hostRefresh = '__Host-safepeople.refreshToken';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    StandaloneApiService.resetPacingForTest();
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

  for (final prefix in ['', '__Host-', '__Secure-']) {
    test('포털 로그인·갱신·조회에 ${prefix.isEmpty ? '기본' : prefix} 이름을 쓴다', () async {
      const notes = 'safepeople.loginState';
      const access = 'safepeople.accessToken';
      const refresh = 'safepeople.refreshToken';
      final bootstrap = {
        '${prefix}JSESSIONID': 'rsa-session',
        '${prefix}WMONID': 'monitor',
      };
      Map<String, String> issued(String phase) => {
        ...bootstrap,
        '${prefix}JSESSIONID': '$phase-session',
        '$prefix$access': '$phase-access',
        '$prefix$refresh': '$phase-refresh',
        '$prefix$notes': 'Y',
      };
      List<Cookie> toCookies(Map<String, String> values) => [
        for (final e in values.entries) Cookie(e.key, e.value)..maxAge = 600,
      ];
      var passwordGrants = 0;
      var refreshGrants = 0;
      StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
        expect(req.uri.host, 'www.safetyreport.go.kr');
        if (req.uri.path.endsWith('getPublicKey')) {
          return _Response(200, jsonEncode(_rsaKey), toCookies(bootstrap));
        }
        expect(req.uri.path, '/oauth/token');
        final sent = {for (final c in req.cookies) c.name: c.value};
        final form = Uri.splitQueryString(req.body.toString());
        if (form['grant_type'] == 'password') {
          passwordGrants++;
          expect(sent, bootstrap);
          return _Response(200, '{}', toCookies(issued('login')));
        }
        expect(form['grant_type'], 'refresh_token');
        refreshGrants++;
        expect(sent, issued('login'));
        return _Response(200, '{}', toCookies(issued('refreshed')));
      });

      expect(
        await StandaloneAuthService.login('tester', 'pw-secret'),
        'login-access',
      );
      expect((await StandaloneAuthService.relogin()).token, 'refreshed-access');
      expect(passwordGrants, 1);
      expect(refreshGrants, 1);
      final stored = (await StandaloneAuthService.storedSession())!;
      expect(stored.cookies, issued('refreshed'));
      expect(stored.cookieExpiry.keys, unorderedEquals(stored.cookies.keys));
      expect(stored.sessionCookieLive, isTrue);
      expect(
        await StandaloneAuthService.readReauthenticationSession('tester'),
        isNotNull,
      );

      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((req) async {
            expect(req.url.host, 'www.safetyreport.go.kr');
            expect(req.url.path, '/api/v1/portal/mypage/mysafereport');
            expect(req.headers['Authorization'], 'BEARER refreshed-access');
            expect(
              req.headers['Cookie']?.split('; '),
              unorderedEquals(
                issued('refreshed').entries.map((e) => '${e.key}=${e.value}'),
              ),
            );
            return http.Response('{"result":[],"totalCnt":0}', 200);
          });
      expect(
        await StandaloneApiService.fetchTotalCount(years: {DateTime.now().year}),
        0,
      );
    });
  }

  test('포털 쿠키 이름은 한 개의 접두사와 정확한 대소문자가 필요하다', () {
    final cookies = {
      '__Host-__Secure-JSESSIONID': 'nested',
      '__host-JSESSIONID': 'lowercase-prefix',
      '__Host-jsessionid': 'lowercase-name',
      '__Host-WMONID-extra': 'suffix',
      '__Secure-unrelated': 'other',
    };
    expect(OfficialSession.hasSessionCookie(cookies), isFalse);
    expect(
      OfficialSession.mergeCookies({}, [
        for (final e in cookies.entries) Cookie(e.key, e.value),
      ]),
      isEmpty,
    );
    final session = OfficialSession(
      token: 'token',
      username: 'tester',
      epoch: '',
      cookies: cookies,
      cookieExpiry: {for (final name in cookies.keys) name: 9999999999999},
    );
    expect(session.cookieHeader, isEmpty);
    final restored = OfficialSession.decode(session.encode())!;
    expect(restored.cookies, isEmpty);
    expect(restored.cookieExpiry, isEmpty);
  });

  test('이름 변형이 함께 오면 각각 저장하고 토큰에 우선순위를 적용한다', () {
    final cookies = {
      'safepeople.accessToken': 'legacy',
      '__Secure-safepeople.accessToken': 'secure',
      '__Host-safepeople.accessToken': 'host',
    };
    final received = OfficialSession.mergeCookies({}, [
      for (final e in cookies.entries) Cookie(e.key, e.value),
    ]);
    final session = OfficialSession(
      token: 'token',
      username: 'tester',
      epoch: '',
      cookies: received,
    );
    expect(received, cookies);
    expect(
      session.cookieHeader.split('; '),
      unorderedEquals(cookies.entries.map((e) => '${e.key}=${e.value}')),
    );
    expect(OfficialSession.accessTokenFromCookies(received), 'host');
    final withoutHost = OfficialSession.mergeCookies(received, [
      Cookie('__Host-safepeople.accessToken', 'deleted')..maxAge = 0,
    ]);
    expect(withoutHost, {
      'safepeople.accessToken': 'legacy',
      '__Secure-safepeople.accessToken': 'secure',
    });
    expect(OfficialSession.accessTokenFromCookies(withoutHost), 'secure');
  });

  test('새 세션 쿠키만 받은 키 응답으로 로그인하고 그 쿠키를 그대로 보낸다', () async {
    final tokenRequests = <_Request>[];
    StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
      if (req.uri.path.endsWith('getPublicKey')) {
        return _Response(200, jsonEncode(_rsaKey), [
          Cookie(_hostSession, 'host-rsa-secret'),
          Cookie('WMONID', 'monitor-secret'),
        ]);
      }
      expect(req.uri.path, '/oauth/token');
      tokenRequests.add(req);
      return _Response(
        200,
        jsonEncode({'access_token': 'host-token', 'expires_in': 599}),
        [Cookie(_hostSession, 'host-session-1')],
      );
    });

    expect(
      await StandaloneAuthService.login('tester', 'pw-secret'),
      'host-token',
    );
    expect(tokenRequests, hasLength(1));
    expect(
      tokenRequests.single.cookies.map((c) => '${c.name}=${c.value}'),
      containsAll(['$_hostSession=host-rsa-secret', 'WMONID=monitor-secret']),
    );
    expect(
      tokenRequests.single.cookies.map((c) => c.name),
      isNot(contains(_legacySession)),
    );

    final session = (await StandaloneAuthService.storedSession())!;
    expect(session.ready, isTrue);
    expect(session.cookies[_hostSession], 'host-session-1');
    expect(session.cookieHeader, contains('$_hostSession=host-session-1'));
    expect(
      await StandaloneAuthService.readReauthenticationSession('tester'),
      isNotNull,
    );

    // 저장된 이름 그대로 상세 조회에도 보낸다.
    StandaloneApiService.httpClientFactoryForTest = () => MockClient((
      req,
    ) async {
      expect(req.headers['Cookie'], contains('$_hostSession=host-session-1'));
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
          Cookie(_legacySession, 'legacy-rsa-secret'),
        ]);
      }
      expect(req.uri.path, '/oauth/token');
      tokenRequests.add(req);
      return _Response(
        200,
        jsonEncode({'access_token': 'legacy-token', 'expires_in': 599}),
        [Cookie(_legacySession, 'legacy-session-1')],
      );
    });

    expect(
      await StandaloneAuthService.login('tester', 'pw-secret'),
      'legacy-token',
    );
    expect(
      tokenRequests.single.cookies.map((c) => '${c.name}=${c.value}'),
      contains('$_legacySession=legacy-rsa-secret'),
    );
    final session = (await StandaloneAuthService.storedSession())!;
    expect(session.ready, isTrue);
    expect(session.cookieHeader, contains('$_legacySession=legacy-session-1'));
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
      cookies: {_hostSession: 'host-session-0', _hostRefresh: 'refresh-0'},
      cookieExpiry: {
        _hostRefresh: DateTime.now()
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
          Cookie(_hostSession, 'host-session-1'),
          Cookie(_hostRefresh, 'refresh-1')..maxAge = 1800,
        ],
      );
    });

    final result = await StandaloneAuthService.relogin();
    expect(result.outcome, ReloginOutcome.success);
    expect(result.token, 'refreshed-token');
    expect(refreshRequests, hasLength(1));
    expect(
      refreshRequests.single.cookies.map((c) => '${c.name}=${c.value}'),
      contains('$_hostSession=host-session-0'),
    );
    final session = (await StandaloneAuthService.storedSession())!;
    expect(session.ready, isTrue);
    expect(session.sessionCookieLive, isTrue);
    expect(session.cookies[_hostSession], 'host-session-1');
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
      cookies: {_hostSession: 'expired'},
      cookieExpiry: {_hostSession: past},
    );
    expect(expired.ready, isTrue);
    expect(expired.sessionCookieLive, isFalse);
    expect(
      OfficialSession(
        token: 't',
        username: 'tester',
        epoch: '',
        cookies: {_legacySession: 'still-here'},
      ).sessionCookieLive,
      isTrue,
    );
  });
}
