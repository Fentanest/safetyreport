import 'server_error_message.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'network_retry_config.dart';
import 'server_contract.dart';

/// Setup / Settings 화면에서 공통으로 사용하는 Client 모드 서버 연결 검사.
/// 화면에 흩어져 있던 raw http + retry 루프 + status code 분기를 한 곳에 모은다.
class ServerConnectionService {
  ServerConnectionService._();

  /// 저장된 Client 설정도 앱에 들어가기 전에 검사한다. 버전을 확인할 수 없으면 진입을 허용하지 않는다.
  static Future<ServerConnectionResult> checkVersion({
    required String baseUrl,
    required String apiKey,
    Duration timeout = const Duration(seconds: 10),
    http.Client? client,
  }) async {
    final cleanUrl = ServerContract.normalizeBaseUrl(baseUrl);
    final ownedClient = client ?? http.Client();
    try {
      await ServerContract.loadProductVersion();
      final response = await ownedClient
          .get(
            ServerContract.apiUri(cleanUrl, ServerContract.serverVersionPath),
            headers: ServerContract.apiHeaders(apiKey),
          )
          .timeout(timeout);
      if (const [401, 403].contains(response.statusCode)) {
        return ServerConnectionResult.unauthorized(
          normalizedUrl: cleanUrl,
          statusCode: response.statusCode,
        );
      }
      if (response.statusCode == 404) {
        return ServerConnectionResult.incompatibleServer(
          normalizedUrl: cleanUrl,
          statusCode: response.statusCode,
        );
      }
      if (response.statusCode == 409) {
        final message = upgradeMessage(response.body);
        if (message != null) {
          return ServerConnectionResult.incompatibleServer(
            normalizedUrl: cleanUrl,
            statusCode: response.statusCode,
            message: message,
          );
        }
      }
      if (response.statusCode != 200) {
        return ServerConnectionResult.httpError(
          normalizedUrl: cleanUrl,
          statusCode: response.statusCode,
        );
      }
      Object? body;
      try {
        body = jsonDecode(response.body);
      } catch (_) {
        return ServerConnectionResult.incompatibleServer(
          normalizedUrl: cleanUrl,
          statusCode: response.statusCode,
        );
      }
      final version = body is Map<String, dynamic> ? body['version'] : null;
      if (version is! String ||
          !supportsServerVersion(version) ||
          body is! Map ||
          body['protocol_version'] != 3 ||
          body['supported_client_protocols'] is! List ||
          !(body['supported_client_protocols'] as List).contains(3)) {
        return ServerConnectionResult.incompatibleServer(
          normalizedUrl: cleanUrl,
          statusCode: response.statusCode,
        );
      }
      return ServerConnectionResult.ok(normalizedUrl: cleanUrl);
    } on HandshakeException {
      return ServerConnectionResult.networkError(
        normalizedUrl: cleanUrl,
        message: '서버의 보안 인증서를 확인하지 못했어요. 서버 주소와 인증서를 확인해 주세요.',
      );
    } on SocketException {
      return ServerConnectionResult.networkError(
        normalizedUrl: cleanUrl,
        message: '앱 정보를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.',
      );
    } on http.ClientException {
      return ServerConnectionResult.networkError(
        normalizedUrl: cleanUrl,
        message: '앱 정보를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.',
      );
    } on TimeoutException {
      return ServerConnectionResult.networkError(
        normalizedUrl: cleanUrl,
        message: '앱 정보를 확인하는 데 시간이 걸려요. 잠시 뒤 다시 시도해 주세요.',
      );
    } catch (_) {
      return ServerConnectionResult.networkError(
        normalizedUrl: cleanUrl,
        message: '앱 정보를 확인하지 못했어요.',
      );
    } finally {
      if (client == null) ownedClient.close();
    }
  }

  /// `/api/v1/summary` 와 `/api/v1/server/version` 으로 인증과 호환성을 확인.
  ///
  /// 성공 시 [ServerConnectionResult.ok] 반환.
  /// 인증 실패는 [ServerConnectionResult.unauthorized],
  /// 그 외 HTTP 오류는 [ServerConnectionResult.httpError],
  /// 네트워크 / 타임아웃 / 파싱 실패는 [ServerConnectionResult.networkError].
  static Future<ServerConnectionResult> testConnection({
    required String baseUrl,
    required String apiKey,
    Duration timeout = const Duration(seconds: 10),
    http.Client? client,
  }) async {
    final cleanUrl = ServerContract.normalizeBaseUrl(baseUrl);
    final ownedClient = client ?? http.Client();
    http.Response? response;
    try {
      final compatibility = await checkVersion(
        baseUrl: cleanUrl,
        apiKey: apiKey,
        timeout: timeout,
        client: ownedClient,
      );
      if (!compatibility.isOk) return compatibility;
      for (var attempt = 1; attempt <= mobileMaxRetryAttempts; attempt++) {
        try {
          response = await ownedClient
              .get(
                ServerContract.apiUri(cleanUrl, ServerContract.summaryPath),
                headers: ServerContract.apiHeaders(apiKey),
              )
              .timeout(timeout);
          break;
        } on SocketException {
          // 아래에서 다시 시도한다. 원문 오류는 화면에 보이지 않는다(쉬운 말 안내, D123).
        } on http.ClientException {
          // 위와 같다.
        } on TimeoutException {
          // 위와 같다.
        }
        if (attempt < mobileMaxRetryAttempts) {
          await Future.delayed(
            const Duration(seconds: mobileRetryDelaySeconds),
          );
        }
      }
      if (response == null) {
        return ServerConnectionResult.networkError(
          normalizedUrl: cleanUrl,
          message:
              '$mobileMaxRetryAttempts번 시도했지만 연결하지 못했어요. 인터넷 연결을 확인하고 다시 시도해 주세요.',
        );
      }

      if (response.statusCode == 409) {
        final message = upgradeMessage(response.body);
        if (message != null) {
          return ServerConnectionResult.incompatibleServer(
            normalizedUrl: cleanUrl,
            statusCode: response.statusCode,
            message: message,
          );
        }
      }
      if (response.statusCode == 200) {
        try {
          jsonDecode(response.body);
          return ServerConnectionResult.ok(normalizedUrl: cleanUrl);
        } catch (_) {
          return ServerConnectionResult.networkError(
            normalizedUrl: cleanUrl,
            message: '서버 응답을 읽지 못했어요. 올바른 서버인지 확인해 주세요.',
            statusCode: response.statusCode,
          );
        }
      }
      if (response.statusCode == 403 && _isCommunityGateBlock(response.body)) {
        return ServerConnectionResult.pcLoginRequired(normalizedUrl: cleanUrl);
      }
      if (const [401, 403].contains(response.statusCode)) {
        return ServerConnectionResult.unauthorized(
          normalizedUrl: cleanUrl,
          statusCode: response.statusCode,
        );
      }
      return ServerConnectionResult.httpError(
        normalizedUrl: cleanUrl,
        statusCode: response.statusCode,
      );
    } finally {
      if (client == null) {
        ownedClient.close();
      }
    }
  }

  /// PC 의 커뮤니티 게이트(카카오 로그인·공유 동의)가 막혀 API 가 거절된 응답인가. 키는 맞으므로 키 오류로 안내하지 않는다.
  static bool _isCommunityGateBlock(String body) {
    try {
      final decoded = jsonDecode(body);
      return decoded is Map &&
          decoded['code'] == 'COMMUNITY_ONBOARDING_REQUIRED';
    } catch (_) {
      return false;
    }
  }

  /// 서버 릴리스 버전의 major가 3 이상인지 확인한다. 알 수 없는 버전은 거절한다.
  static bool supportsServerVersion(String version) {
    final match = RegExp(
      r'^v?([0-9]+)\.[0-9]+\.[0-9]+(?:\.[0-9]+)?(?:-(?:dev|alpha|beta|rc)[.\w-]*)?(?:\+[\w.-]+)?$',
    ).firstMatch(version.trim());
    if (match == null) return false;
    return (int.tryParse(match.group(1)!) ?? 0) >= 3;
  }

  static String? upgradeMessage(String body) {
    try {
      final json = jsonDecode(body);
      final detail = json is Map ? json['detail'] : null;
      final code = json is Map
          ? (json['code'] ?? (detail is Map ? detail['code'] : detail))
          : null;
      if (code == 'SERVER_UPGRADE_REQUIRED') {
        return '앱을 최신 버전으로 업데이트해 주세요.';
      }
      if (code == 'CLIENT_UPGRADE_REQUIRED') {
        return '앱을 최신 버전으로 업데이트해 주세요.';
      }
      if (code == 'CLIENT_PROTOCOL_UNSUPPORTED') {
        return '앱을 최신 버전으로 업데이트해 주세요.';
      }
    } catch (_) {}
    return null;
  }

  /// `/api/v1/server/version` 호출 → 서버 버전 정보. 실패 시 [ServerVersionInfo.empty].
  static Future<ServerVersionInfo> fetchVersionInfo({
    required String baseUrl,
    required String apiKey,
    Duration timeout = const Duration(seconds: 5),
    http.Client? client,
  }) async {
    final cleanUrl = ServerContract.normalizeBaseUrl(baseUrl);
    final headers = ServerContract.apiHeaders(
      apiKey,
      includeJsonContentType: false,
    );
    final ownedClient = client ?? http.Client();
    try {
      final res = await ownedClient
          .get(
            ServerContract.apiUri(cleanUrl, ServerContract.serverVersionPath),
            headers: headers,
          )
          .timeout(timeout);
      if (res.statusCode != 200) return ServerVersionInfo.empty;
      final j = jsonDecode(res.body) as Map<String, dynamic>;
      final ver = j['version'] as String?;
      final latest = j['latest_version'] as String?;
      final upToDate = j['up_to_date'] as bool?;
      return ServerVersionInfo(
        version: ver,
        latestVersion: latest,
        status: upToDate == null
            ? null
            : (upToDate ? 'up_to_date' : 'outdated'),
        // 5분류(스키마 6) 지원 신호. 구서버는 이 키가 없다 — null 이면 구서버로 보고 3분류로 동작한다.
        reportTaxonomy: (j['report_taxonomy'] as num?)?.toInt(),
      );
    } catch (_) {
      return ServerVersionInfo.empty;
    } finally {
      if (client == null) {
        ownedClient.close();
      }
    }
  }
}

enum ServerConnectionStatus {
  ok,
  unauthorized,
  incompatibleServer,
  httpError,
  networkError,
}

class ServerConnectionResult {
  final ServerConnectionStatus status;
  final String normalizedUrl;
  final int? statusCode;
  final String? _message;
  String? get message =>
      _message == null ? null : httpStatusMessage(_message, statusCode);

  const ServerConnectionResult._({
    required this.status,
    required this.normalizedUrl,
    this.statusCode,
    String? message,
  }) : _message = message;

  factory ServerConnectionResult.ok({required String normalizedUrl}) =>
      ServerConnectionResult._(
        status: ServerConnectionStatus.ok,
        normalizedUrl: normalizedUrl,
      );

  factory ServerConnectionResult.unauthorized({
    required String normalizedUrl,
    int statusCode = 401,
  }) => ServerConnectionResult._(
    status: ServerConnectionStatus.unauthorized,
    normalizedUrl: normalizedUrl,
    statusCode: statusCode,
    message: '연결 정보를 확인해 주세요.',
  );

  /// PC 앱의 카카오 로그인(커뮤니티 연결)이 풀려 PC 가 API 를 막았다. API 키 문제가 아니다.
  factory ServerConnectionResult.pcLoginRequired({
    required String normalizedUrl,
  }) => ServerConnectionResult._(
    status: ServerConnectionStatus.httpError,
    normalizedUrl: normalizedUrl,
    statusCode: 403,
    message:
        '서버의 카카오 로그인이 풀려 있어 연결하지 못했어요. '
        '서버에서 카카오 로그인과 공유 동의를 마친 뒤 다시 시도해 주세요.',
  );

  factory ServerConnectionResult.incompatibleServer({
    required String normalizedUrl,
    int? statusCode,
    String? message,
  }) => ServerConnectionResult._(
    status: ServerConnectionStatus.incompatibleServer,
    normalizedUrl: normalizedUrl,
    statusCode: statusCode,
    message: message ?? '앱을 최신 버전으로 업데이트해 주세요.',
  );

  factory ServerConnectionResult.httpError({
    required String normalizedUrl,
    required int statusCode,
  }) => ServerConnectionResult._(
    status: ServerConnectionStatus.httpError,
    normalizedUrl: normalizedUrl,
    statusCode: statusCode,
    message: '서버 오류가 났어요.',
  );

  factory ServerConnectionResult.networkError({
    required String normalizedUrl,
    int? statusCode,
    required String message,
  }) => ServerConnectionResult._(
    status: ServerConnectionStatus.networkError,
    normalizedUrl: normalizedUrl,
    statusCode: statusCode,
    message: message,
  );

  bool get isOk => status == ServerConnectionStatus.ok;

  /// The PC could not be reached or answered with a server error: no verdict on the version.
  /// Unlike 401 / incompatible (explicit refusals) this must never lock a working Client.
  bool get isTransient =>
      status == ServerConnectionStatus.networkError ||
      (status == ServerConnectionStatus.httpError && (statusCode ?? 0) >= 500);
}

class ServerVersionInfo {
  final String? version;
  final String? latestVersion;
  final String? status;

  /// `/server/version` 의 `report_taxonomy`. null(구서버, 키 없음) 이면 5분류를 모른다 — 3분류로 동작한다.
  final int? reportTaxonomy;
  const ServerVersionInfo({
    this.version,
    this.latestVersion,
    this.status,
    this.reportTaxonomy,
  });

  static const empty = ServerVersionInfo();
  bool get hasVersion => version != null && version!.isNotEmpty;

  /// 서버가 5분류(taxonomy=5, X-SR-Taxonomy 헤더)를 지원하는지.
  bool get supportsFiveCategories => reportTaxonomy == 5;
}
