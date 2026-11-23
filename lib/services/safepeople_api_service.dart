import 'official_ios_failure.dart';
import 'server_error_message.dart';
import 'app_storage_scope.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'app_prefs_keys.dart';
import 'official_session.dart';
import 'official_ios_transport.dart';
import 'app_platform_capabilities.dart';
import 'native_video_tokens.dart';
import 'safepeople_adapter.dart';
import 'safepeople_client_identity.dart';
import 'standalone_auth_service.dart';

class NativeUnavailable implements Exception {
  const NativeUnavailable(this.code, [this.cause = '', this.httpStatus]);
  final int? httpStatus;
  final String code;

  /// 진단용 원인 종류(예외 타입 이름·OS 오류 번호). 주소·본문·계정값은 넣지 않는다.
  final String cause;
  @override
  String toString() => cause.isEmpty ? code : '$code($cause)';
}

/// 같은 mySingoDetail도 목록 상세와 영상 토큰 재조회는 번호 정책이 다르다.
enum _NativeReadPurpose {
  memberDetail('api/singo/mySingoDetail', true),
  vehicle('api/singo/selectVhclSafeReport', false),
  supplement('api/singo/selectMySafeReportSplmnt', false),
  videoToken('api/singo/mySingoDetail', false);

  const _NativeReadPurpose(this.path, this.usesMemberPhone);
  final String path;
  final bool usesMemberPhone;
}

/// Authenticated read-only app protocol. It never sends write/submit/SMS calls.
/// 요청 형식(UA·head·헤더·쿠키·토큰·버전 표식)은 공식 앱과 같다 — [SafepeopleClientIdentity].
class SafepeopleApiService {
  @visibleForTesting
  static bool? enabledForTest;
  @visibleForTesting
  static http.Client Function()? httpClientFactoryForTest;
  @visibleForTesting
  static Future<void> Function(Duration)? sleepForTest;
  @visibleForTesting
  static DateTime Function()? nowForTest;
  static DateTime _now() => nowForTest?.call() ?? DateTime.now();
  static Future<void>? _tail;
  static DateTime _nextAt = DateTime.fromMillisecondsSinceEpoch(0);
  static Future<OfficialSession>? _loginFuture;
  static String? _loginScope;

  /// 네트워크 오류(연결 끊김·시간 초과) 때 같은 요청을 다시 보내기 전 기다리는 시간. 다 쓰면 호출자가 동기화를 멈춘다.
  /// 앱용 호출 실패는 포털로 돌리지 않는다(2026-10-25 사용자 결정). 예전의 '실패하면 1분 동안 포털' 차단은 없앴다
  /// — 실기기에서 117건 중 68건이 그 때문에 포털로 몰렸다.
  static const _networkRetryWaits = [
    Duration(seconds: 1),
    Duration(seconds: 3),
    Duration(seconds: 10),
  ];
  static const _base = 'https://m.safetyreport.go.kr';
  static const _paths = {
    'api/usr/login',
    'api/singo/mySingoDetail',
    'api/singo/selectVhclSafeReport',
    'api/singo/selectMySafeReportSplmnt',
    'api/sys/insttSub3',
  };

  /// 앱용 요청 시작 간격. 2026-10-24 서버 부하를 줄이려 1초로 늘렸다가, 2026-10-25 실기기에서 상세가 느려
  /// 사용자 결정으로 0.5초로 되돌렸다.
  static const requestInterval = Duration(milliseconds: 500);

  /// 기관 이름 검색 한 기관당 최대 쪽수(쪽당 10건). 실측 최대 23쪽.
  static const _agencySearchMaxPages = 60;
  static const _agencyCacheHit = Duration(days: 180);
  static const _agencyCacheMiss = Duration(days: 7);

  @visibleForTesting
  static void resetForTest() {
    _tail = null;
    _nextAt = DateTime.fromMillisecondsSinceEpoch(0);
    _loginFuture = null;
    _loginScope = null;
    sendTimeout = const Duration(seconds: 10);
    unawaited(_dropSharedClient());
    SafepeopleClientIdentity.resetForTest();
  }

  static void _checkStop(bool Function()? stop) {
    if (stop?.call() == true) throw const OfficialRateLimitedException();
  }

  static Future<void> _wait(Duration delay, bool Function()? stop) async {
    _checkStop(stop);
    if (delay <= Duration.zero) return;
    if (sleepForTest != null) {
      await sleepForTest!(delay);
      _checkStop(stop);
      return;
    }
    final until = DateTime.now().add(delay);
    while (DateTime.now().isBefore(until)) {
      _checkStop(stop);
      final remaining = until.difference(DateTime.now());
      if (remaining <= Duration.zero) break;
      await Future<void>.delayed(
        remaining < const Duration(seconds: 1)
            ? remaining
            : const Duration(seconds: 1),
      );
    }
    _checkStop(stop);
  }

  static Duration _retryDelay(http.BaseResponse response, int fallback) {
    final header = response.headers['retry-after']?.trim();
    final seconds = header == null ? null : int.tryParse(header);
    if (seconds != null && seconds >= 0) return Duration(seconds: seconds);
    if (header != null) {
      try {
        final end = HttpDate.parse(header);
        var start = _now();
        try {
          start = HttpDate.parse(response.headers['date'] ?? '');
        } catch (_) {}
        final difference = end.difference(start);
        return difference > Duration.zero ? difference : Duration.zero;
      } catch (_) {}
    }
    return Duration(seconds: fallback);
  }

  /// 앱용 JSON 요청이 함께 쓰는 연결. 공식 앱(OkHttp)처럼 연결을 다시 쓰고, 요청마다 DNS·TCP·TLS 를 새로 맺지 않는다.
  /// 2026-10-25 실기기 측정: 새 연결마다 맺던 때 약 50~100건에 한 번 응답 헤더 전에 멈춰 20초 타임아웃을 기다렸다.
  /// 네트워크 오류가 나면 멈춘 연결이 남지 않게 버리고 다음 요청에서 새로 만든다.
  static http.Client? _client;

  /// 응답 헤더까지 기다리는 시간. 실측 응답은 1초 미만(최대 약 0.4초)이라 멈춘 요청을 오래 기다리지 않는다.
  @visibleForTesting
  static Duration sendTimeout = const Duration(seconds: 10);

  static http.Client _sharedClient() => _client ??= isIosApp
      ? OfficialIosClient()
      : IOClient(
          HttpClient()
            ..connectionTimeout = const Duration(seconds: 5)
            ..idleTimeout = const Duration(seconds: 15),
        );

  static Future<void> _dropSharedClient({bool timeout = false}) async {
    final old = _client;
    _client = null;
    if (old != null) await closeOfficialClient(old, timeout: timeout);
  }

  /// 앱용 요청 하나가 지나가는 관문: 앞 요청이 끝나고 [requestInterval]이 지나야 다음 요청을 보낸다.
  static Future<T> _gate<T>(
    Future<T> Function() send, {
    OfficialCredentialScope? scope,
    bool Function()? stop,
  }) async {
    final previous = _tail;
    final released = Completer<void>();
    _tail = released.future;
    if (previous != null) await previous;
    try {
      _checkStop(stop);
      if (scope != null) await StandaloneAuthService.checkNativeScope(scope);
      await _wait(_nextAt.difference(_now()), stop);
      if (scope != null) await StandaloneAuthService.checkNativeScope(scope);
      _nextAt = _now().add(requestInterval);
      return await send();
    } finally {
      released.complete();
      if (identical(_tail, released.future)) _tail = null;
    }
  }

  static Future<({Map<String, dynamic> body, String? cookie})> _post(
    String path,
    Map<String, dynamic> body,
    OfficialCredentialScope scope, {
    OfficialSession? session,
    bool Function()? stop,
    void Function(String)? notice,
    bool stopOnRateLimit = false,
  }) async {
    SafepeopleClientIdentity.requireSupported();
    requireProductionSource();
    if (!_paths.contains(path)) throw ArgumentError('지원하지 않는 공식 읽기 경로입니다.');
    const waits = [10, 20, 30, 60, 180, 300];
    var networkRetries = 0;
    for (var attempt = 0; ; attempt++) {
      final http.Response response;
      try {
        response = await _gate(
          () async {
            final testClient = httpClientFactoryForTest?.call();
            final client = testClient ?? _sharedClient();
            Timer? activeStop;
            Future<void>? stopping;
            Object? primary;
            if (isIosApp && stop != null) {
              activeStop = Timer.periodic(const Duration(milliseconds: 100), (
                timer,
              ) {
                if (stop()) {
                  timer.cancel();
                  if (identical(_client, client)) _client = null;
                  stopping = closeOfficialClient(client);
                  unawaited(
                    stopping!.then<void>((_) {}, onError: (Object _) {}),
                  );
                }
              });
            }
            try {
              final request = http.Request('POST', Uri.parse('$_base/$path'))
                ..followRedirects = false
                ..headers.addAll(
                  SafepeopleClientIdentity.jsonHeaders(
                    session?.cookieHeader ?? '',
                  ),
                )
                ..body = jsonEncode({
                  'head': await SafepeopleClientIdentity.head(),
                  'body': body,
                });
              return await http.Response.fromStream(
                await client.send(request).timeout(sendTimeout),
              ).timeout(const Duration(seconds: 20));
            } on SocketException catch (e) {
              primary = e;
              await awaitOfficialIosCleanup(
                _dropSharedClient,
                primary: primary,
              );
              throw NativeUnavailable(
                'native_network',
                'SocketException:${e.osError?.errorCode ?? '-'}',
              );
            } on TimeoutException {
              if (isIosApp) {
                primary = const OfficialIosTransportException('timeout');
                await awaitOfficialIosCleanup(
                  () => _dropSharedClient(timeout: true),
                  primary: primary,
                );
              } else {
                await _dropSharedClient(timeout: true);
              }
              if (isIosApp) {
                throw const OfficialIosTransportException('timeout');
              }
              throw const NativeUnavailable(
                'native_network',
                'TimeoutException',
              );
            } on http.ClientException catch (e) {
              primary = e;
              await awaitOfficialIosCleanup(
                _dropSharedClient,
                primary: primary,
              );
              throw NativeUnavailable(
                'native_network',
                e.runtimeType.toString(),
              );
            } catch (error) {
              primary = error;
              rethrow;
            } finally {
              activeStop?.cancel();
              if (stopping != null) {
                await awaitOfficialIosCleanup(
                  () => stopping!,
                  primary: primary,
                );
              }
              if (testClient != null) {
                await awaitOfficialIosCleanup(
                  () => closeOfficialClient(testClient),
                  primary: primary,
                );
              }
            }
          },
          scope: scope,
          stop: stop,
        );
      } on NativeUnavailable catch (e) {
        // 일시적인 네트워크 오류는 같은 요청을 짧게 기다렸다 다시 보낸다(관문 간격은 그대로 지킨다).
        debugPrint('[official_api] native_network_retry=$networkRetries $e');
        if (e.code != 'native_network' ||
            networkRetries >= _networkRetryWaits.length) {
          rethrow;
        }
        await _wait(_networkRetryWaits[networkRetries++], stop);
        attempt--;
        continue;
      }
      await StandaloneAuthService.checkNativeScope(scope);
      Map<String, dynamic>? decoded;
      if (response.bodyBytes.length <= 8 * 1024 * 1024) {
        try {
          final parsed = jsonDecode(utf8.decode(response.bodyBytes));
          if (parsed is Map<String, dynamic>) decoded = parsed;
        } catch (_) {}
      }
      final head = decoded?['head'];
      final code = head is Map ? '${head['result_code']}' : '';
      final result = decoded?['body'];
      final appError = result is Map ? '${result['errorCode'] ?? ''}' : '';
      final appLimited =
          result is Map &&
          ('${result['resCd']}' == '429' ||
              [
                'request_limited',
                'detail_rate_limited',
                'rate_limited',
                'too_many_requests',
              ].contains(appError.toLowerCase()));
      if (response.statusCode == 429 || code == '429' || appLimited) {
        final wait = _retryDelay(
          response,
          waits[attempt < waits.length ? attempt : waits.length - 1],
        );
        _nextAt = _now().add(wait);
        if (stopOnRateLimit ||
            path == 'api/usr/login' ||
            attempt >= waits.length) {
          throw OfficialRateLimitedException(httpStatus: response.statusCode);
        }
        notice?.call(
          httpStatusMessage(
            '안전신문고 요청 제한으로 ${wait.inSeconds}초 기다린 뒤 이어서 받습니다.',
            response.statusCode,
          ),
        );
        continue;
      }
      if (response.statusCode == 401 || code == '401') {
        if (path == 'api/usr/login') {
          throw OfficialSessionRejectedException(
            httpStatus: response.statusCode,
          );
        }
        throw NativeUnavailable('native_unauthorized', '', response.statusCode);
      }
      // 공식 3.2.9 `common_api.js`(D37/D38): 서버는 토큰이 없거나 만료된 요청을 200 + `errorCode`
      // IDOR_APP_UPDATE_REQUIRED/IDOR_LOGIN_REQUIRED 로 거절하고, 공식 앱은 토큰을 지우고 다시 로그인한다.
      // 업무 오류로 보면 그 신고를 포털로 우회하므로 401 과 같이 다시 로그인한 뒤 한 번 재시도한다.
      // 회원 토큰을 싣는 경로(모두 `_read` 의 재로그인·재시도를 탄다)에만 적용한다 — 기관 검색은 토큰이 없고
      // `_read` 를 거치지 않아 여기서 던지면 재시도 없이 네트워크 오류로 바뀐다.
      if (SafepeopleClientIdentity.jwtPaths.contains(path) &&
          [
            'IDOR_APP_UPDATE_REQUIRED',
            'IDOR_LOGIN_REQUIRED',
          ].contains(appError)) {
        throw NativeUnavailable('native_unauthorized', '', response.statusCode);
      }
      // 앱용이 신고 한 건을 찾지 못하면(404) 그 신고만 포털로 보강한다 — 세션 거부로 보면 그 신고 하나 때문에 매번
      // 동기화 전체가 멈춘다(2026-10-25 검토). 소유 불일치(IDOR)는 계정·세션 문제일 수 있어 예전처럼 멈춘다.
      if (_reportPaths.contains(path) &&
          (response.statusCode == 404 || code == '404')) {
        throw const NativeCompatibilityException('native_report_unavailable');
      }
      if (response.statusCode == 403 ||
          code == '403' ||
          (path != 'api/usr/login' &&
              (response.statusCode == 404 || code == '404')) ||
          ['IDOR_OWNER_MISMATCH', 'IDOR_VHCL_NOT_OWNED'].contains(appError)) {
        throw OfficialSessionRejectedException(httpStatus: response.statusCode);
      }
      if (response.statusCode == 200 &&
          code == '200' &&
          result is Map<String, dynamic> &&
          '${result['resCd']}' != '0') {
        if (path == 'api/usr/login') {
          throw NativeUnavailable(
            'native_login_unavailable',
            '',
            response.statusCode,
          );
        }
        throw const NativeCompatibilityException(
          'native_business_response_unavailable',
        );
      }
      if (response.statusCode != 200 ||
          code != '200' ||
          result is! Map<String, dynamic> ||
          '${result['resCd']}' != '0') {
        throw NativeUnavailable('native_unavailable', '', response.statusCode);
      }
      return (body: result, cookie: response.headers['set-cookie']);
    }
  }

  /// 공식 `JwtManager.isUsable`: 만료 30초 전까지 사용.
  static bool _usable(OfficialSession? s) =>
      s != null &&
      s.token.isNotEmpty &&
      s.expiresAt != null &&
      s.expiresAt! >
          _now().add(const Duration(seconds: 30)).millisecondsSinceEpoch;

  static Future<OfficialSession> _session(
    OfficialCredentialScope scope, {
    bool refresh = false,
    bool requireMemberPhone = false,
    bool Function()? stop,
  }) async {
    // 강제 재로그인(401)이어도 저장된 쿠키는 그대로 보내고 이어 쓴다 — 바꾸는 것은 토큰뿐이다.
    final old = await StandaloneAuthService.readNativeSession(scope);
    if (!refresh &&
        _usable(old) &&
        (!requireMemberPhone || old!.memberPhoneChecked)) {
      return old!;
    }
    final key =
        '${scope.username}\u0000${scope.epoch}\u0000${scope.generation}';
    if (_loginFuture != null && _loginScope == key) return _loginFuture!;
    _loginScope = key;
    late Future<OfficialSession> pending;
    pending =
        (() async {
          final response = await _post(
            'api/usr/login',
            SafepeopleClientIdentity.body('api/usr/login', {
              'cId': scope.username,
              'cPass': scope.password,
            }),
            scope,
            // 공식 앱은 로그인 때도 쿠키 저장소의 쿠키를 보낸다.
            session: old,
            stop: stop,
          );
          final token = response.body['accessToken'];
          if (token is! String || token.isEmpty) {
            throw const NativeUnavailable('native_login_unavailable');
          }
          var expiry = _now()
              .add(const Duration(minutes: 15))
              .millisecondsSinceEpoch;
          try {
            final payload = jsonDecode(
              utf8.decode(
                base64Url.decode(base64Url.normalize(token.split('.')[1])),
              ),
            );
            final exp = payload['exp'];
            if (exp is num && exp.isFinite) expiry = (exp * 1000).toInt();
          } catch (_) {}
          if (expiry <= _now().millisecondsSinceEpoch) {
            throw const NativeUnavailable('native_login_unavailable');
          }
          final merged = OfficialSession.mergeNativeCookies(
            old?.cookies ?? const {},
            old?.cookieExpiry ?? const {},
            OfficialSession.parseSetCookie(response.cookie),
          );
          final session = OfficialSession(
            token: token,
            username: scope.username,
            epoch: scope.epoch,
            expiresAt: expiry,
            allCookies: true,
            memberPhone: OfficialSession.phoneFromLogin(
              response.body,
              scope.username,
            ),
            memberPhoneChecked: true,
            cookies: merged.cookies,
            cookieExpiry: merged.expiry,
          );
          await StandaloneAuthService.saveNativeSession(scope, session);
          return session;
        })().whenComplete(() {
          if (identical(_loginFuture, pending)) _loginFuture = null;
        });
    _loginFuture = pending;
    return pending;
  }

  static Future<Map<String, dynamic>> _read(
    _NativeReadPurpose purpose,
    Map<String, dynamic> data,
    OfficialCredentialScope scope, {
    bool Function()? stop,
    void Function(String)? notice,
    bool stopOnRateLimit = false,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final session = await _session(
        scope,
        refresh: attempt == 1,
        requireMemberPhone: purpose.usesMemberPhone,
        stop: stop,
      );
      final path = purpose.path;
      // 재인증에서도 이번 시도의 세션으로 본문을 다시 만든다.
      // 번호를 알 수 없을 때: Android는 이전처럼 빈 값, iPhone은 값을 지어내지 않고 보내지 않는다.
      if (purpose.usesMemberPhone && session.memberPhone == null && isIosApp) {
        throw const OfficialMemberInfoException();
      }
      final requestData = {
        ...data,
        'cPhoneNumber': purpose.usesMemberPhone
            ? (session.memberPhone ?? '')
            : '',
      };
      try {
        final response = await _post(
          path,
          SafepeopleClientIdentity.body(
            path,
            requestData,
            accessToken: session.token,
          ),
          scope,
          session: session,
          stop: stop,
          notice: notice,
          stopOnRateLimit: stopOnRateLimit,
        );
        if (response.cookie != null) {
          await StandaloneAuthService.updateNativeCookies(
            scope,
            session,
            response.cookie!,
          );
        }
        return response.body;
      } on NativeUnavailable catch (e) {
        if (e.code != 'native_unauthorized') rethrow;
        if (attempt == 1) {
          throw OfficialSessionRejectedException(httpStatus: e.httpStatus);
        }
      }
    }
    throw const OfficialSessionRejectedException();
  }

  static Future<Map<String, dynamic>?> fetchDetail(
    String id, {
    required Future<Map<String, dynamic>?> Function() previous,
    bool Function()? stop,
    void Function(String)? notice,
  }) async {
    SafepeopleClientIdentity.requireSupported();
    if (enabledForTest == false) return null;
    final scope = await StandaloneAuthService.nativeCredentials();
    if (scope == null) return null;
    return _fetchScoped(
      id,
      scope,
      previous: previous,
      stop: stop,
      notice: notice,
    );
  }

  static bool isNativeFileUri(Uri uri) =>
      uri.scheme == 'https' &&
      uri.host == 'm.safetyreport.go.kr' &&
      uri.userInfo.isEmpty &&
      uri.port == 443 &&
      uri.path.startsWith('/fileDown/');

  /// 앱용 첨부를 앱용 세션 쿠키·UA로 연다(포털 토큰은 쓰지 않는다). 응답 본문은 스트림으로 돌려준다 —
  /// 사진 촬영 시각처럼 앞부분만 읽고 끊는 호출도 같은 관문(0.5초 간격)과 쿠키 갱신을 거친다.
  static Future<http.StreamedResponse> openAttachment(
    Uri uri,
    http.Client client, {
    Map<String, String> extraHeaders = const {},
  }) async {
    SafepeopleClientIdentity.requireSupported();
    requireProductionSource();
    if (!isNativeFileUri(uri)) throw ArgumentError('공식 앱 첨부 주소가 아닙니다.');
    final scope = await StandaloneAuthService.nativeCredentials();
    if (scope == null) throw const TokenExpiredException();
    for (var attempt = 0; attempt < 2; attempt++) {
      final session = await _session(scope, refresh: attempt == 1);
      final response = await _gate(() async {
        try {
          final request = http.Request('GET', uri)
            ..followRedirects = false
            ..headers.addAll(extraHeaders)
            ..headers.addAll(
              SafepeopleClientIdentity.fileHeaders(session.cookieHeader),
            );
          return await client
              .send(request)
              .timeout(const Duration(seconds: 20));
        } on SocketException {
          throw const OfficialNetworkException();
        } on TimeoutException {
          if (isIosApp) {
            await awaitOfficialIosCleanup(
              () => closeOfficialClient(client, timeout: true),
              primary: const OfficialIosTransportException('timeout'),
            );
            throw const OfficialIosTransportException('timeout');
          }
          throw const OfficialNetworkException();
        } on http.ClientException {
          throw const OfficialNetworkException();
        }
      }, scope: scope);
      await StandaloneAuthService.checkNativeScope(scope);
      final setCookie = response.headers['set-cookie'];
      if (setCookie != null) {
        await StandaloneAuthService.updateNativeCookies(
          scope,
          session,
          setCookie,
        );
      }
      if (isIosApp && [401, 403, 429].contains(response.statusCode)) {
        await response.stream.listen(null).cancel();
      }
      if (response.statusCode == 429) {
        _nextAt = _now().add(_retryDelay(response, 10));
        throw OfficialRateLimitedException(httpStatus: response.statusCode);
      }
      if (response.statusCode == 401 && attempt == 0) continue;
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw OfficialSessionRejectedException(httpStatus: response.statusCode);
      }
      return response;
    }
    throw const OfficialSessionRejectedException();
  }

  /// 관문 없이 한 번 여는 첨부(다른 앱으로 열기 등)에 붙일 헤더. 앱용 주소는 저장된 앱용 세션 쿠키·UA,
  /// 포털 주소는 포털 세션 쿠키. 안전신문고가 아닌 주소(다음·카카오 지도 등)는 null — 쿠키를 보내지 않는다.
  static Future<Map<String, String>?> officialFileHeaders(Uri uri) async {
    // Outside catch: support waiting must stop the caller, never become null headers.
    SafepeopleClientIdentity.requireSupportedUri(uri);
    try {
      if (isNativeFileUri(uri)) {
        final scope = await StandaloneAuthService.nativeCredentials();
        if (isIosApp && scope == null) throw const TokenExpiredException();
        final session = scope == null
            ? null
            : isIosApp
            ? await _session(scope)
            : await StandaloneAuthService.readNativeSession(scope);
        return SafepeopleClientIdentity.fileHeaders(
          session?.cookieHeader ?? '',
        );
      }
      if (uri.scheme == 'https' && uri.host == 'www.safetyreport.go.kr') {
        final cookie = isIosApp
            ? (await StandaloneAuthService.ensureValidSession()).cookieHeader
            : await StandaloneAuthService.portalCookieHeader();
        return isIosApp
            ? {
                'User-Agent': SafepeopleClientIdentity.portalUserAgent,
                if (cookie.isNotEmpty) 'Cookie': cookie,
              }
            : (cookie.isEmpty ? null : {'Cookie': cookie});
      }
    } on OfficialMemberInfoException {
      rethrow;
    } catch (_) {
      if (isIosApp) rethrow;
    }
    return null;
  }

  /// Native file links use the native cookie session, never the portal token.
  static Future<http.Response> fetchAttachment(Uri uri) async {
    final client =
        httpClientFactoryForTest?.call() ??
        (isIosApp
            ? OfficialIosClient(limit: 0x7fffffffffffffff)
            : http.Client());
    Object? primary;
    try {
      final streamed = await openAttachment(uri, client);
      return await http.Response.fromStream(
        streamed,
      ).timeout(const Duration(seconds: 20));
    } on TimeoutException {
      if (isIosApp) {
        primary = const OfficialIosTransportException('timeout');
        await awaitOfficialIosCleanup(
          () => closeOfficialClient(client, timeout: true),
          primary: primary,
        );
        throw const OfficialIosTransportException('timeout');
      }
      throw const OfficialNetworkException();
    } on http.ClientException {
      throw const OfficialNetworkException();
    } catch (error) {
      primary = error;
      rethrow;
    } finally {
      await awaitOfficialIosCleanup(
        () => closeOfficialClient(client),
        primary: primary,
      );
    }
  }

  static String _normalizeAgencyName(String name) =>
      name.trim().replaceAll(RegExp(r'\s+'), ' ');

  /// 기관 전체명 → 기관코드. 공식 앱 기관 선택 팝업의 `api/sys/insttSub3`을 말단 기관명으로 끝까지 검색해
  /// 전체명(`fullNm`)이 정확히 하나 일치할 때만 그 코드(`cd`)를 쓴다(2026-10-24 사용자 결정). 못 찾으면 null(포털 보강).
  static Future<String?> _agencyCode(
    String name,
    OfficialCredentialScope scope, {
    bool Function()? stop,
    void Function(String)? notice,
  }) async {
    final full = _normalizeAgencyName(name);
    if (full.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    Map<String, dynamic> cache = {};
    try {
      final raw = prefs.getString(AppPrefsKeys.nativeAgencyCodeCache);
      if (raw != null) cache = (jsonDecode(raw) as Map).cast<String, dynamic>();
    } catch (_) {}
    final hit = cache[full];
    if (hit is Map) {
      final at = hit['at'];
      final code = hit['code'];
      final age = at is int
          ? _now().difference(DateTime.fromMillisecondsSinceEpoch(at))
          : null;
      if (age != null) {
        if (code is String && code.isNotEmpty && age < _agencyCacheHit) {
          return code;
        }
        if (code == null && age < _agencyCacheMiss) return null;
      }
    }
    final leaf = full.split(' ').last;
    final matches = <String>{};
    var complete = false;
    for (var page = 0; page < _agencySearchMaxPages; page++) {
      // 쪽마다 저장된 세션을 다시 읽어 앞 응답이 바꾼 쿠키를 이어 쓴다.
      final session = await _session(scope, stop: stop);
      final Map<String, dynamic> body;
      try {
        final response = await _post(
          'api/sys/insttSub3',
          SafepeopleClientIdentity.body('api/sys/insttSub3', {
            'rNum': page * 10 + 1,
            'rCnt': 10,
            'pcd1': '',
            'pcd2': '',
            'pcd3': '',
            'srchK': leaf,
          }),
          scope,
          session: session,
          stop: stop,
          notice: notice,
        );
        if (response.cookie != null) {
          await StandaloneAuthService.updateNativeCookies(
            scope,
            session,
            response.cookie!,
          );
        }
        body = response.body;
      } on NativeCompatibilityException {
        // 첫 쪽의 업무 오류(resCd 1)는 '검색 결과 없음'이다(실측). 둘째 쪽부터의 오류는 끝까지 읽지 못한 것이므로
        // 앞에서 찾은 후보를 확정하지 않고 캐시도 남기지 않는다 → 이번 신고는 포털 보강.
        if (page == 0) {
          complete = true;
          break;
        }
        return null;
      }
      final list = body['subList'];
      if (list is! List) return null; // 형식을 모르면 확정하지 않는다.
      final rows = list;
      for (final row in rows) {
        if (row is Map &&
            _normalizeAgencyName('${row['fullNm'] ?? ''}') == full) {
          final cd = '${row['cd'] ?? ''}'.trim();
          if (cd.isNotEmpty) matches.add(cd);
        }
      }
      if ('${body['rowEnd']}' == '1' || rows.length < 10) {
        complete = true;
        break;
      }
    }
    // 끝까지 보지 못했으면 유일성을 장담할 수 없다.
    final code = complete && matches.length == 1 ? matches.single : null;
    cache[full] = {'code': code, 'at': _now().millisecondsSinceEpoch};
    try {
      await prefs.setString(
        AppPrefsKeys.nativeAgencyCodeCache,
        jsonEncode(cache),
      );
    } catch (_) {}
    return code;
  }

  static const _learnedConflict = 'conflict';

  /// 신고 한 건을 읽는 경로. 이 경로의 404 는 그 신고만의 문제다.
  static const _reportPaths = {
    'api/singo/mySingoDetail',
    'api/singo/selectVhclSafeReport',
    'api/singo/selectMySafeReportSplmnt',
  };

  static Map<String, String> _readLearnedCodes(SharedPreferences prefs) {
    try {
      final raw = prefs.getString(AppPrefsKeys.nativeAgencyLearnedCodes);
      if (raw == null) return {};
      return (jsonDecode(raw) as Map).map((k, v) => MapEntry('$k', '$v'));
    } catch (_) {
      return {};
    }
  }

  /// 이름 검색으로 기관코드를 못 찾아 포털로 받은 신고의 답변에서 '기관 전체명 → 기관코드'를 배운다(2026-10-25 사용자 결정).
  /// 옛 기관명의 신고가 여러 건이어도 포털은 처음 한 번만 간다. 같은 이름에 다른 코드가 한 번이라도 보이면
  /// 그 이름은 더 쓰지 않는다(그 이름의 신고는 다시 포털로 보강).
  static Future<void> learnAgencyCodesFromPortal(
    Map<String, dynamic> envelope,
  ) async {
    final result = envelope['result'];
    final answers = (result is Map ? result : envelope)['answers'];
    if (answers is! List) return;
    final prefs = await SharedPreferences.getInstance();
    final learned = _readLearnedCodes(prefs);
    var changed = false;
    for (final answer in answers) {
      if (answer is! Map) continue;
      final name = _normalizeAgencyName('${answer['C_MANAGE_ORG_NAME'] ?? ''}');
      final code = '${answer['C_MANAGE_ORG'] ?? ''}'.trim();
      if (name.isEmpty || code.isEmpty || code == 'null') continue;
      final old = learned[name];
      final next = old == null || old == code ? code : _learnedConflict;
      if (next != old) {
        learned[name] = next;
        changed = true;
      }
    }
    if (!changed) return;
    try {
      await prefs.setString(
        AppPrefsKeys.nativeAgencyLearnedCodes,
        jsonEncode(learned),
      );
    } catch (_) {}
  }

  static Future<Map<String, dynamic>> _fetchScoped(
    String id,
    OfficialCredentialScope scope, {
    required Future<Map<String, dynamic>?> Function() previous,
    bool Function()? stop,
    void Function(String)? notice,
  }) async {
    final detail = await _read(
      _NativeReadPurpose.memberDetail,
      {'cNo': id, 'sttemntNo': '', 'cPhoneNumber': ''},
      scope,
      stop: stop,
      notice: notice,
    );
    final evidence = await previous();
    await StandaloneAuthService.checkNativeScope(scope);
    final searched = <String, String>{}, learnedHits = <String, String>{};
    final learned = _readLearnedCodes(await SharedPreferences.getInstance());
    for (final name in nativeAgencyNamesToSearch(
      detail,
      nativeEvidenceForReport(id, evidence),
    )) {
      final hit = learned[_normalizeAgencyName(name)];
      if (hit != null && hit != _learnedConflict) {
        learnedHits[name] = hit;
        continue;
      }
      final code = await _agencyCode(name, scope, stop: stop, notice: notice);
      if (code == null) {
        throw const NativeCompatibilityException(
          'native_agency_code_unverified',
        );
      }
      searched[name] = code;
    }
    final vehicle = await _read(
      _NativeReadPurpose.vehicle,
      {'cNo': id, 'cPhoneNumber': ''},
      scope,
      stop: stop,
      notice: notice,
    );
    Map<String, dynamic>? supplement;
    final history = detail['splmntList'];
    if (history is List && history.isNotEmpty) {
      final response = await _read(
        _NativeReadPurpose.supplement,
        {'cNo': id, 'cPhoneNumber': ''},
        scope,
        stop: stop,
        notice: notice,
      );
      supplement = response['splmntData'] is Map<String, dynamic>
          ? response['splmntData'] as Map<String, dynamic>
          : null;
    }
    final data = vehicle['vhclData'];
    if (data is! Map<String, dynamic>) {
      throw const NativeCompatibilityException('native_missing_report');
    }
    final envelope = normalizeNativeDetail(
      reportId: id,
      detail: detail,
      vehicle: data,
      supplement: supplement,
      previous: evidence,
      searchedCodes: searched,
      learnedCodes: learnedHits,
    );
    _checkStop(stop);
    await StandaloneAuthService.checkNativeScope(scope);
    return envelope;
  }
}

/// 신고 상세 시트 하나의 영상 자격. 응답 원문은 보관하지 않고 파일별 토큰만
/// 메모리에 남긴다. 실패도 공유하며 명시적인 재시도에서만 다시 조회한다.
class SafepeopleVideoSession {
  SafepeopleVideoSession(this.reportId);
  final String reportId;
  Future<OfficialCredentialScope?>? _credentials;
  Future<NativeVideoTokens>? _pending;
  bool _loading = false;
  bool _disposed = false;

  Future<Uri> resolve(Uri uri, {bool refresh = false}) async {
    if (!SafepeopleApiService.isNativeFileUri(uri) ||
        !NativeVideoTokens.isVideo(uri)) {
      return uri;
    }
    if (_disposed) throw const NativeUnavailable('native_video_closed');
    final scope = await (_credentials ??=
        StandaloneAuthService.nativeCredentials());
    if (scope == null) {
      _credentials = null;
      throw const TokenExpiredException();
    }
    await StandaloneAuthService.checkNativeScope(scope);
    if (_disposed) throw const NativeUnavailable('native_video_closed');
    if (refresh && !_loading) _pending = null;
    final pending = _pending ??= _load(scope);
    final tokens = await pending;
    await StandaloneAuthService.checkNativeScope(scope);
    if (_disposed) throw const NativeUnavailable('native_video_closed');
    return tokens.resolve(uri);
  }

  Future<NativeVideoTokens> _load(OfficialCredentialScope scope) async {
    _loading = true;
    try {
      final detail = await SafepeopleApiService._read(
        _NativeReadPurpose.videoToken,
        {'cNo': reportId, 'sttemntNo': '', 'cPhoneNumber': ''},
        scope,
        stop: () => _disposed,
        // 시트에서 긴 자동 재시도를 하지 않는다. 관문의 Retry-After는 유지된다.
        stopOnRateLimit: true,
      );
      if (_disposed) throw const NativeUnavailable('native_video_closed');
      return NativeVideoTokens.fromDetail(reportId, detail);
    } finally {
      _loading = false;
    }
  }

  void dispose() {
    _disposed = true;
    _pending = null;
    _credentials = null;
  }
}
