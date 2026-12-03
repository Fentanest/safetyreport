import 'package:flutter/foundation.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/background_login_check.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const secure = FlutterSecureStorage();
  var logins = 0;
  var expiresIn = 3600;
  var tokenResponseStatus = 200;
  final logs = <String>[];
  late DebugPrintCallback originalPrint;
  setUp(() {
    logs.clear();
    originalPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    StandaloneAuthService.invalidateOperations();
    StandaloneAuthService.loginOverride = null;
    StandaloneAuthService.passwordReaderOverride = null;
    StandaloneAuthService.transientRetryDelay = Duration.zero;
    FlutterSecureStorage.setMockInitialValues({
      AppPrefsKeys.standalonePassword: 'password-secret',
    });
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.secureStorageV10Migrated: true,
    });
    logins = 0;
    expiresIn = 3600;
    tokenResponseStatus = 200;
    StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
      if (req.uri.path.endsWith('getPublicKey')) {
        return _Response(
          200,
          jsonEncode({
            'RSAModulus': List.filled(128, 'c7').join(),
            'RSAExponent': '10001',
          }),
          [
            Cookie('JSESSIONID', 'rsa-secret'),
            Cookie('WMONID', 'monitor-secret'),
          ],
        );
      }
      expect(req.uri.path, '/oauth/token');
      expect(
        req.cookies.map((c) => '${c.name}=${c.value}'),
        containsAll(['JSESSIONID=rsa-secret', 'WMONID=monitor-secret']),
      );
      expect(req.body.toString(), isNot(contains('password-secret')));
      logins++;
      if (tokenResponseStatus != 200) {
        return _Response(tokenResponseStatus, '{}', []);
      }
      return _Response(
        200,
        jsonEncode({
          'access_token': 'token-secret-$logins',
          'expires_in': expiresIn,
        }),
        [Cookie('JSESSIONID', 'session-secret-$logins')],
      );
    });
  });
  tearDown(() {
    debugPrint = originalPrint;
    StandaloneAuthService.httpClientFactoryForTest = null;
    StandaloneApiService.httpClientFactoryForTest = null;
  });

  test(
    'real login path stores RSA and rotated token cookies with token in secure bundle',
    () async {
      await secure.write(
        key: StandaloneAuthService.nativeSessionStorageKey,
        value: 'old-native-session',
      );
      await StandaloneAuthService.login('tester', 'password-secret');
      expect(
        await secure.read(key: StandaloneAuthService.nativeSessionStorageKey),
        isNull,
      );
      final session = await StandaloneAuthService.storedSession();
      expect(session!.token, 'token-secret-1');
      await StandaloneAuthService.clearOtherAccountSession('tester');
      expect(await StandaloneAuthService.getStoredToken(), 'token-secret-1');
      expect(
        session.cookieHeader,
        'JSESSIONID=session-secret-1; WMONID=monitor-secret',
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(AppPrefsKeys.standaloneToken), isNull);
      expect(
        await secure.read(key: StandaloneAuthService.sessionStorageKey),
        contains('session-secret-1'),
      );
      await StandaloneAuthService.clearToken();
      expect(
        await secure.read(key: StandaloneAuthService.sessionStorageKey),
        isNull,
      );
      expect(await secure.read(key: AppPrefsKeys.standalonePassword), isNull);
      expect(await StandaloneAuthService.getStoredToken(), isNull);
    },
  );

  test(
    'cookie-delivered portal token logs in and authorizes requests',
    () async {
      // 2026-10-30 실측: 포털이 본문에 access_token 없이
      // Set-Cookie(safepeople.accessToken)로만 토큰을 내린다. expires_in도
      // 빠져 JWT exp로 만료를 정한다.
      final header = base64Url.encode(utf8.encode(jsonEncode({'alg': 'none'})));
      final payload = base64Url.encode(
        utf8.encode(
          jsonEncode({
            'exp': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1200,
          }),
        ),
      );
      final cookieToken = '$header.$payload.sig';
      StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
        if (req.uri.path.endsWith('getPublicKey')) {
          return _Response(
            200,
            jsonEncode({
              'RSAModulus': List.filled(128, 'c7').join(),
              'RSAExponent': '10001',
            }),
            [
              Cookie('JSESSIONID', 'rsa-secret'),
              Cookie('WMONID', 'monitor-secret'),
            ],
          );
        }
        return _Response(200, jsonEncode({'token_type': 'bearer'}), [
          Cookie('JSESSIONID', 'session-secret-cookie'),
          Cookie('safepeople.accessToken', cookieToken),
        ]);
      });
      await StandaloneAuthService.login('tester', 'password-secret');
      final session = await StandaloneAuthService.storedSession();
      expect(session!.token, cookieToken);
      expect(
        session.cookieHeader,
        contains('safepeople.accessToken=$cookieToken'),
      );
      expect(
        session.cookieHeader,
        contains('JSESSIONID=session-secret-cookie'),
      );
      // JWT exp(1200초)를 썼다는 증거 — 고정 기본값(600초)이면 1000초를 넘지 않는다.
      expect(
        await StandaloneAuthService.tokenRemainingSeconds(),
        greaterThan(1000),
      );
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((req) async {
            expect(req.headers['Authorization'], 'BEARER $cookieToken');
            expect(
              req.headers['Cookie'],
              contains('safepeople.accessToken=$cookieToken'),
            );
            return http.Response('{}', 200);
          });
      final res = await StandaloneApiService.fetchOfficialAttachment(
        Uri.parse('https://www.safetyreport.go.kr/fileDown/synthetic'),
      );
      expect(res.statusCode, 200);
    },
  );

  group('portal refresh token', () {
    // 2026-10-30 실측: 포털 토큰은 쿠키로만 오고 10분짜리다. 재로그인은 포털 웹처럼
    // grant_type=refresh_token 을 먼저 쓰고, 안 되면 비밀번호 로그인으로 넘어간다.
    var refreshStatus = 200;
    var refreshGivesToken = true;
    var useHostCookies = false;
    final refreshRequests = <_Request>[];
    var passwordLogins = 0;
    Cookie cookie(String name, String value, int maxAge) =>
        Cookie(name, value)..maxAge = maxAge;
    setUp(() {
      refreshStatus = 200;
      refreshGivesToken = true;
      useHostCookies = false;
      refreshRequests.clear();
      passwordLogins = 0;
      StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
        final sessionName = useHostCookies ? '__Host-JSESSIONID' : 'JSESSIONID';
        if (req.uri.path.endsWith('getPublicKey')) {
          return _Response(
            200,
            jsonEncode({
              'RSAModulus': List.filled(128, 'c7').join(),
              'RSAExponent': '10001',
            }),
            [Cookie(sessionName, 'rsa-secret')],
          );
        }
        expect(req.uri.path, '/oauth/token');
        if (req.body.toString().contains('grant_type=refresh_token')) {
          refreshRequests.add(req);
          if (refreshStatus != 200) {
            return _Response(
              refreshStatus,
              jsonEncode({
                'error': 'invalid_grant',
                'error_description': 'session has expired',
              }),
              [
                cookie('safepeople.accessToken', '', 0),
                cookie('safepeople.refreshToken', '', 0),
              ],
            );
          }
          return _Response(
            200,
            jsonEncode({'token_type': 'bearer', 'expires_in': 599}),
            [
              if (refreshGivesToken)
                cookie(
                  useHostCookies
                      ? '__Host-safepeople.accessToken'
                      : 'safepeople.accessToken',
                  'refreshed-access',
                  600,
                ),
              cookie(
                useHostCookies
                    ? '__Host-safepeople.refreshToken'
                    : 'safepeople.refreshToken',
                'refreshed-refresh',
                1800,
              ),
              if (useHostCookies) ...[
                cookie('safepeople.accessToken', 'deleted', 0),
                cookie('safepeople.refreshToken', '', 0),
              ],
              Cookie(sessionName, 'refreshed-session'),
            ],
          );
        }
        passwordLogins++;
        return _Response(
          200,
          jsonEncode({'token_type': 'bearer', 'expires_in': 599}),
          [
            cookie(
              'safepeople.accessToken',
              'login-access-$passwordLogins',
              600,
            ),
            cookie(
              'safepeople.refreshToken',
              'login-refresh-$passwordLogins',
              1800,
            ),
            if (useHostCookies) ...[
              cookie('__Host-safepeople.accessToken', 'host-access', 600),
              cookie('__Host-safepeople.refreshToken', 'host-refresh', 1800),
            ],
            cookie('safepeople.loginState', 'Y', 1800),
            Cookie(sessionName, 'login-session-$passwordLogins'),
          ],
        );
      });
    });

    test(
      'relogin refreshes with the whole session cookie set, no password',
      () async {
        await StandaloneAuthService.login('tester', 'password-secret');
        expect(passwordLogins, 1);
        final result = await StandaloneAuthService.relogin();
        expect(result.outcome, ReloginOutcome.success);
        expect(result.token, 'refreshed-access');
        expect(passwordLogins, 1);
        expect(refreshRequests, hasLength(1));
        expect(
          refreshRequests.single.cookies.map((c) => '${c.name}=${c.value}'),
          containsAll([
            'JSESSIONID=login-session-1',
            'safepeople.refreshToken=login-refresh-1',
          ]),
        );
        expect(
          refreshRequests.single.body.toString(),
          isNot(contains('password')),
        );
        final session = await StandaloneAuthService.storedSession();
        expect(session!.token, 'refreshed-access');
        expect(session.cookies['JSESSIONID'], 'refreshed-session');
        expect(session.cookies['safepeople.refreshToken'], 'refreshed-refresh');
        expect(session.cookieLive('safepeople.refreshToken'), isTrue);
        // 갱신된 리프레시 쿠키로 다시 갱신한다(회전된 값).
        await StandaloneAuthService.relogin();
        expect(
          refreshRequests.last.cookies.map((c) => '${c.name}=${c.value}'),
          contains('safepeople.refreshToken=refreshed-refresh'),
        );
        expect(passwordLogins, 1);
      },
    );

    test(
      'refresh without a new access token is not saved as the old token',
      () async {
        await StandaloneAuthService.login('tester', 'password-secret');
        refreshGivesToken = false;
        final result = await StandaloneAuthService.relogin();
        expect(refreshRequests, hasLength(1));
        expect(result.token, 'login-access-2');
        expect(passwordLogins, 2);
      },
    );

    test('2.7.8 rejection blocks both refresh and password requests', () async {
      expect(
        (await StandaloneAuthService.relogin()).outcome,
        ReloginOutcome.success,
      );
      final prefs = await SharedPreferences.getInstance();
      const reason = '저장된 비밀번호를 확인해 주세요. (401)';
      await prefs.setString(AppPrefsKeys.standaloneAuthLastMessage, reason);
      await prefs.setString(
        AppPrefsKeys.standaloneAuthLastOutcome,
        ReloginOutcome.rejected.name,
      );
      for (var i = 0; i < 2; i++) {
        final result = await StandaloneAuthService.relogin();
        expect(result.outcome, ReloginOutcome.rejected);
        expect(result.message, reason);
        expect(result.httpStatus, 401);
      }
      expect(refreshRequests, isEmpty);
      expect(passwordLogins, 1);
    });

    test('host refresh removes both old token cookies with Max-Age=0', () async {
      useHostCookies = true;
      expect(
        await StandaloneAuthService.login('tester', 'password-secret'),
        'host-access',
      );
      expect((await StandaloneAuthService.relogin()).token, 'refreshed-access');
      expect(passwordLogins, 1);
      expect(
        {for (final c in refreshRequests.single.cookies) c.name: c.value},
        containsPair('__Host-safepeople.refreshToken', 'host-refresh'),
      );
      expect(
        refreshRequests.single.cookies.map((cookie) => cookie.name),
        containsAll(['safepeople.accessToken', 'safepeople.refreshToken']),
      );
      final session = (await StandaloneAuthService.storedSession())!;
      expect(session.cookies, isNot(contains('safepeople.accessToken')));
      expect(session.cookies, isNot(contains('safepeople.refreshToken')));
      expect(
        session.cookieHeader.split('; '),
        unorderedEquals([
          '__Host-JSESSIONID=refreshed-session',
          '__Host-safepeople.accessToken=refreshed-access',
          '__Host-safepeople.refreshToken=refreshed-refresh',
          'safepeople.loginState=Y',
        ]),
      );
      expect(session.cookieLive('__Host-safepeople.refreshToken'), isTrue);
      expect(session.cookieExpiry, isNot(contains('safepeople.accessToken')));
      expect(session.cookieExpiry, isNot(contains('safepeople.refreshToken')));

      expect((await StandaloneAuthService.relogin()).token, 'refreshed-access');
      expect(passwordLogins, 1);
      expect({
        for (final c in refreshRequests.last.cookies) c.name: c.value,
      }, session.cookies);
    });

    test('rejected refresh falls back to password login', () async {
      await StandaloneAuthService.login('tester', 'password-secret');
      refreshStatus = 400;
      final result = await StandaloneAuthService.relogin();
      expect(result.outcome, ReloginOutcome.success);
      expect(result.token, 'login-access-2');
      expect(refreshRequests, hasLength(1));
      expect(passwordLogins, 2);
      final session = await StandaloneAuthService.storedSession();
      expect(session!.cookies['safepeople.refreshToken'], 'login-refresh-2');
    });

    test(
      'expired refresh cookie is not sent; password login instead',
      () async {
        await StandaloneAuthService.login('tester', 'password-secret');
        final stored = (await StandaloneAuthService.storedSession())!;
        final past = DateTime.now()
            .subtract(const Duration(seconds: 1))
            .millisecondsSinceEpoch;
        await StandaloneAuthService.saveToken(
          stored.token,
          expiresAt: past,
          username: stored.username,
          cookies: stored.cookies,
          cookieExpiry: {
            ...stored.cookieExpiry,
            'safepeople.refreshToken': past,
          },
        );
        final reloaded = (await StandaloneAuthService.storedSession())!;
        expect(reloaded.cookieLive('safepeople.refreshToken'), isFalse);
        expect(
          reloaded.cookieHeader,
          isNot(contains('safepeople.refreshToken')),
        );
        final result = await StandaloneAuthService.relogin();
        expect(result.token, 'login-access-2');
        expect(refreshRequests, isEmpty);
      },
    );
  });

  test(
    'legacy token without cookies logs in BEFORE first list request; list/detail/photo send matching cookies',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.standaloneToken, 'legacy-token');
      await prefs.setString(AppPrefsKeys.standaloneTokenUsername, 'tester');
      var calls = 0;
      StandaloneApiService.httpClientFactoryForTest = () => MockClient((
        req,
      ) async {
        calls++;
        expect(logins, 1);
        expect(req.headers['Authorization'], 'BEARER token-secret-1');
        expect(req.headers['Cookie'], contains('JSESSIONID=session-secret-1'));
        expect(req.headers['Cookie'], contains('WMONID=monitor-secret'));
        // 목록은 연도 구간마다 건수를 묻는다(공식 사이트 1년 제한) — 모든 구간 요청에 같은 쿠키를 보낸다.
        return http.Response(
          req.url.queryParameters.containsKey('startRowNum')
              ? '{"result":[],"totalCnt":0}'
              : '{"result":{}}',
          200,
        );
      });
      await StandaloneApiService.fetchReportList();
      await StandaloneApiService.fetchReportDetail('synthetic');
      await StandaloneApiService.fetchOfficialAttachment(
        Uri.parse('https://www.safetyreport.go.kr/fileDown/synthetic'),
      );
      expect(
        calls,
        StandaloneApiService.listWindows(DateTime.now()).length + 2,
      );
    },
  );

  test(
    'response cookie rotation and deletion are persisted; stale old response cannot undo new login',
    () async {
      await StandaloneAuthService.login('tester', 'password-secret');
      final old = await StandaloneAuthService.storedSession();
      var calls = 0;
      StandaloneApiService.httpClientFactoryForTest = () => MockClient((
        req,
      ) async {
        calls++;
        expect(
          req.headers['Cookie'],
          contains(
            'JSESSIONID=${calls == 1 ? 'session-secret-1' : 'rotated-secret'}',
          ),
        );
        return http.Response(
          '{"result":{}}',
          200,
          headers: {
            'set-cookie':
                'JSESSIONID=rotated-secret; Path=/; Expires=Wed, 09 Jun 2099 10:18:14 GMT, WMONID=; Max-Age=0',
          },
        );
      });
      await StandaloneApiService.fetchReportDetail('x');
      await StandaloneApiService.fetchReportDetail('x');
      expect(
        (await StandaloneAuthService.storedSession())!.cookies.containsKey(
          'WMONID',
        ),
        isFalse,
      );
      await StandaloneAuthService.login('tester', 'password-secret');
      await StandaloneAuthService.updateResponseCookies(
        old!,
        'JSESSIONID=late',
      );
      expect(
        (await StandaloneAuthService.storedSession())!.cookies['JSESSIONID'],
        'session-secret-2',
      );
    },
  );

  for (final success in [true, false]) {
    test('401 forces fresh token and cookie; retry success=$success', () async {
      await StandaloneAuthService.login('tester', 'password-secret');
      var calls = 0;
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((req) async {
            calls++;
            expect(req.headers['Authorization'], 'BEARER token-secret-$calls');
            expect(
              req.headers['Cookie'],
              contains('JSESSIONID=session-secret-$calls'),
            );
            return http.Response(
              success && calls == 2 ? '{"result":{}}' : 'secret reflected body',
              success && calls == 2 ? 200 : 401,
            );
          });
      if (success) {
        await StandaloneApiService.fetchReportDetail('synthetic');
      } else {
        await expectLater(
          StandaloneApiService.fetchReportDetail('synthetic'),
          throwsA(
            isA<OfficialSessionRejectedException>()
                .having((e) => e.code, 'code', 'official_session_rejected')
                .having(
                  (e) => e.toString(),
                  'message',
                  isNot(contains('secret')),
                ),
          ),
        );
      }
      expect(calls, 2);
      expect(logins, 2);
      final output = logs.join('\n');
      expect(output, contains('status=401'));
      expect(output, contains('retry=1'));
      expect(output, isNot(contains('secret')));
      if (!success) expect(output, contains('official_session_rejected'));
    });
  }

  test('a short new session still relogs only once after 401', () async {
    expiresIn = 60;
    var calls = 0;
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((req) async {
          calls++;
          expect(req.headers['Authorization'], 'BEARER token-secret-$calls');
          return http.Response(
            calls == 1 ? '{}' : '{"result":{}}',
            calls == 1 ? 401 : 200,
          );
        });
    await StandaloneApiService.fetchReportDetail('synthetic');
    expect(logins, 2);
    expect(calls, 2);
  });

  test(
    'retry transport error cannot echo credentials into logs or UI',
    () async {
      await StandaloneAuthService.login('tester', 'password-secret');
      var calls = 0;
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((req) async {
            if (++calls == 1) return http.Response('token-secret', 401);
            throw http.ClientException(
              'token-secret session-secret password-secret',
            );
          });
      await expectLater(
        StandaloneApiService.fetchReportDetail('synthetic'),
        throwsA(
          isA<AuthTemporarilyUnavailableException>().having(
            (e) => e.message,
            'message',
            isNot(contains('secret')),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('secret')));
    },
  );

  test(
    'background login check upgrades legacy session using the same secure store',
    () async {
      expect(await BackgroundLoginCheck.run(), isFalse);
      expect(logins, 1);
      expect((await StandaloneAuthService.storedSession())!.ready, isTrue);
      expect(await BackgroundLoginCheck.run(), isFalse);
      expect(logins, 1);
    },
  );

  test(
    'account change/logout fences old response cookies; foreign URL never receives credentials',
    () async {
      await StandaloneAuthService.login('tester', 'password-secret');
      final old = (await StandaloneAuthService.storedSession())!;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'other');
      expect(await StandaloneAuthService.storedSession(), isNull);
      await StandaloneAuthService.updateResponseCookies(old, 'JSESSIONID=late');
      await StandaloneAuthService.clearOtherAccountSession('other');
      expect(
        await secure.read(key: StandaloneAuthService.sessionStorageKey),
        isNull,
      );
      await StandaloneAuthService.clearToken();
      await StandaloneAuthService.updateResponseCookies(old, 'JSESSIONID=late');
      expect(
        await secure.read(key: StandaloneAuthService.sessionStorageKey),
        isNull,
      );
      await expectLater(
        StandaloneApiService.fetchOfficialAttachment(
          Uri.parse('https://safetyreport.go.kr.evil.test/photo'),
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'background relogin cannot recreate a cleared session after mode switch',
    () async {
      await StandaloneAuthService.login('tester', 'password-secret');
      await StandaloneAuthService.clearToken();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.appMode, 'server');
      await secure.write(
        key: AppPrefsKeys.standalonePassword,
        value: 'password-secret',
      );
      final result = await StandaloneAuthService.relogin();
      expect(result.outcome, ReloginOutcome.transient);
      expect(logins, 1);
      expect(
        await secure.read(key: StandaloneAuthService.sessionStorageKey),
        isNull,
      );
      await expectLater(
        StandaloneAuthService.saveToken(
          'late',
          username: 'tester',
          requireCurrentUsername: true,
          cookies: {'JSESSIONID': 'late'},
        ),
        throwsA(isA<AuthTemporarilyUnavailableException>()),
      );
    },
  );

  test(
    'cookie parser keeps only official session cookies and handles Expires commas',
    () {
      final cookies = OfficialSession.mergeCookies(
        {},
        OfficialSession.parseSetCookie(
          'JSESSIONID=one; Expires=Wed, 09 Jun 2099 10:18:14 GMT, WMONID=two, unrelated=three',
        ),
      );
      expect(cookies, {'JSESSIONID': 'one', 'WMONID': 'two'});
    },
  );

  test('combined Set-Cookie parsing preserves host cookies and their expiry', () {
    final updates = OfficialSession.parseSetCookie(
      '__Host-safepeople.accessToken=new; Secure; Path=/; '
      'Expires=Wed, 09 Jun 2099 10:18:14 GMT, '
      '__Host-safepeople.refreshToken=deleted; Secure; Path=/; Max-Age=0, '
      'safepeople.accessToken=deleted; Max-Age=0, '
      'safepeople.refreshToken=legacy; Max-Age=1800',
    ).toList();
    final cookies = OfficialSession.mergeCookies({
      'JSESSIONID': 'fixture',
      '__Host-safepeople.refreshToken': 'old',
      'safepeople.accessToken': 'old',
    }, updates);
    final expiry = OfficialSession.mergeExpiry(const {}, updates, cookies);
    final stored = OfficialSession(
      token: 'new',
      username: 'tester',
      epoch: '',
      cookies: cookies,
      cookieExpiry: expiry,
    );
    final decoded = OfficialSession.decode(stored.encode())!;
    expect(decoded.cookieExpiry, expiry);
    expect(decoded.cookieLive('__Host-safepeople.accessToken'), isTrue);
    expect(decoded.cookieLive('safepeople.refreshToken'), isTrue);
    expect(
      decoded.cookieHeader,
      'JSESSIONID=fixture; __Host-safepeople.accessToken=new; safepeople.refreshToken=legacy',
    );
    final sessionExpired = OfficialSession(
      token: 'new',
      username: 'tester',
      epoch: '',
      cookies: decoded.cookies,
      cookieExpiry: {...expiry, '__Host-safepeople.accessToken': 1},
    );
    expect(
      sessionExpired.cookieHeader,
      isNot(contains('__Host-safepeople.accessToken')),
    );
  });

  test(
    'manual failures keep auto rejection and account verification can recover',
    () async {
      await StandaloneAuthService.saveToken(
        'still-valid',
        username: 'tester',
        cookies: {'JSESSIONID': 'existing'},
      );
      final prefs = await SharedPreferences.getInstance();
      const oldReason = '저장된 비밀번호를 확인해 주세요. (401)';
      await prefs.setInt(AppPrefsKeys.standaloneAuthLastAt, 1);
      await prefs.setString(AppPrefsKeys.standaloneAuthLastMessage, oldReason);
      await prefs.setString(AppPrefsKeys.standaloneAuthLastOutcome, 'rejected');
      final authHeaders = <String?>[];
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((req) async {
            authHeaders.add(req.headers['Authorization']);
            expect(req.url.path, '/api/v1/portal/mypage/mysafereport');
            return http.Response('{"result":[],"totalCnt":0}', 200);
          });
      Future<void> verifyAccount() async {
        final scope = (await StandaloneAuthService.nativeCredentials())!;
        await StandaloneApiService.verifyCurrentOfficialAccount(scope);
      }

      await verifyAccount();
      expect(logins, 0);

      final success = StandaloneAuthService.httpClientFactoryForTest;
      var response = 200;
      var attempts = 0;
      StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
        if (req.uri.path.endsWith('getPublicKey')) {
          return _Response(
            200,
            jsonEncode({
              'RSAModulus': List.filled(128, 'c7').join(),
              'RSAExponent': '10001',
            }),
            [Cookie('JSESSIONID', 'fixture')],
          );
        }
        attempts++;
        return _Response(response, '{}', []);
      });
      await expectLater(
        StandaloneAuthService.login('tester', 'new-password'),
        throwsA(isA<AuthTemporarilyUnavailableException>()),
      );
      await StandaloneAuthService.reloadStatus();
      expect(
        StandaloneAuthService.manualLoginFailure.value,
        contains('응답이 비어 있어요'),
      );
      expect(StandaloneAuthService.status.value?.message, oldReason);
      response = 400;
      await expectLater(
        StandaloneAuthService.login('tester', 'new-password'),
        throwsA(isA<LoginRejectedException>()),
      );
      expect(StandaloneAuthService.manualLoginFailure.value, endsWith('(400)'));
      expect((await StandaloneAuthService.relogin()).message, oldReason);
      await StandaloneAuthService.reloadStatus();
      expect(StandaloneAuthService.manualLoginFailure.value, endsWith('(400)'));
      expect(attempts, 2);

      StandaloneAuthService.httpClientFactoryForTest = success;
      await StandaloneAuthService.login('tester', 'new-password');
      await StandaloneAuthService.reloadStatus();
      expect(StandaloneAuthService.manualLoginFailure.value, isNull);
      expect(
        StandaloneAuthService.status.value?.outcome,
        ReloginOutcome.success,
      );
      await verifyAccount();
      expect(authHeaders, ['BEARER still-valid', 'BEARER token-secret-1']);
      expect(
        (await StandaloneAuthService.relogin()).outcome,
        ReloginOutcome.success,
      );
      expect(logins, 2);
    },
  );

  test('automatic relogin success clears the saved manual failure', () async {
    tokenResponseStatus = 500;
    await expectLater(
      StandaloneAuthService.login('tester', 'password-secret'),
      throwsA(
        isA<AuthTemporarilyUnavailableException>().having(
          (e) => e.httpStatus,
          'httpStatus',
          500,
        ),
      ),
    );
    await StandaloneAuthService.reloadStatus();
    expect(StandaloneAuthService.manualLoginFailure.value, endsWith('(500)'));

    expect(
      (await StandaloneAuthService.relogin()).outcome,
      ReloginOutcome.transient,
    );
    await StandaloneAuthService.reloadStatus();
    expect(StandaloneAuthService.manualLoginFailure.value, endsWith('(500)'));

    StandaloneAuthService.passwordReaderOverride = () async => null;
    expect(
      (await StandaloneAuthService.relogin()).outcome,
      ReloginOutcome.noCredentials,
    );
    await StandaloneAuthService.reloadStatus();
    expect(StandaloneAuthService.manualLoginFailure.value, endsWith('(500)'));

    StandaloneAuthService.passwordReaderOverride = null;
    tokenResponseStatus = 200;
    expect(
      (await StandaloneAuthService.relogin()).outcome,
      ReloginOutcome.success,
    );
    expect(StandaloneAuthService.manualLoginFailure.value, isNull);
    await StandaloneAuthService.reloadStatus();
    expect(StandaloneAuthService.manualLoginFailure.value, isNull);
    expect(StandaloneAuthService.status.value?.outcome, ReloginOutcome.success);
  });

  for (final missingPlugin in [false, true]) {
    test(
      missingPlugin
          ? 'missing metadata plugin preserves login errors and cleanup'
          : 'metadata platform errors preserve login errors and cleanup',
      () async {
        const channel = MethodChannel(
          'plugins.it_nomads.com/flutter_secure_storage',
        );
        const metadataKeys = {
          'official_rejected_scope_v1',
          'official_manual_login_failure_v1',
        };
        final originalPlatform = FlutterSecureStoragePlatform.instance;
        FlutterSecureStoragePlatform.instance =
            MethodChannelFlutterSecureStorage();
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final values = {AppPrefsKeys.standalonePassword: 'password-secret'};
        addTearDown(() {
          messenger.setMockMethodCallHandler(channel, null);
          FlutterSecureStoragePlatform.instance = originalPlatform;
        });
        messenger.setMockMethodCallHandler(channel, (call) async {
          final key = call.arguments['key'] as String;
          if (call.method == 'read') return values[key];
          if (metadataKeys.contains(key)) {
            if (missingPlugin) throw MissingPluginException();
            throw PlatformException(code: 'synthetic-storage-failure');
          }
          switch (call.method) {
            case 'write':
              values[key] = call.arguments['value'] as String;
            case 'delete':
              values.remove(key);
            default:
              throw StateError('Unexpected storage method: ${call.method}');
          }
          return null;
        });

        tokenResponseStatus = 500;
        await expectLater(
          StandaloneAuthService.login('tester', 'password-secret'),
          throwsA(
            isA<AuthTemporarilyUnavailableException>().having(
              (e) => e.httpStatus,
              'httpStatus',
              500,
            ),
          ),
        );
        expect(
          StandaloneAuthService.manualLoginFailure.value,
          endsWith('(500)'),
        );

        tokenResponseStatus = 400;
        expect(
          (await StandaloneAuthService.relogin()).outcome,
          ReloginOutcome.rejected,
        );
        expect(
          StandaloneAuthService.status.value?.outcome,
          ReloginOutcome.rejected,
        );
        expect(
          StandaloneAuthService.manualLoginFailure.value,
          endsWith('(500)'),
        );

        tokenResponseStatus = 200;
        expect(
          await StandaloneAuthService.login('tester', 'password-secret'),
          isNotEmpty,
        );
        expect(
          StandaloneAuthService.status.value?.outcome,
          ReloginOutcome.success,
        );
        expect(StandaloneAuthService.manualLoginFailure.value, isNull);

        await StandaloneAuthService.clearToken();
        expect(StandaloneAuthService.status.value, isNull);
        expect(StandaloneAuthService.manualLoginFailure.value, isNull);
        expect(values, isEmpty);
      },
    );
  }

  test(
    'login rejection keeps the official site notice (e.g. locked account)',
    () async {
      StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
        if (req.uri.path.endsWith('getPublicKey')) {
          return _Response(
            200,
            jsonEncode({
              'RSAModulus': List.filled(128, 'c7').join(),
              'RSAExponent': '10001',
            }),
            [Cookie('JSESSIONID', 'rsa-secret')],
          );
        }
        return _Response(
          400,
          jsonEncode({'error_description': '비밀번호 5회 오류로 계정이 잠겼습니다.'}),
          const [],
        );
      });
      await expectLater(
        StandaloneAuthService.login('tester', 'password-secret'),
        throwsA(
          isA<LoginRejectedException>().having(
            (e) => e.message,
            'message',
            '비밀번호 5회 오류로 계정이 잠겼습니다.',
          ),
        ),
      );
      expect(StandaloneAuthService.manualLoginFailure.value, endsWith('(400)'));
      await StandaloneAuthService.clearToken();
      await StandaloneAuthService.reloadStatus();
      expect(StandaloneAuthService.manualLoginFailure.value, isNull);
      expect(await secure.read(key: AppPrefsKeys.standalonePassword), isNull);
    },
  );

  for (final reason in ['SMS 인증이 필요합니다', 'Wi-Fi 연결을 확인해 주세요.', 'CSV 파일 확인이 필요합니다.', 'EXIF 정보를 확인해 주세요.']) {
    test(
      'Korean official rejection keeps abbreviations: $reason',
      () async {
        StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
          if (req.uri.path.endsWith('getPublicKey')) {
            return _Response(
              200,
              jsonEncode({
                'RSAModulus': List.filled(128, 'c7').join(),
                'RSAExponent': '10001',
              }),
              [Cookie('JSESSIONID', 'rsa-secret')],
            );
          }
          return _Response(
            400,
            jsonEncode({'error_description': reason}),
            const [],
          );
        });
        await expectLater(
          StandaloneAuthService.login('tester', 'password-secret'),
          throwsA(
            isA<LoginRejectedException>().having(
              (e) => e.message,
              'message',
              reason,
            ),
          ),
        );
      },
    );

  }

  test('native session drops cookies whose Max-Age or Expires has passed', () {
    final merged = OfficialSession.mergeNativeCookies(
      const {},
      const {},
      OfficialSession.parseSetCookie(
        'A=1; Path=/,B=2; Max-Age=3600,C=3; Max-Age=0,D=4; Expires=Wed, 21 Oct 2015 07:28:00 GMT',
      ),
    );
    expect(merged.cookies.keys, unorderedEquals(['A', 'B']));
    expect(merged.expiry.keys, ['B']);
    final stale = OfficialSession(
      token: 't',
      username: 'u',
      epoch: '',
      allCookies: true,
      cookies: const {'A': '1', 'B': '2'},
      cookieExpiry: {
        'B': DateTime.now()
            .subtract(const Duration(seconds: 1))
            .millisecondsSinceEpoch,
      },
    );
    expect(stale.cookieHeader, 'A=1');
    final roundTrip = OfficialSession.decode(
      OfficialSession(
        token: 't',
        username: 'u',
        epoch: '',
        allCookies: true,
        cookies: merged.cookies,
        cookieExpiry: merged.expiry,
      ).encode(),
      allCookies: true,
    )!;
    expect(roundTrip.cookieExpiry, merged.expiry);
    expect(roundTrip.cookieHeader, contains('B=2'));
  });
}
