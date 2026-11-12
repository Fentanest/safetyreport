import 'official_ios_gate_policy.dart';
export 'official_ios_gate_policy.dart' show officialIosFixtureAvailable;
// 공식 안전신문고 앱(kr.go.safepeople 3.2.9)과 같은 요청 식별정보.
// 근거: docs/architecture/official-app-request-identity-and-session.md (정적 분석), 2026-10-24 사용자 결정.
// 공식 앱이 업데이트되면 이 파일의 값만 바꾼다.
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'official_ios_transport.dart';
import 'app_platform_capabilities.dart';
import 'server_error_message.dart';

/// Expected platform capability wait, handled by Exception/UI boundaries.
class OfficialIosIdentityPending implements Exception, UserFacingError {
  final String message = '이 기기에서는 안전신문고 연결을 아직 지원하지 않아요.';
  @override
  String get userMessage => message;
  @override
  int? get httpStatus => null;
  @override
  String toString() => message;
}

class SafepeopleClientIdentity {
  SafepeopleClientIdentity._();

  // A compile-time test build AND a successful explicit preparation are required.
  // No release build can open either government host through this boundary.
  // Profile source: official iPhone capture, 2026-11-12. Independent of our app version.
  static const iosUaVersion = '2.1.5.5';
  static const iosAppVersion = '2.5.4';
  static const iosProfileSource = 'official iPhone capture 2026-11-12';
  static const _fixtureBuild = bool.fromEnvironment('SR_OFFICIAL_IOS_TEST');
  static Map<String, String>? _ios;
  static Future<void>? _preparing;
  static int _iosGeneration = 0;
  static int get iosConnectionGeneration => _iosGeneration;
  static Future<void> prepareIosFixture() {
    if (kReleaseMode || !_fixtureBuild) throw OfficialIosIdentityPending();
    // A successful profile is stable for this engine lifetime. Only revoke
    // begins a new preparation; failed preparations never leave an old UA fallback.
    if (_ios != null) return Future<void>.value();
    final generation = _iosGeneration;
    return _preparing ??= () async {
      try {
        final p = await OfficialIosTransport.prepare();
        for (final key in [
          'portalUA',
          'cfNetwork',
          'darwin',
          'systemVersion',
          'deviceID',
        ]) {
          if (p[key]?.isNotEmpty != true) {
            throw const OfficialIosTransportException('profile_unavailable');
          }
        }
        if (p['deviceModel'] != 'iPhone' ||
            !RegExp(
              r'^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$',
            ).hasMatch(p['deviceID']!)) {
          throw const OfficialIosTransportException('profile_unavailable');
        }
        if (generation != _iosGeneration) {
          throw const OfficialIosTransportException('cancelled');
        }
        _ios = p;
      } finally {
        _preparing = null;
      }
    }();
  }

  static Future<void> revokeIosFixture() async {
    _iosGeneration++;
    _ios = null;
    await OfficialIosTransport.cancelAll();
  }

  static String get portalUserAgent {
    requireSupported();
    return _ios!['portalUA']!;
  }

  static String get _iosUserAgent =>
      'MobileClient/$iosUaVersion CFNetwork/${_ios!['cfNetwork']} Darwin/${_ios!['darwin']}';

  /// 일반 JSON API 경로의 UA(Manifest `<server>TECH_REAL</server>` → HttpProtocolParams.setUserAgent).
  static const userAgent = 'TECH_REAL';
  static const appVersion = '3.2.9';
  static const appName = '안전신문고';

  /// 공식 라이선스 파일(mcore.mobile.lic)의 application_id.
  static const appId = 'kr.go.safepeople';
  static const jwtClientVersion = 'jwt-attach-d8a-v3';
  static const capabilityClientVersion = 'nis-auth-capability-t2-v1';

  /// 공식 앱은 IMEI를 시도하고 막히면 UNKNOWN을 보낸다. targetSdk 35라 Android 10 이상에서는 늘 UNKNOWN이다.
  /// 우리는 전화 권한을 쓰지 않으므로 항상 UNKNOWN(2026-10-25 사용자 확정).
  static const deviceId = 'UNKNOWN';

  /// `JwtManager.OBSERVATION_TRCODES` 중 우리가 부르는 읽기 경로. 이 경로에만 회원 토큰과 JWT 표식을 붙인다.
  static const jwtPaths = {
    'api/singo/mySingoList',
    'api/singo/mySingoDetail',
    'api/singo/selectVhclSafeReport',
    'api/singo/selectMySafeReportSplmnt',
    'api/singo/getExtensionHistory',
  };

  /// `CapabilityManager.CONSUMER_TRCODES` 중 우리가 부르는 읽기 경로. 표식만 붙이고 capability 토큰은 쓰지 않는다.
  static const capabilityPaths = {
    'api/singo/mySingoDetail',
    'api/singo/selectVhclSafeReport',
    'api/singo/selectMySafeReportSplmnt',
    'api/singo/getExtensionHistory',
  };

  /// HTTP 헤더. 공식 앱은 `content_type`(밑줄 이름 그대로)·`Accept`를 넣고, 본문은 문자열 엔티티라
  /// 표준 Content-Type이 text/plain이 된다. Referer는 보내지 않는다. 쿠키가 없으면 Cookie 헤더를 뺀다.
  static Map<String, String> jsonHeaders(String cookieHeader) {
    requireSupported();
    if (isIosApp) {
      return {
        'User-Agent': _iosUserAgent,
        'Accept': 'application/json',
        'Content-Type': 'application/json; charset=utf-8',
        'Accept-Encoding': 'gzip, deflate, br',
        'Accept-Language': 'ko-KR,ko;q=0.9',
        if (cookieHeader.isNotEmpty) 'Cookie': cookieHeader,
      };
    }
    return {
      'User-Agent': userAgent,
      'content_type': 'application/json; charset=utf-8',
      'Accept': 'application/json',
      'Accept-Encoding': 'gzip',
      'Content-Type': 'text/plain; charset=utf-8',
      if (cookieHeader.isNotEmpty) 'Cookie': cookieHeader,
    };
  }

  /// 첨부·사진 GET 헤더(같은 앱용 세션 쿠키와 UA).
  static Map<String, String> fileHeaders(String cookieHeader) {
    requireSupported();
    if (isIosApp) {
      return {
        'User-Agent': _iosUserAgent,
        'Accept': '*/*',
        'Accept-Encoding': 'gzip, deflate, br',
        'Accept-Language': 'ko-KR,ko;q=0.9',
        if (cookieHeader.isNotEmpty) 'Cookie': cookieHeader,
      };
    }
    return {
      'User-Agent': userAgent,
      'Accept-Encoding': 'gzip',
      if (cookieHeader.isNotEmpty) 'Cookie': cookieHeader,
    };
  }

  /// Until the official iOS request identity is approved, do not send an
  /// anonymous request or substitute Android identity. Applies to every path.
  static void requireSupported() {
    if (isIosApp &&
        !officialIosFixtureAvailable(
          release: kReleaseMode,
          fixtureBuild: _fixtureBuild,
          prepared: _ios != null,
        )) {
      throw OfficialIosIdentityPending();
    }
  }

  static void requireSupportedUri(Uri uri) {
    final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
    if (host == 'm.safetyreport.go.kr' ||
        (isIosApp &&
            (host == 'www.safetyreport.go.kr' ||
                host == 'safetyreport.go.kr'))) {
      requireSupported();
      if (isIosApp &&
          (uri.scheme != 'https' ||
              uri.host != host ||
              uri.port != 443 ||
              uri.userInfo.isNotEmpty)) {
        throw const OfficialIosTransportException('invalid_request');
      }
      // 공식 아이폰 앱이 접속한 정부 호스트는 m·www·stream-ext뿐이다(2026-11-12 캡처).
      // 기본 호스트는 확인된 적이 없으므로 아이폰에서는 어느 경로로도(전송·일반 이미지 IO) 보내지 않는다.
      if (isIosApp && host == 'safetyreport.go.kr') {
        throw const OfficialIosTransportException('unsupported_host');
      }
    }
  }

  static int _packetSeq = 0;

  /// 공식 앱 `screen_id`는 HTTP 패킷 순번(프로세스 시작 때 0부터 1씩)이다.
  static int nextScreenId() => _packetSeq++;

  static void resetForTest() => _packetSeq = 0;

  static Future<({String sdk, String model})>? _device;

  /// `system_version`(Build.VERSION.SDK_INT)과 `device_md`(Build.MODEL). 백그라운드 isolate 에서도 읽도록
  /// 채널 대신 시스템 속성을 읽는다. 못 읽으면 빈 값.
  static Future<({String sdk, String model})> device() => _device ??= () async {
    if (!Platform.isAndroid) return (sdk: '', model: '');
    Future<String> prop(String key) async {
      try {
        final r = await Process.run('getprop', [key]);
        return r.exitCode == 0 ? '${r.stdout}'.trim() : '';
      } catch (_) {
        return '';
      }
    }

    return (
      sdk: await prop('ro.build.version.sdk'),
      model: await prop('ro.product.model'),
    );
  }();

  static void setDeviceForTest(String sdk, String model) =>
      _device = Future.value((sdk: sdk, model: model));

  /// JSON `head`. 공식 `HttpDefaultNetworkManager.setRequestHeader()`와 같은 키·값.
  static Future<Map<String, String>> head() async {
    requireSupported();
    if (isIosApp) {
      return {
        'appid': appId,
        'system_name': 'iOS',
        'app_name': 'MobileClient',
        'system_version': _ios!['systemVersion']!,
        'app_version': iosAppVersion,
        'screen_id': '',
        'service_id': 'smartOffice',
        'phone_no': '',
        'action': 'defensiveCode',
        'callback_function': '',
        'device_md': 'iPhone',
        'callback_request_data_flag': '',
        'device_id': _ios!['deviceID']!,
      };
    }
    final d = await device();
    return {
      'app_version': appVersion,
      'app_name': appName,
      'appid': appId,
      'screen_id': '${nextScreenId()}',
      'system_version': d.sdk,
      'system_name': 'Android',
      'device_id': deviceId,
      'device_md': d.model,
      'callback_request_data_flag': 'n',
      'action': 'defensiveCode',
      'service_id': 'smartOffice',
    };
  }

  /// 공식 `JwtManager.injectObservationToken` + `CapabilityManager.injectForRequest` 와 같은 본문 표식 부착.
  static Map<String, dynamic> body(
    String path,
    Map<String, dynamic> data, {
    String? accessToken,
  }) {
    requireSupported();
    final out = Map<String, dynamic>.of(data)
      ..remove('accessToken')
      ..remove('jwtClientVersion')
      ..remove('capabilityToken')
      ..remove('capabilityClientVersion');
    out['langType'] = 'K';
    if (jwtPaths.contains(path)) {
      out['jwtClientVersion'] = jwtClientVersion;
      if (accessToken != null && accessToken.isNotEmpty) {
        out['accessToken'] = accessToken;
      }
    }
    if (capabilityPaths.contains(path)) {
      out['capabilityClientVersion'] = capabilityClientVersion;
    }
    return out;
  }
}
