import 'official_ios_failure.dart';
import 'app_platform_capabilities.dart';
import '../community/notify/user_action_notifier.dart';
import 'server_error_message.dart';
import 'app_storage_scope.dart';
import 'official_session.dart';
import 'official_portal_auth_transport.dart';
import 'safepeople_client_identity.dart';
import 'official_ios_transport.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:math';

import 'package:flutter/foundation.dart'
    show ValueNotifier, debugPrint, visibleForTesting;
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:pointycastle/export.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'app_prefs_keys.dart';
import 'review_prompt_service.dart';
import 'network_retry_config.dart';

/// 자동 재로그인으로 해결할 수 없는 인증 실패 — 사용자가 설정 > 재로그인을 해야 한다.
/// (저장된 로그인 정보 없음, 안전신문고가 아이디/비밀번호를 거부)
class TokenExpiredException implements Exception, UserFacingError {
  final String message;
  @override
  final int? httpStatus;
  @override
  String get userMessage => message;
  const TokenExpiredException([
    this.message = '로그인이 만료됐어요. 설정 > 재로그인에서 다시 로그인해 주세요.',
    this.httpStatus,
  ]);
  @override
  String toString() => httpStatusMessage(message, httpStatus);
}

/// 안전신문고 로그인 서버에 잠시 닿지 못함(네트워크 끊김·점검·5xx·비정상 응답).
/// 재로그인 안내 대상이 아니다 — 잠시 후 다시 시도하면 된다.
class AuthTemporarilyUnavailableException
    implements Exception, UserFacingError {
  final String message;
  @override
  final int? httpStatus;
  @override
  String get userMessage => message;
  const AuthTemporarilyUnavailableException(this.message, {this.httpStatus});
  @override
  String toString() => httpStatusMessage(message, httpStatus);
}

/// 안전신문고가 로그인을 거부함(HTTP 400/401: 아이디·비밀번호 불일치, 계정 잠김 등).
class LoginRejectedException implements Exception, UserFacingError {
  final String message;
  @override
  final int? httpStatus;
  @override
  String get userMessage => message;
  const LoginRejectedException(this.message, {this.httpStatus});
  @override
  String toString() => httpStatusMessage(message, httpStatus);
}

/// 새 로그인으로도 공식 API가 인증을 거절했다. 비밀번호 오류로 단정하지 않는다.
class OfficialSessionRejectedException
    extends AuthTemporarilyUnavailableException {
  const OfficialSessionRejectedException({super.httpStatus})
    : super('안전신문고에 다시 로그인했지만 접속이 거부됐어요. 잠시 후 다시 시도해 주세요.');
  String get code => 'official_session_rejected';
}

/// 안전신문고가 요청 속도 제한(429 `request_limited`)으로 기다린 뒤에도 계속 거절한다. 몇 분 뒤 다시 시도하면 된다.
class OfficialRateLimitedException extends AuthTemporarilyUnavailableException {
  const OfficialRateLimitedException({super.httpStatus})
    : super('안전신문고가 요청이 많다며 잠시 막았어요. 몇 분 뒤 다시 시도해 주세요.');
}

/// 공식 API 요청이 네트워크 재시도를 모두 실패했다. 1회 전송은 이 타입으로 일시 오류(network)를 판정한다.
class OfficialNetworkException extends AuthTemporarilyUnavailableException {
  const OfficialNetworkException({super.httpStatus})
    : super('안전신문고에 연결하지 못했어요. 잠시 후 다시 시도해 주세요.');
}

enum ReloginOutcome { success, noCredentials, rejected, transient }

/// Short-lived scope. Never serialize/log: it holds the secure-storage password.
class OfficialCredentialScope {
  const OfficialCredentialScope(
    this.username,
    this.password,
    this.epoch,
    this.generation,
  );
  final String username;
  final String password;
  final String epoch;
  final int generation;
}

class ReloginResult {
  final ReloginOutcome outcome;
  final String? token;
  final String _message;
  final int? httpStatus;
  String get message => httpStatusMessage(_message, httpStatus);

  const ReloginResult(
    this.outcome, {
    this.token,
    String message = '',
    this.httpStatus,
  }) : _message = message;

  bool get needsManualLogin =>
      outcome == ReloginOutcome.noCredentials ||
      outcome == ReloginOutcome.rejected;
}

/// 설정·대시보드에 보여 줄 마지막 자동 로그인 결과.
class ReloginStatus {
  final DateTime at;
  final ReloginOutcome outcome;
  final String message;

  const ReloginStatus(this.at, this.outcome, this.message);

  bool get needsManualLogin =>
      outcome == ReloginOutcome.noCredentials ||
      outcome == ReloginOutcome.rejected;
}

typedef _StoredCredentialScope = ({
  String username,
  String revision,
  String epoch,
});

class StandaloneAuthService {
  static const _base = 'https://www.safetyreport.go.kr';

  // SharedPreferences 키 — `AppPrefsKeys` alias (Kotlin 호환 이름)
  static const _tokenKey = AppPrefsKeys.standaloneToken;
  static const _expiresAtKey = AppPrefsKeys.standaloneTokenExpiresAt;
  static const _tokenUsernameKey = AppPrefsKeys.standaloneTokenUsername;

  // FlutterSecureStorage 키 (비밀번호 암호화 저장)
  static const _securePasswordKey = AppPrefsKeys.standalonePassword;
  static const _secureStorage = FlutterSecureStorage(
    aOptions: appSecureStorageOptions,
    iOptions: appIosSecureStorageOptions,
  );
  static Timer? _keepAliveTimer;
  static const sessionStorageKey = 'official_session_v1';
  static const nativeSessionStorageKey = 'official_app_session_v1';
  static const _credentialRevisionKey = 'official_credential_revision_v1';
  static const _sameAccountSaveKey = 'community_same_official_save_v1';
  static const _rejectedScopeKey = 'official_rejected_scope_v1';
  static const _manualFailureKey = 'official_manual_login_failure_v1';
  static const _sessionEpochKey = AppPrefsKeys.officialSessionEpoch;
  @visibleForTesting
  static HttpClient Function()? httpClientFactoryForTest;
  static OfficialPortalAuthTransport _newClient() {
    if (isIosApp) {
      SafepeopleClientIdentity.requireSupported();
      return IosOfficialPortalAuthTransport();
    }
    return IoOfficialPortalAuthTransport(
      (httpClientFactoryForTest?.call() ?? HttpClient())
        ..connectionTimeout = const Duration(seconds: 15),
    );
  }

  // 서버가 Referer·X-Requested-With·User-Agent 없으면 연결을 차단함 (errno 104)
  static Map<String, String> get _commonHeaders => {
    ..._androidCommonHeaders,
    if (isIosApp) 'User-Agent': SafepeopleClientIdentity.portalUserAgent,
  };
  static const _androidCommonHeaders = {
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
    'Referer': 'https://www.safetyreport.go.kr/',
    'X-Requested-With': 'XMLHttpRequest',
    'Accept': 'application/json, text/plain, */*',
    'Accept-Language': 'ko-KR,ko;q=0.9,en-US;q=0.8,en;q=0.7',
    'Origin': 'https://www.safetyreport.go.kr',
  };

  // ── 로그인 (dart:io HttpClient + 명시적 JSESSIONID 전달) ──────────────

  /// RSA 공개키 조회 → 비밀번호 암호화(hex) → OAuth2 토큰 발급
  /// [saveCredentials] true이면 재로그인용 비밀번호를 secure storage에 저장
  static int _credentialGeneration = 0;
  static int get operationGeneration => _credentialGeneration;
  static int get credentialGeneration => _credentialGeneration;
  static final _activeClients = <OfficialPortalAuthTransport>{};
  static Future<void>? _credentialWrites;
  static Future<T> _writeCredentials<T>(Future<T> Function() body) {
    final previous = _credentialWrites;
    final result = previous == null
        ? Future<T>.sync(body)
        : previous.then((_) => body());
    late final Future<void> tail;
    void idle() {
      if (identical(_credentialWrites, tail)) _credentialWrites = null;
    }

    tail = result.then<void>(
      (_) => idle(),
      onError: (Object _, StackTrace _) => idle(),
    );
    _credentialWrites = tail;
    return result;
  }

  static void _checkGeneration(int? generation) {
    if (generation != null && generation != _credentialGeneration) {
      throw const AuthTemporarilyUnavailableException(
        '로그인하는 사이 계정이나 설정이 바뀌어 멈췄어요. 다시 시도해 주세요.',
      );
    }
  }

  static Future<void> _iosDrain = Future<void>.value();
  static void invalidateOperations() {
    if (isIosApp) {
      _iosDrain = OfficialIosTransport.cancelAll();
      // 다음 로그인·범위 확인이 이 Future를 기다리며 오류를 그대로 받는다. 기다리는 쪽이 아직
      // 없을 때 처리되지 않은 오류가 되지 않게 관찰만 해 둔다(오류를 지우지 않는다).
      unawaited(_iosDrain.then<void>((_) {}, onError: (Object _) {}));
    }
    _credentialGeneration++;
    _reloginInFlight = null;
    for (final client in _activeClients.toList()) {
      client.close(force: true);
    }
    _activeClients.clear();
  }

  static String? _manualCredentialRevision;

  /// Secure credential revision from the completed manual login.
  static Future<String?> manualSaveRevision({
    required bool fromThisProcess,
  }) async {
    final revision = await _readAuthMetadata(_credentialRevisionKey);
    return !fromThisProcess || revision == _manualCredentialRevision
        ? revision
        : null;
  }

  static Future<String?> readSameAccountSaveReceipt() =>
      _secureStorage.read(key: _sameAccountSaveKey);

  static Future<void> writeSameAccountSaveReceipt(String receipt) =>
      _secureStorage.write(key: _sameAccountSaveKey, value: receipt);

  static Future<String> login(
    String username,
    String password, {
    bool saveCredentials = true,
  }) async {
    requireProductionSource();
    if (saveCredentials) {
      _manualCredentialRevision = null;
      invalidateOperations();
    }
    final generation = _credentialGeneration;
    try {
      return await _login(username, password, saveCredentials, generation);
    } catch (error) {
      if (saveCredentials && generation == _credentialGeneration) {
        await _writeCredentials(() async {
          if (generation != _credentialGeneration) return;
          const fallback = '잠시 후 다시 시도해 주세요.';
          final message = error is UserFacingError
              ? officialFailureMessage(error, fallback: fallback)
              : fallback;
          manualLoginFailure.value = message;
          await _writeAuthMetadata(_manualFailureKey, message);
        });
      }
      rethrow;
    }
  }

  static Future<String> _login(
    String username,
    String password,
    bool saveCredentials,
    int generation,
  ) async {
    void checkCurrent() {
      if (isIosApp) SafepeopleClientIdentity.requireSupported();
      if (generation != _credentialGeneration) {
        throw const AuthTemporarilyUnavailableException(
          '로그인하는 사이 계정이나 설정이 바뀌어 멈췄어요. 다시 시도해 주세요.',
        );
      }
    }

    final sessionPrefs = await SharedPreferences.getInstance();
    await sessionPrefs.reload();
    final sessionEpoch = sessionPrefs.getString(_sessionEpochKey) ?? '';
    if (isIosApp) await _iosDrain;
    var client = _newClient();
    _activeClients.add(client);
    Object? primary;

    try {
      // ── Step 1: RSA 키 조회 (최대 3회 재시도) ──
      late OfficialPortalAuthResponse keyRes;
      late String keyBody;
      for (var attempt = 1; attempt <= mobileMaxRetryAttempts; attempt++) {
        checkCurrent();
        final owned = client;
        final deadline = Timer(
          const Duration(seconds: 30),
          () => owned.close(force: true, timeout: true),
        );
        try {
          keyRes = await client.get(
            Uri.parse('$_base/api/v1/common/rsa/getPublicKey'),
            _commonHeaders,
          );
          keyBody = keyRes.body;
          break;
        } catch (e) {
          checkCurrent();
          if (isOfficialIosFailure(e)) rethrow;
          await client.closeAndWait();
          _activeClients.remove(client);
          client = _newClient();
          _activeClients.add(client);
          if (attempt == mobileMaxRetryAttempts) {
            throw AuthTemporarilyUnavailableException(
              '안전신문고에 연결하지 못했어요. 네트워크를 확인하고 잠시 후 다시 시도해 주세요.',
            );
          }
          await Future.delayed(Duration(seconds: attempt));
        } finally {
          deadline.cancel();
        }
      }

      if (keyRes.statusCode != 200) {
        throw AuthTemporarilyUnavailableException(
          '안전신문고 로그인 서버가 오류를 돌려줬어요. 점검 중일 수 있으니 잠시 후 다시 시도해 주세요.',
          httpStatus: keyRes.statusCode,
        );
      }

      // JSESSIONID 쿠키 추출 — 서버가 RSA 키를 세션에 바인딩하므로 토큰 요청에 필수
      // dart:io HttpClient의 자동 쿠키 관리가 Flutter Android에서 불안정하므로 수동 처리
      var cookies = OfficialSession.mergeCookies({}, keyRes.cookies);
      var cookieExpiry = OfficialSession.mergeExpiry(
        const {},
        keyRes.cookies,
        cookies,
      );

      // 점검 중에는 JSON 대신 HTML 안내 페이지가 200 으로 올 수 있다.
      final String modulusHex;
      final String exponentHex;
      try {
        final keyData = jsonDecode(keyBody) as Map<String, dynamic>;
        modulusHex = keyData['RSAModulus'] as String;
        exponentHex = keyData['RSAExponent'] as String;
      } catch (_) {
        throw const AuthTemporarilyUnavailableException(
          '안전신문고 로그인 서버가 이상한 응답을 보냈어요. 점검 중일 수 있으니 잠시 후 다시 시도해 주세요.',
        );
      }

      // ── Step 2: 비밀번호 RSA 암호화 ──
      final encryptedPw = _rsaEncryptHex(modulusHex, exponentHex, password);

      // ── Step 3: OAuth2 토큰 발급 (네트워크 일시 오류 시 최대 3회 재시도) ──
      final body = Uri(
        queryParameters: {
          'client_id': 'web',
          'grant_type': 'password',
          'loginType': '1',
          'username': username,
          'password': encryptedPw,
        },
      ).query;

      late OfficialPortalAuthResponse tokenRes;
      late String tokenBody;
      var tokenSuccess = false;
      for (var attempt = 1; attempt <= mobileMaxRetryAttempts; attempt++) {
        checkCurrent();
        final owned = client;
        final deadline = Timer(
          const Duration(seconds: 30),
          () => owned.close(force: true, timeout: true),
        );
        try {
          tokenRes = await client.post(
            Uri.parse('$_base/oauth/token'),
            _commonHeaders,
            body,
            cookies.entries.map((entry) => Cookie(entry.key, entry.value)),
          );
          tokenBody = tokenRes.body;
          tokenSuccess = true;
          break;
        } catch (e) {
          checkCurrent();
          if (isOfficialIosFailure(e)) rethrow;
          await client.closeAndWait();
          _activeClients.remove(client);
          client = _newClient();
          _activeClients.add(client);
          // errno 104 (connection reset), 110 (timeout) 등 일시 오류는 조용히 재시도.
          // 4xx/5xx 응답은 close() 가 throw 하지 않으므로 위 분기에서 처리됨.
          if (attempt < mobileMaxRetryAttempts) {
            await Future.delayed(Duration(seconds: attempt));
          }
        } finally {
          deadline.cancel();
        }
      }
      if (!tokenSuccess) {
        throw AuthTemporarilyUnavailableException(
          '네트워크 오류로 안전신문고 로그인에 실패했어요. 잠시 후 다시 시도해 주세요.',
        );
      }

      cookies = OfficialSession.mergeCookies(cookies, tokenRes.cookies);
      cookieExpiry = OfficialSession.mergeExpiry(
        cookieExpiry,
        tokenRes.cookies,
        cookies,
      );
      if (tokenRes.statusCode == 401 || tokenRes.statusCode == 400) {
        // 서버가 반환하는 에러 메시지가 있으면 포함
        String detail = '아이디 또는 비밀번호가 맞지 않아요.';
        try {
          final errJson = jsonDecode(tokenBody) as Map<String, dynamic>;
          final desc = errJson['error_description'] as String?;
          if (desc != null && desc.isNotEmpty) detail = desc;
        } catch (_) {}
        // RSA 복호화 실패는 세션(JSESSIONID) 문제라 비밀번호 탓이 아니다 — 다시 시도하면 된다.
        if (detail.contains('RSA')) {
          throw AuthTemporarilyUnavailableException(
            '안전신문고 로그인을 확인하지 못했어요. 잠시 후 다시 시도해 주세요.',
            httpStatus: tokenRes.statusCode,
          );
        }
        // 한글 사유는 SMS 같은 약어가 섞여 있어도 그대로 보인다.
        throw LoginRejectedException(
          officialLoginRejectionMessage(detail),
          httpStatus: tokenRes.statusCode,
        );
      }
      if (tokenRes.statusCode != 200) {
        throw AuthTemporarilyUnavailableException(
          '안전신문고 로그인 서버가 오류를 돌려줬어요. 점검 중일 수 있으니 잠시 후 다시 시도해 주세요.',
          httpStatus: tokenRes.statusCode,
        );
      }

      final ({String? token, int expiresAt}) issued;
      try {
        issued = _issuedToken(tokenBody, cookies);
      } catch (_) {
        throw const AuthTemporarilyUnavailableException(
          '안전신문고 로그인 응답을 읽지 못했어요. 잠시 후 다시 시도해 주세요.',
        );
      }
      final token = issued.token;
      if (token == null) {
        throw const AuthTemporarilyUnavailableException(
          '안전신문고 로그인 응답이 비어 있어요. 잠시 후 다시 시도해 주세요.',
        );
      }

      if (cookies['JSESSIONID']?.isNotEmpty != true) {
        throw const AuthTemporarilyUnavailableException(
          '안전신문고 로그인을 확인하지 못했어요. 잠시 후 다시 시도해 주세요.',
        );
      }

      // 토큰 + 만료 시간 저장
      checkCurrent();
      await saveToken(
        token,
        expiresAt: issued.expiresAt,
        generation: generation,
        username: username,
        // 자동 재로그인(백그라운드 isolate 포함)은 저장 직전에도 설정 아이디가 그대로일 때만 저장한다.
        // 사용자가 직접 로그인하는 경우(saveCredentials)는 아이디 저장이 뒤따른다.
        requireCurrentUsername: !saveCredentials,
        cookies: cookies,
        cookieExpiry: cookieExpiry,
        expectedEpoch: sessionEpoch,
      );
      checkCurrent();

      // 재로그인용 비밀번호 저장 (secure storage)
      if (saveCredentials) {
        final revision =
            '${DateTime.now().microsecondsSinceEpoch}:${Random.secure().nextInt(1 << 32)}';
        await _writeCredentials(() async {
          checkCurrent();
          await _secureStorage.write(key: _securePasswordKey, value: password);
          checkCurrent();
          await _secureStorage.delete(key: nativeSessionStorageKey);
          checkCurrent();
          await _secureStorage.write(
            key: _credentialRevisionKey,
            value: revision,
          );
        });
        // 사용자가 직접 로그인에 성공하면 이전 실패 기록·경고는 해소된 것이다.
        await _recordResult(
          const ReloginResult(ReloginOutcome.success),
          generation: generation,
          manual: true,
        );
        checkCurrent();
        _manualCredentialRevision = revision;
      }

      return token;
    } on LoginRejectedException catch (error) {
      primary = error;
      rethrow;
    } on AuthTemporarilyUnavailableException catch (error) {
      primary = error;
      rethrow;
    } catch (e) {
      primary = e;
      // 아이폰의 공식 연결 실패(전송 오류·지원 대기)는 종류와 정해진 안내를 잃지 않게 그대로 올린다.
      if (isOfficialIosFailure(e)) rethrow;
      throw const AuthTemporarilyUnavailableException(
        '안전신문고 로그인을 확인하지 못했어요. 잠시 후 다시 시도해 주세요.',
      );
    } finally {
      _activeClients.remove(client);
      await awaitOfficialIosCleanup(
        () => client.closeAndWait(),
        primary: primary,
      );
    }
  }

  /// `/oauth/token` 응답(로그인·갱신 공통)에서 토큰과 만료 시각을 꺼낸다. 본문이 JSON 이 아니면 던진다.
  ///
  /// 본문에 토큰이 없으면 포털의 HttpOnly 쿠키에서 읽는다. 새 쿠키 이름을 우선한다.
  /// 만료는 본문 `expires_in`(실측 599초, 예전 3599초) → 토큰 JWT `exp` → 600초 순이다.
  static ({String? token, int expiresAt}) _issuedToken(
    String body,
    Map<String, String> cookies,
  ) {
    final data = jsonDecode(body) as Map<String, dynamic>;
    var token = data['access_token'] as String?;
    if (token == null || token.isEmpty) {
      token = cookies[OfficialSession.accessCookie];
    }
    if (token == null || token.isEmpty) {
      token = cookies[OfficialSession.legacyAccessCookie];
    }
    if (token != null && token.isEmpty) token = null;
    // JWT exp 는 기기 시계와 비교하므로 시계가 빠르면 방금 받은 토큰도 만료로 보인다. 그때는 600초를 쓴다
    // (그렇지 않으면 요청마다 다시 로그인한다). 실제로 만료됐으면 401 재로그인이 맡는다.
    final jwtLeft = token == null ? null : _jwtExpiryInSeconds(token);
    final expiresIn =
        (data['expires_in'] as num?)?.toInt() ??
        (jwtLeft != null && jwtLeft > tokenExpiryBuffer.inSeconds
            ? jwtLeft
            : 600);
    return (
      token: token,
      expiresAt: DateTime.now()
          .add(Duration(seconds: expiresIn))
          .millisecondsSinceEpoch,
    );
  }

  /// 포털 리프레시 토큰 쿠키로 새 액세스 토큰을 받는다. 포털 웹 `LoginUtil.refreshAuthIfNeeded` 와 같은
  /// 요청이다(`client_id=web&grant_type=refresh_token`, 토큰은 쿠키로만 간다).
  ///
  /// 2026-10-30 실측: 리프레시 쿠키만 보내면 400 `session has expired` — 같은 세션의 쿠키(JSESSIONID 포함)를
  /// 함께 보내야 한다. 성공하면 액세스·리프레시 토큰과 JSESSIONID 가 모두 바뀌고 이전 리프레시 토큰은 다시 쓸 수 없다.
  /// 리프레시 쿠키는 30분짜리다. 성공하면 새 토큰, 쿠키가 없거나 만료됐거나 거부·오류면 null — 호출하는 쪽이
  /// 비밀번호 로그인으로 넘어간다. 실패 응답이 지우라고 보낸 쿠키는 저장하지 않는다(비밀번호 로그인이 새로 받는다).
  static Future<String?> _refreshWithCookie(
    String username,
    int generation,
  ) async {
    final OfficialSession? session;
    try {
      session = await storedSession();
    } catch (_) {
      return null;
    }
    if (session == null ||
        session.username != username ||
        !session.ready ||
        !(session.cookieLive(OfficialSession.refreshCookie) ||
            session.cookieLive(OfficialSession.legacyRefreshCookie))) {
      return null;
    }
    final client = _newClient();
    _activeClients.add(client);
    final deadline = Timer(
      const Duration(seconds: 30),
      () => client.close(force: true, timeout: true),
    );
    Object? primary;
    try {
      const body = 'client_id=web&grant_type=refresh_token';
      final res = await client.post(
        Uri.parse('$_base/oauth/token'),
        _commonHeaders,
        body,
        session.cookies.entries
            .where((entry) => session!.cookieLive(entry.key))
            .map((entry) => Cookie(entry.key, entry.value)),
      );
      final text = res.body;
      if (res.statusCode != 200) {
        debugPrint('[auth] portal_refresh_rejected status=${res.statusCode}');
        return null;
      }
      final cookies = OfficialSession.mergeCookies(
        session.cookies,
        res.cookies,
      );
      // 토큰은 이 응답에서만 읽는다. 병합한 쿠키에는 이전 액세스 토큰이 남아 있어, 새 토큰이 안 오면
      // 만료된 토큰을 새 만료 시각으로 다시 저장하게 된다.
      final issued = _issuedToken(
        text,
        OfficialSession.mergeCookies(const {}, res.cookies),
      );
      final token = issued.token;
      if (token == null || cookies['JSESSIONID']?.isNotEmpty != true) {
        return null;
      }
      if (isIosApp) SafepeopleClientIdentity.requireSupported();
      await saveToken(
        token,
        expiresAt: issued.expiresAt,
        generation: generation,
        username: username,
        requireCurrentUsername: true,
        cookies: cookies,
        cookieExpiry: OfficialSession.mergeExpiry(
          session.cookieExpiry,
          res.cookies,
          cookies,
        ),
        expectedEpoch: session.epoch,
      );
      return token;
    } catch (e) {
      primary = e;
      if (isOfficialIosFailure(e)) rethrow;
      debugPrint('[auth] portal_refresh_failed ${e.runtimeType}');
      return null;
    } finally {
      deadline.cancel();
      _activeClients.remove(client);
      await awaitOfficialIosCleanup(
        () => client.closeAndWait(),
        primary: primary,
      );
    }
  }

  // ── 토큰 저장/조회/삭제 ──────────────────────────────────────

  /// 토큰과 받은 아이디를 함께 저장한다. [requireCurrentUsername] 이면 다른 isolate 가 쓴 최신 설정을 다시 읽어
  /// 아이디가 [username] 과 같을 때만 저장한다 — 백그라운드 재로그인 중 계정을 바꾸면 이전 계정 토큰을 쓰지 않는다
  /// (기술일지 A2-01; 세대 번호는 isolate 마다 따로라 이것만으로는 막지 못했다).
  static Future<void> saveToken(
    String token, {
    int? expiresAt,
    int? generation,
    String? username,
    bool requireCurrentUsername = false,
    Map<String, String> cookies = const {},
    Map<String, int> cookieExpiry = const {},
    String? expectedEpoch,
  }) => _writeCredentials(() async {
    _checkGeneration(generation);
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (requireCurrentUsername &&
        (prefs.getString(AppPrefsKeys.appMode) == 'server' ||
            prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true)) {
      throw const AuthTemporarilyUnavailableException(
        '로그인하는 사이 계정이나 설정이 바뀌어 멈췄어요. 다시 시도해 주세요.',
      );
    }
    final epoch = prefs.getString(_sessionEpochKey) ?? '';
    if ((expectedEpoch != null && epoch != expectedEpoch) ||
        (requireCurrentUsername &&
            (username == null ||
                prefs.getString(AppPrefsKeys.standaloneUsername) !=
                    username))) {
      throw const AuthTemporarilyUnavailableException(
        '로그인하는 사이 계정이나 설정이 바뀌어 멈췄어요. 다시 시도해 주세요.',
      );
    }
    _checkGeneration(generation);
    final session = OfficialSession(
      token: token,
      username:
          username ?? prefs.getString(AppPrefsKeys.standaloneUsername) ?? '',
      epoch: epoch,
      expiresAt: expiresAt,
      cookies: cookies,
      cookieExpiry: cookieExpiry,
    );
    await _secureStorage.write(key: sessionStorageKey, value: session.encode());
    // 구버전의 평문 토큰은 새 세션 저장 성공 뒤에 제거한다.
    await prefs.remove(_tokenKey);
    await prefs.remove(_tokenUsernameKey);
    await prefs.remove(_expiresAtKey);
    _checkGeneration(generation);
  });

  /// The login result can precede the settings save with a different
  /// spelling of the same normalized ID. Keep the usual session reader exact.
  static Future<OfficialSession?> readReauthenticationSession(String account) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (prefs.getString(AppPrefsKeys.appMode) != 'standalone' ||
        prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true) {
      return null;
    }
    final session = OfficialSession.decode(
      await _secureStorage.read(key: sessionStorageKey),
    );
    if (session == null ||
        !session.ready ||
        !session.cookieLive('JSESSIONID') ||
        session.username.trim().toLowerCase() != account ||
        session.epoch != (prefs.getString(_sessionEpochKey) ?? '') ||
        (session.expiresAt != null &&
            session.expiresAt! <= DateTime.now().millisecondsSinceEpoch)) {
      return null;
    }
    return session;
  }

  static Future<OfficialSession?> storedSession() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (prefs.getString(AppPrefsKeys.appMode) == 'server' ||
        prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true) {
      return null;
    }
    final session = OfficialSession.decode(
      await _secureStorage.read(key: sessionStorageKey),
    );
    if (session == null ||
        session.username.isEmpty ||
        session.username != prefs.getString(AppPrefsKeys.standaloneUsername) ||
        session.epoch != (prefs.getString(_sessionEpochKey) ?? '')) {
      return null;
    }
    return session;
  }

  static Future<String?> getStoredToken() async =>
      (await storedSession())?.token;

  /// 응답을 받은 요청과 아직 같은 세션일 때만 쿠키 갱신을 반영한다.
  static Future<void> updateResponseCookies(
    OfficialSession sent,
    String? setCookie,
  ) async {
    if (setCookie == null) return;
    await _writeCredentials(() async {
      final current = await storedSession();
      if (current == null ||
          current.token != sent.token ||
          current.epoch != sent.epoch ||
          current.cookieHeader != sent.cookieHeader) {
        return;
      }
      final updates = OfficialSession.parseSetCookie(setCookie).toList();
      final cookies = OfficialSession.mergeCookies(current.cookies, updates);
      await _secureStorage.write(
        key: sessionStorageKey,
        value: OfficialSession(
          token: current.token,
          username: current.username,
          epoch: current.epoch,
          expiresAt: current.expiresAt,
          cookies: cookies,
          cookieExpiry: OfficialSession.mergeExpiry(
            current.cookieExpiry,
            updates,
            cookies,
          ),
        ).encode(),
      );
    });
  }

  static Future<OfficialSession> ensureValidSession({
    bool refresh = false,
  }) async {
    if (refresh) {
      tokenFromRelogin(await relogin());
    } else {
      await ensureValidToken();
    }
    final session = await storedSession();
    if (session == null || !session.ready) {
      throw const AuthTemporarilyUnavailableException(
        '안전신문고 로그인을 확인하지 못했어요. 잠시 후 다시 시도해 주세요.',
      );
    }
    return session;
  }

  static Future<String> getPhoneNumber() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(AppPrefsKeys.standalonePhoneNumber) ?? '';
  }

  static Future<OfficialCredentialScope?> nativeCredentials() async {
    final generation = _credentialGeneration;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (prefs.getString(AppPrefsKeys.appMode) == 'server' ||
        prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true) {
      return null;
    }
    final username = prefs.getString(AppPrefsKeys.standaloneUsername) ?? '';
    final epoch = prefs.getString(_sessionEpochKey) ?? '';
    String? password;
    try {
      password =
          await (passwordReaderOverride?.call() ??
              _secureStorage.read(key: _securePasswordKey));
    } catch (_) {
      // Android는 이전처럼 저장 정보 없음으로 본다. iOS는 읽기 실패를 없음으로 덮지 않는다.
      if (!isIosApp) return null;
      throw const AuthTemporarilyUnavailableException(
        '저장한 로그인 정보를 읽지 못해 조회를 멈췄어요. 다시 시도해 주세요.',
      );
    }
    if (username.isEmpty || password == null || password.isEmpty) return null;
    final scope = OfficialCredentialScope(
      username,
      password,
      epoch,
      generation,
    );
    await checkNativeScope(scope);
    return scope;
  }

  static Future<void> checkNativeScope(OfficialCredentialScope scope) async {
    if (isIosApp) {
      await _iosDrain;
      SafepeopleClientIdentity.requireSupported();
    }
    _checkGeneration(scope.generation);
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (prefs.getString(AppPrefsKeys.appMode) == 'server' ||
        prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true ||
        prefs.getString(AppPrefsKeys.standaloneUsername) != scope.username ||
        (prefs.getString(_sessionEpochKey) ?? '') != scope.epoch) {
      throw const AuthTemporarilyUnavailableException('계정이나 설정이 바뀌어 조회를 멈췄어요.');
    }
    _checkGeneration(scope.generation);
  }

  static Future<OfficialSession?> readNativeSession(
    OfficialCredentialScope scope,
  ) async {
    final raw = await _secureStorage.read(key: nativeSessionStorageKey);
    final session = OfficialSession.decode(
      raw,
      allCookies: true,
      strictMember: isIosApp,
    );
    await checkNativeScope(scope);
    final matches =
        session != null &&
        session.username == scope.username &&
        session.epoch == scope.epoch;
    if (matches) return session;
    // 손상·다른 계정 세션: iOS는 오류로 멈추고, Android는 이전처럼 세션 없음(새 로그인)이다.
    if (raw != null && isIosApp) throw const OfficialMemberInfoException();
    return null;
  }

  static Future<void> saveNativeSession(
    OfficialCredentialScope scope,
    OfficialSession session,
  ) => _writeCredentials(() async {
    await checkNativeScope(scope);
    if (session.username != scope.username || session.epoch != scope.epoch) {
      throw const AuthTemporarilyUnavailableException('로그인한 계정이 달라 조회를 멈췄어요.');
    }
    await _secureStorage.write(
      key: nativeSessionStorageKey,
      value: session.encode(),
    );
    _checkGeneration(scope.generation);
  });

  static Future<void> updateNativeCookies(
    OfficialCredentialScope scope,
    OfficialSession sent,
    String cookie,
  ) => _writeCredentials(() async {
    final current = await readNativeSession(scope);
    if (current == null ||
        current.token != sent.token ||
        current.cookieHeader != sent.cookieHeader) {
      return;
    }
    final merged = OfficialSession.mergeNativeCookies(
      current.cookies,
      current.cookieExpiry,
      OfficialSession.parseSetCookie(cookie),
    );
    await _secureStorage.write(
      key: nativeSessionStorageKey,
      value: OfficialSession(
        token: current.token,
        username: current.username,
        epoch: current.epoch,
        expiresAt: current.expiresAt,
        allCookies: true,
        memberPhone: current.memberPhone,
        memberPhoneChecked: current.memberPhoneChecked,
        cookies: merged.cookies,
        cookieExpiry: merged.expiry,
      ).encode(),
    );
    _checkGeneration(scope.generation);
  });

  /// 포털(`www.safetyreport.go.kr`) 사진·첨부 요청에 붙일 포털 세션 쿠키. 없으면 빈 문자열.
  static Future<String> portalCookieHeader() async {
    try {
      return (await storedSession())?.cookieHeader ?? '';
    } catch (_) {
      return '';
    }
  }

  /// 토큰이 유효한지(존재하고, 만료되지 않았는지) 확인
  ///
  /// 여유는 60초다. 포털 토큰이 10분짜리가 되면서(2026-10-30 실측) 예전 5분 여유로는 받은 지 5분 만에
  /// 무효로 보고 재로그인했다. 포털 웹도 30초 여유로 갱신한다. 그 사이 만료되면 401 재로그인이 맡는다.
  static Future<bool> isTokenValid() async {
    final session = await storedSession();
    if (session == null || !session.ready) return false;
    return session.expiresAt == null ||
        DateTime.now().millisecondsSinceEpoch <
            session.expiresAt! - tokenExpiryBuffer.inMilliseconds;
  }

  static const tokenExpiryBuffer = Duration(seconds: 60);

  static Future<int> tokenRemainingSeconds() async {
    final expiresAt = (await storedSession())?.expiresAt;
    return expiresAt == null
        ? -1
        : ((expiresAt - DateTime.now().millisecondsSinceEpoch) / 1000).round();
  }

  /// 계정 전환 전에 새 계정으로 이미 로그인한 경우 그 세션은 보존한다.
  static Future<void> clearOtherAccountSession(String username) async {
    final session = OfficialSession.decode(
      await _secureStorage.read(key: sessionStorageKey),
    );
    if (session?.username != username) await clearToken();
  }

  static Future<void> clearToken() async {
    invalidateOperations();
    await _writeCredentials(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _sessionEpochKey,
        '${DateTime.now().microsecondsSinceEpoch}:${Random.secure().nextInt(1 << 32)}',
      );
      await _secureStorage.delete(key: sessionStorageKey);
      await _secureStorage.delete(key: nativeSessionStorageKey);
      await prefs.remove(_tokenKey);
      await prefs.remove(_expiresAtKey);
      await prefs.remove(_tokenUsernameKey);
      await prefs.remove(AppPrefsKeys.standaloneAuthLastAt);
      await prefs.remove(AppPrefsKeys.standaloneAuthLastOutcome);
      await prefs.remove(AppPrefsKeys.standaloneAuthLastMessage);
      await _secureStorage.delete(key: _credentialRevisionKey);
      await _secureStorage.delete(key: _sameAccountSaveKey);
      await _deleteAuthMetadata(_rejectedScopeKey);
      await _deleteAuthMetadata(_manualFailureKey);
      status.value = null;
      manualLoginFailure.value = null;
      await _secureStorage.delete(key: _securePasswordKey);
    });
  }

  static void startKeepAlive({
    Duration interval = const Duration(minutes: 55),
  }) {
    if (_keepAliveTimer?.isActive ?? false) return;
    unawaited(_keepAliveTick());
    _keepAliveTimer = Timer.periodic(
      interval,
      (_) => unawaited(_keepAliveTick(force: true)),
    );
  }

  /// 갱신 한 번. 아이폰의 공식 연결 실패(전송 오류·지원 대기)는 받는 곳이 없는 Future에서 사라지지 않게
  /// 마지막 로그인 결과(설정의 계정 상태)에 정해진 안내로 남긴다. 그 밖의 오류는 이전과 같이 그대로 올린다.
  static Future<void> _keepAliveTick({bool force = false}) async {
    try {
      await refreshSessionIfNeeded(force: force);
    } catch (e) {
      if (!isOfficialIosFailure(e)) rethrow;
      await _recordResult(
        ReloginResult(
          ReloginOutcome.transient,
          message: officialFailureMessage(e, fallback: ''),
        ),
      );
    }
  }

  static void stopKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
  }

  /// 토큰이 곧 만료되면 재로그인. 이미 진행 중인 재로그인이 있으면 그 결과를 기다린다
  /// (예전에는 진행 중이면 바로 돌아와, 뒤따르는 동기화가 만료된 토큰으로 시작하고 로그인이 겹쳤다).
  static Future<void> refreshSessionIfNeeded({bool force = false}) async {
    if (!force && await isTokenValid()) return;
    await relogin();
  }

  // ── 자동 재로그인 ──────────────────────────────────────────

  static Future<ReloginResult>? _reloginInFlight;

  @visibleForTesting
  static Future<String> Function(String username, String password)?
  loginOverride;

  @visibleForTesting
  static Future<String?> Function()? passwordReaderOverride;

  @visibleForTesting
  static Duration transientRetryDelay = const Duration(seconds: 5);

  /// 저장된 자격증명으로 재로그인. 동시에 여러 곳에서 불러도 로그인은 한 번만 한다.
  static Future<ReloginResult> relogin() {
    final existing = _reloginInFlight;
    if (existing != null) return existing;
    late final Future<ReloginResult> pending;
    pending = _reloginOnce().whenComplete(() {
      if (identical(_reloginInFlight, pending)) _reloginInFlight = null;
    });
    return _reloginInFlight = pending;
  }

  static Future<ReloginResult> _reloginOnce() async {
    final generation = _credentialGeneration;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (prefs.getString(AppPrefsKeys.appMode) == 'server' ||
        prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true) {
      return const ReloginResult(
        ReloginOutcome.transient,
        message: '로그인하는 사이 계정이나 설정이 바뀌어 멈췄어요. 다시 시도해 주세요.',
      );
    }
    final credentials = await _storedCredentialScope(prefs);
    final username = credentials.username;
    String? password;
    try {
      password =
          await (passwordReaderOverride?.call() ??
              _secureStorage.read(key: _securePasswordKey));
    } catch (_) {
      password = null; // 보안 저장소를 읽지 못함 — 수동 로그인 필요
    }

    await prefs.reload();
    if (await _storedCredentialScope(prefs) != credentials ||
        generation != _credentialGeneration ||
        prefs.getString(AppPrefsKeys.appMode) == 'server' ||
        prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true) {
      return _credentialsChanged;
    }
    final blocked = await _rejectedScope(prefs);
    if (generation != _credentialGeneration) return _credentialsChanged;
    final hasCredentials =
        username.isNotEmpty && password != null && password.isNotEmpty;
    if (username.isNotEmpty && _matchesRejection(blocked, credentials)) {
      final message =
          prefs.getString(AppPrefsKeys.standaloneAuthLastMessage) ??
          '안전신문고가 로그인을 거부했어요. 설정에서 다시 로그인해 주세요.';
      // 이전 버전도 오류 번호를 저장 문구 끝에 붙였다.
      final code = RegExp(r' \((\d{3})\)$').firstMatch(message);
      if (blocked == '' && hasCredentials) {
        await _writeCredentials(() async {
          await prefs.reload();
          if (await _storedCredentialScope(prefs) == credentials &&
              await _rejectedScope(prefs) == '' &&
              generation == _credentialGeneration) {
            await _saveRejectionScope(credentials);
          }
        });
      }
      if (generation != _credentialGeneration) return _credentialsChanged;
      return ReloginResult(
        ReloginOutcome.rejected,
        message: message,
        httpStatus: code == null ? null : int.parse(code.group(1)!),
      );
    }

    // 리프레시 쿠키로 먼저 갱신하고, 갱신할 수 없으면 저장된 비밀번호로 로그인한다.
    ReloginResult result;
    final refreshed = username.isEmpty
        ? null
        : await _refreshWithCookie(username, generation);
    if (refreshed != null) {
      result = ReloginResult(ReloginOutcome.success, token: refreshed);
    } else if (!hasCredentials) {
      result = const ReloginResult(
        ReloginOutcome.noCredentials,
        message: '저장된 로그인 정보가 없어요. 설정 > 재로그인에서 다시 로그인해 주세요.',
      );
    } else {
      result = await _loginWithRetry(username, password, generation);
    }
    try {
      await _recordResult(
        result,
        generation: generation,
        credentials: credentials,
      );
    } on AuthTemporarilyUnavailableException {
      return _credentialsChanged;
    }
    return result;
  }

  static const _credentialsChanged = ReloginResult(
    ReloginOutcome.transient,
    message: '로그인하는 사이 계정이나 설정이 바뀌어 멈췄어요. 다시 시도해 주세요.',
  );

  static Future<_StoredCredentialScope> _storedCredentialScope(
    SharedPreferences prefs,
  ) async => (
    username: prefs.getString(AppPrefsKeys.standaloneUsername) ?? '',
    epoch: prefs.getString(_sessionEpochKey) ?? '',
    revision: await _readAuthMetadata(_credentialRevisionKey) ?? '',
  );

  static String _encodeRejectionScope(_StoredCredentialScope credentials) =>
      jsonEncode([
        credentials.username,
        credentials.epoch,
        credentials.revision,
      ]);

  // null은 거부 기록 없음, 빈 값은 범위 기록이 없던 2.7.8의 거부다.
  static Future<String?> _rejectedScope(SharedPreferences prefs) async {
    if (prefs.getString(AppPrefsKeys.standaloneAuthLastOutcome) !=
        ReloginOutcome.rejected.name) {
      return null;
    }
    return await _readAuthMetadata(_rejectedScopeKey) ?? '';
  }

  static bool _matchesRejection(
    String? blocked,
    _StoredCredentialScope credentials,
  ) => blocked == ''
      ? credentials.revision.isEmpty
      : blocked == _encodeRejectionScope(credentials);

  static Future<void> _saveRejectionScope(_StoredCredentialScope credentials) =>
      _writeAuthMetadata(_rejectedScopeKey, _encodeRejectionScope(credentials));

  static Future<String?> _readAuthMetadata(String key) async {
    try {
      return await _secureStorage.read(key: key);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static Future<void> _writeAuthMetadata(String key, String value) async {
    try {
      await _secureStorage.write(key: key, value: value);
    } on PlatformException catch (error) {
      debugPrint('[auth] metadata_write ${error.runtimeType}');
    } on MissingPluginException catch (error) {
      debugPrint('[auth] metadata_write ${error.runtimeType}');
    }
  }

  static Future<void> _deleteAuthMetadata(String key) async {
    try {
      await _secureStorage.delete(key: key);
    } on PlatformException catch (error) {
      debugPrint('[auth] metadata_delete ${error.runtimeType}');
    } on MissingPluginException catch (error) {
      debugPrint('[auth] metadata_delete ${error.runtimeType}');
    }
  }

  /// 일시 오류는 한 번 더 시도한다. login() 안에서 네트워크 오류는 이미 여러 번 재시도한다.
  static Future<ReloginResult> _loginWithRetry(
    String username,
    String password,
    int generation,
  ) async {
    Object? lastError;
    for (var attempt = 1; attempt <= 2; attempt++) {
      if (generation != _credentialGeneration) return _credentialsChanged;
      try {
        final token =
            await (loginOverride?.call(username, password) ??
                login(username, password, saveCredentials: false));
        return ReloginResult(ReloginOutcome.success, token: token);
      } on LoginRejectedException catch (e) {
        return ReloginResult(
          ReloginOutcome.rejected,
          message:
              '안전신문고가 로그인을 거부했어요: ${e.message} 아이디와 비밀번호를 확인하고 설정 > 재로그인에서 다시 로그인해 주세요.',
          httpStatus: e.httpStatus,
        );
      } catch (e) {
        if (isOfficialIosFailure(e)) rethrow;
        lastError = e;
        if (attempt < 2) await Future.delayed(transientRetryDelay);
      }
    }
    return ReloginResult(
      ReloginOutcome.transient,
      httpStatus: lastError == null ? null : errorHttpStatus(lastError),
      message: lastError is AuthTemporarilyUnavailableException
          ? lastError.message
          : '안전신문고 로그인 중 오류가 났어요. 잠시 후 다시 시도해 주세요.',
    );
  }

  /// 마지막 로그인 결과(대시보드 경고·설정 계정 카드가 구독). 백그라운드 점검이 남긴 결과는
  /// 다른 isolate 라 여기 바로 반영되지 않으므로 앱 시작·복귀 때 [reloadStatus] 로 다시 읽는다.
  static final ValueNotifier<ReloginStatus?> status = ValueNotifier(null);
  static final ValueNotifier<String?> manualLoginFailure = ValueNotifier(null);

  static Future<void> reloadStatus() => _writeCredentials(() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    status.value = await _lastReloginStatus(prefs);
    manualLoginFailure.value = await _readAuthMetadata(_manualFailureKey);
  });

  static Future<void> _recordResult(
    ReloginResult r, {
    int? generation,
    _StoredCredentialScope? credentials,
    bool manual = false,
  }) async {
    final scope = await UserActionNotifier.processingScope();
    await _writeCredentials(() async {
      _checkGeneration(generation);
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      _checkGeneration(generation);
      final current = await _storedCredentialScope(prefs);
      _checkGeneration(generation);
      if (credentials != null &&
          (credentials != current ||
              prefs.getString(AppPrefsKeys.appMode) == 'server' ||
              prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true)) {
        throw AuthTemporarilyUnavailableException(_credentialsChanged.message);
      }
      if (r.outcome == ReloginOutcome.transient &&
          _matchesRejection(await _rejectedScope(prefs), current)) {
        return;
      }
      final now = DateTime.now();
      status.value = ReloginStatus(now, r.outcome, r.message);
      if (r.outcome != ReloginOutcome.success) {
        ReviewPromptService.markSessionError();
      }
      await prefs.setInt(
        AppPrefsKeys.standaloneAuthLastAt,
        now.millisecondsSinceEpoch,
      );
      await prefs.setString(AppPrefsKeys.standaloneAuthLastMessage, r.message);
      if (r.outcome == ReloginOutcome.rejected) {
        await _saveRejectionScope(current);
      }
      await prefs.setString(
        AppPrefsKeys.standaloneAuthLastOutcome,
        r.outcome.name,
      );
      if (r.outcome != ReloginOutcome.rejected) {
        await _deleteAuthMetadata(_rejectedScopeKey);
      }
      if (manual || r.outcome == ReloginOutcome.success) {
        await _deleteAuthMetadata(_manualFailureKey);
        manualLoginFailure.value = null;
      }
      _checkGeneration(generation);
    });
    _checkGeneration(generation);
    if (r.outcome == ReloginOutcome.success) {
      await UserActionNotifier.setOfficialLoginRequired(
        false,
        expectedScope: scope,
      );
    }
  }

  /// 자동 로그인 결과 또는 수동 로그인 성공. 수동 실패는 설정에 별도로 표시한다.
  static Future<ReloginStatus?> lastReloginStatus() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return _lastReloginStatus(prefs);
  }

  static Future<ReloginStatus?> _lastReloginStatus(
    SharedPreferences prefs,
  ) async {
    final at = prefs.getInt(AppPrefsKeys.standaloneAuthLastAt);
    final name = prefs.getString(AppPrefsKeys.standaloneAuthLastOutcome);
    if (at == null || name == null) return null;
    if (name == ReloginOutcome.rejected.name &&
        !_matchesRejection(
          await _rejectedScope(prefs),
          await _storedCredentialScope(prefs),
        )) {
      return null;
    }
    final outcome = ReloginOutcome.values.firstWhere(
      (o) => o.name == name,
      orElse: () => ReloginOutcome.transient,
    );
    return ReloginStatus(
      DateTime.fromMillisecondsSinceEpoch(at),
      outcome,
      prefs.getString(AppPrefsKeys.standaloneAuthLastMessage) ?? '',
    );
  }

  /// 호환용: 성공하면 새 토큰, 아니면 null. 실패 원인이 필요하면 [relogin] 을 쓴다.
  static Future<String?> tryAutoRelogin() async => (await relogin()).token;

  /// API 호출 전 토큰 유효성 확인 + 자동 갱신.
  /// 재로그인이 필요하면 [TokenExpiredException], 일시 오류면 [AuthTemporarilyUnavailableException].
  static Future<String> ensureValidToken() async {
    if (await isTokenValid()) {
      final token = await getStoredToken();
      if (token != null) return token;
    }
    return tokenFromRelogin(await relogin());
  }

  /// 재로그인 결과를 토큰 또는 알맞은 예외로 바꾼다.
  static String tokenFromRelogin(ReloginResult r) {
    switch (r.outcome) {
      case ReloginOutcome.success:
        return r.token!;
      case ReloginOutcome.transient:
        throw AuthTemporarilyUnavailableException(
          r.message,
          httpStatus: r.httpStatus,
        );
      case ReloginOutcome.noCredentials:
      case ReloginOutcome.rejected:
        throw TokenExpiredException(r.message, r.httpStatus);
    }
  }

  // ── RSA 암호화 ─────────────────────────────────────────────

  // PKCS1 v1.5 RSA 암호화 → hex 문자열 (브라우저 JSEncrypt와 동일 포맷)
  static String _rsaEncryptHex(
    String modulusHex,
    String exponentHex,
    String plaintext,
  ) {
    final modulus = BigInt.parse(modulusHex, radix: 16);
    final exponent = BigInt.parse(exponentHex, radix: 16);
    final publicKey = RSAPublicKey(modulus, exponent);

    final cipher = PKCS1Encoding(RSAEngine())
      ..init(
        true,
        ParametersWithRandom(
          PublicKeyParameter<RSAPublicKey>(publicKey),
          _buildSecureRandom(),
        ),
      );

    final input = Uint8List.fromList(utf8.encode(plaintext));
    final encrypted = cipher.process(input);
    return encrypted.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  // JWT payload exp → 남은 유효 초. 서명 검증이 아니라 만료 사전 계산용이며
  // 읽기에 실패하면 null(호출하는 쪽이 기본값을 쓴다). 토큰 본체는 로그에 남기지 않는다.
  static int? _jwtExpiryInSeconds(String token) {
    try {
      final parts = token.split('.');
      if (parts.length != 3) return null;
      final payload = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      final exp = (payload as Map)['exp'];
      if (exp is! num || !exp.isFinite) return null;
      final left = (exp * 1000).toInt() - DateTime.now().millisecondsSinceEpoch;
      return left > 0 ? (left / 1000).ceil() : 0;
    } catch (_) {
      return null;
    }
  }

  static SecureRandom _buildSecureRandom() {
    final sr = SecureRandom('Fortuna');
    final rng = Random.secure();
    final seed = Uint8List(32);
    for (var i = 0; i < seed.length; i++) {
      seed[i] = rng.nextInt(256);
    }
    sr.seed(KeyParameter(seed));
    return sr;
  }
}
