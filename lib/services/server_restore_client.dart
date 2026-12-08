import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'community_auth_config.dart';

/// 서버 복원 계약(`contracts/community-restore-v1/`)의 오류를 그대로 옮긴 닫힌 값.
///
/// 서버가 준 코드와 로컬에서 판정한 손상·경합을 한 타입으로 모은다. 문구는 UI 가
/// [restoreFailureMessage] 로 고른다.
enum ServerRestoreErrorKind {
  invalidRequest,
  invalidCursor,
  authRequired,
  kakaoRequired,
  accountUnavailable,
  originForbidden,
  datasetMismatch,
  rateLimited,
  purgeInProgress,
  serviceUnavailable,
  corruptPayload,
  concurrentWrite,
  cancelled,
  notConfigured,
  sharedStorePresent,

  /// 클라이언트 전용. 활성 공유 범위인데 세션 주인·데이터셋·이름공간을 읽지
  /// 못해 「아직 서버에 보내지 않은 신고」를 셀 수 없을 때 덮어쓰기를 멈춘다.
  /// 서버가 보내는 코드가 아니다(닫힌 서버 오류 어휘 밖).
  unsentCountUnavailable,
}

class ServerRestoreFailure implements Exception {
  const ServerRestoreFailure(
    this.kind, {
    this.retryAfter,
    this.httpStatus,
  });

  final ServerRestoreErrorKind kind;
  final Duration? retryAfter;
  final int? httpStatus;

  String get code => switch (kind) {
    ServerRestoreErrorKind.invalidRequest => 'invalid_request',
    ServerRestoreErrorKind.invalidCursor => 'invalid_cursor',
    ServerRestoreErrorKind.authRequired => 'auth_required',
    ServerRestoreErrorKind.kakaoRequired => 'kakao_required',
    ServerRestoreErrorKind.accountUnavailable => 'account_unavailable',
    ServerRestoreErrorKind.originForbidden => 'origin_forbidden',
    ServerRestoreErrorKind.datasetMismatch => 'dataset_mismatch',
    ServerRestoreErrorKind.rateLimited => 'rate_limited',
    ServerRestoreErrorKind.purgeInProgress => 'purge_in_progress',
    ServerRestoreErrorKind.serviceUnavailable => 'service_unavailable',
    ServerRestoreErrorKind.corruptPayload => 'restore_payload_corrupt',
    ServerRestoreErrorKind.concurrentWrite => 'restore_concurrent_write',
    ServerRestoreErrorKind.cancelled => 'restore_cancelled',
    ServerRestoreErrorKind.notConfigured => 'restore_not_configured',
    ServerRestoreErrorKind.sharedStorePresent => 'restore_shared_store_present',
    ServerRestoreErrorKind.unsentCountUnavailable =>
      'restore_unsent_count_unavailable',
  };

  /// 503 `purge_in_progress`·`service_unavailable` 과 429 는 기다렸다 다시 시도할 수 있다.
  bool get retryable =>
      kind == ServerRestoreErrorKind.purgeInProgress ||
      kind == ServerRestoreErrorKind.serviceUnavailable ||
      kind == ServerRestoreErrorKind.rateLimited;

  /// 다중 페이지 도중이면 nonce→카카오 로그인을 다시 하고 같은 커서에서 이어받는다.
  bool get requiresLogin => kind == ServerRestoreErrorKind.authRequired;

  @override
  String toString() => 'ServerRestoreFailure($code)';
}

/// `DRAFT-B48-wording-neon.md` §5.2 오류 안내(승인 문구). 서버 코드를 그대로 쓰지 않는다.
///
/// [isFresh] 가 true(기본)면 첫 실행 빈 DB 복원 제안의 문구다. 설정의 기존 폰
/// 복원 경로는 false 로 불러 「건너뛰고 안전신문고에서 다시 불러올 수 있어요.」
/// 같은 첫 실행 안내를 쓰지 않는다.
String restoreFailureMessage(
  ServerRestoreErrorKind kind, {
  bool isFresh = true,
}) => switch (kind) {
  ServerRestoreErrorKind.purgeInProgress =>
    '이전 삭제 요청을 정리하는 중이에요. 잠시 뒤 다시 시도해 주세요.',
  ServerRestoreErrorKind.accountUnavailable =>
    '이용이 제한된 계정이라 서버 백업을 받아올 수 없어요.',
  ServerRestoreErrorKind.datasetMismatch =>
    '안전신문고 아이디와 연결된 카카오 계정이 맞지 않아 받아올 수 없어요.',
  ServerRestoreErrorKind.serviceUnavailable => isFresh
      ? '지금은 서버에서 받아올 수 없어요. 건너뛰고 안전신문고에서 다시 불러올 수 있어요.'
      : '지금은 서버 백업을 받아올 수 없어요. 잠시 뒤 다시 시도해 주세요.',
  ServerRestoreErrorKind.authRequired || ServerRestoreErrorKind.kakaoRequired =>
    '카카오 계정을 다시 확인해야 서버 백업을 받아올 수 있어요.',
  ServerRestoreErrorKind.rateLimited =>
    '요청이 너무 많았어요. 잠시 뒤 다시 시도해 주세요.',
  ServerRestoreErrorKind.corruptPayload =>
    '받은 자료가 올바르지 않아 복원을 멈췄어요. 휴대폰의 자료는 그대로예요.',
  ServerRestoreErrorKind.concurrentWrite =>
    '복원하는 동안 휴대폰 자료가 바뀌어 복원을 멈췄어요. 휴대폰의 자료는 그대로예요.',
  ServerRestoreErrorKind.sharedStorePresent =>
    '이 휴대폰에는 이미 공유 자료가 있어 서버 복원을 할 수 없어요.',
  ServerRestoreErrorKind.invalidCursor ||
  ServerRestoreErrorKind.invalidRequest ||
  ServerRestoreErrorKind.originForbidden =>
    '서버 복원 요청을 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.',
  ServerRestoreErrorKind.cancelled => '서버 복원을 취소했어요.',
  ServerRestoreErrorKind.notConfigured => isFresh
      ? '지금은 서버 복원을 쓸 수 없어요. 건너뛰고 안전신문고에서 다시 불러올 수 있어요.'
      : '지금은 서버 복원을 쓸 수 없어요.',
  ServerRestoreErrorKind.unsentCountUnavailable =>
    '아직 서버에 보내지 않은 신고 수를 확인할 수 없어 덮어쓰기를 멈췄어요. 지도 탭의 「지도에 자료 공유하기」 화면에서 카카오 계정을 확인한 뒤 다시 시도해 주세요.',
};

class ServerRestoreNonce {
  const ServerRestoreNonce({
    required this.nonce,
    required this.expiresAt,
    required this.serverTime,
  });

  final String nonce;
  final DateTime expiresAt;
  final DateTime serverTime;
}

class ServerRestoreRaw {
  const ServerRestoreRaw({
    required this.body,
    required this.sha256,
    required this.size,
    required this.fetchedAt,
    required this.source,
  });

  final String body;
  final String sha256;
  final int size;
  final String fetchedAt;
  final String source;
}

class ServerRestoreItem {
  const ServerRestoreItem({
    required this.sourceReportId,
    required this.reportNumber,
    required this.capturedAt,
    required this.raw,
    required this.supplement,
    required this.supplementSha256,
  });

  final String sourceReportId;
  final String? reportNumber;
  final String capturedAt;
  final ServerRestoreRaw raw;
  final Map<String, Object?> supplement;
  final String supplementSha256;
}

class ServerRestorePage {
  const ServerRestorePage({
    required this.total,
    required this.items,
    required this.nextCursor,
    required this.restoreToken,
    required this.restoreTokenExpiresAt,
    required this.serverTime,
  });

  final int total;
  final List<ServerRestoreItem> items;
  final String? nextCursor;
  final String restoreToken;
  final DateTime restoreTokenExpiresAt;
  final DateTime serverTime;
}

/// 서버 복원 HTTP 클라이언트. 인증 순서(서버 `/nonce` → 카카오 로그인 → `/reports`)는
/// 호출자가 지키고, 이 클래스는 한 페이지씩 계약 그대로 주고받는다.
///
/// 로그를 남기지 않는다(원문·차량번호·신고번호·카카오 번호·토큰·nonce·dataset_key).
class ServerRestoreClient {
  ServerRestoreClient({
    required Uri origin,
    http.Client? client,
    this.timeout = const Duration(seconds: 40),
    this.pageSize = 100,
  }) : _origin = origin,
       _client = client;

  final Uri _origin;
  final http.Client? _client;
  final Duration timeout;
  final int pageSize;

  static final _datasetKey = RegExp(r'^[0-9a-f]{64}$');
  static final _sha256 = RegExp(r'^[0-9a-f]{64}$');

  /// 빌드 설정의 커뮤니티 서버 주소로 만든다. 설정이 없으면 null.
  static ServerRestoreClient? configured({http.Client? client}) {
    final config = CommunityAuthConfig.fromEnvironment;
    if (!config.isConfigured) return null;
    return ServerRestoreClient(origin: Uri.parse(config.supabaseUrl), client: client);
  }

  Uri _endpoint(String route) => Uri.parse(
    '${_origin.toString().replaceFirst(RegExp(r'/+$'), '')}'
    '/functions/v1/community-restore/$route',
  );

  Future<http.Response> _post(Uri uri, Map<String, Object?> body, {Map<String, String> headers = const {}}) async {
    final owned = _client == null ? http.Client() : null;
    final client = _client ?? owned!;
    try {
      return await client
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json',
              'Accept': 'application/json',
              'Accept-Encoding': 'gzip',
              ...headers,
            },
            body: jsonEncode(body),
          )
          .timeout(timeout);
    } on SocketException {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.serviceUnavailable);
    } on TimeoutException {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.serviceUnavailable);
    } on HttpException {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.serviceUnavailable);
    } on http.ClientException {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.serviceUnavailable);
    } finally {
      owned?.close();
    }
  }

  /// 1회용 nonce. 서버가 저장하고 5분 뒤 만료한다.
  Future<ServerRestoreNonce> requestNonce() async {
    final response = await _post(_endpoint('nonce'), const {});
    if (response.statusCode != 200) throw _failure(response);
    final body = _decode(response);
    final nonce = body['nonce'];
    if (body['protocol'] != 1 || nonce is! String || nonce.isEmpty) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
    return ServerRestoreNonce(
      nonce: nonce,
      expiresAt: _time(body['expires_at']),
      serverTime: _time(body['server_time']),
    );
  }

  /// 한 페이지. 첫 페이지(`cursor == null`)는 카카오 OIDC `id_token`, 후속 페이지는
  /// 서버가 발급한 `restore_token` 으로 인증한다. 둘 다 메모리에만 둔다.
  Future<ServerRestorePage> fetchPage({
    required String datasetKey,
    required String? cursor,
    String? idToken,
    String? restoreToken,
    bool forceOidc = false,
  }) async {
    if (!_datasetKey.hasMatch(datasetKey)) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.invalidRequest);
    }
    final pageSizeValue = pageSize.clamp(1, 200);
    final first = cursor == null || forceOidc;
    final bearer = (first ? idToken : restoreToken)?.trim() ?? '';
    if (bearer.isEmpty) {
      throw ServerRestoreFailure(
        first
            ? ServerRestoreErrorKind.kakaoRequired
            : ServerRestoreErrorKind.authRequired,
      );
    }
    final response = await _post(
      _endpoint('reports'),
      {
        'protocol': 1,
        'dataset_key': datasetKey,
        'cursor': cursor,
        'page_size': pageSizeValue,
      },
      headers: {
        'Authorization': 'Bearer $bearer',
        'X-Restore-Auth': first ? 'kakao-oidc' : 'restore-token',
      },
    );
    if (response.statusCode != 200) throw _failure(response);
    return _page(_decode(response));
  }

  ServerRestorePage _page(Map<String, Object?> body) {
    final total = body['total'];
    final items = body['items'];
    final next = body['next_cursor'];
    final restoreToken = body['restore_token'];
    if (body['protocol'] != 1 ||
        total is! int ||
        total < 0 ||
        items is! List ||
        (next != null && next is! String) ||
        restoreToken is! String ||
        restoreToken.isEmpty) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
    final parsed = <ServerRestoreItem>[];
    for (final raw in items) {
      if (raw is! Map) {
        throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
      }
      parsed.add(_item(Map<String, Object?>.from(raw)));
    }
    return ServerRestorePage(
      total: total,
      items: parsed,
      nextCursor: next as String?,
      restoreToken: restoreToken,
      restoreTokenExpiresAt: _time(body['restore_token_expires_at']),
      serverTime: _time(body['server_time']),
    );
  }

  ServerRestoreItem _item(Map<String, Object?> raw) {
    final source = raw['source_report_id'];
    final reportNumber = raw['report_number'];
    final capturedAt = raw['captured_at'];
    final rawBody = raw['raw'];
    final supplement = raw['supplement'];
    final supplementSha = raw['supplement_sha256'];
    if (source is! String ||
        source.isEmpty ||
        (reportNumber != null && reportNumber is! String) ||
        capturedAt is! String ||
        rawBody is! Map ||
        supplement is! Map ||
        supplementSha is! String ||
        !_sha256.hasMatch(supplementSha)) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
    final body = rawBody['body'];
    final sha = rawBody['sha256'];
    final size = rawBody['size'];
    final fetchedAt = rawBody['fetched_at'];
    final sourceName = rawBody['source'];
    if (body is! String ||
        sha is! String ||
        !_sha256.hasMatch(sha) ||
        size is! int ||
        size < 1 ||
        fetchedAt is! String ||
        sourceName is! String) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
    return ServerRestoreItem(
      sourceReportId: source,
      reportNumber: reportNumber as String?,
      capturedAt: capturedAt,
      raw: ServerRestoreRaw(
        body: body,
        sha256: sha,
        size: size,
        fetchedAt: fetchedAt,
        source: sourceName,
      ),
      supplement: Map<String, Object?>.from(supplement),
      supplementSha256: supplementSha,
    );
  }

  ServerRestoreFailure _failure(http.Response response) {
    final retry = _retryAfter(response.headers['retry-after']);
    String? code;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map && decoded['error'] is String) {
        code = decoded['error'] as String;
      }
    } on FormatException {
      code = null;
    }
    final kind = switch (code) {
      'invalid_request' => ServerRestoreErrorKind.invalidRequest,
      'invalid_cursor' => ServerRestoreErrorKind.invalidCursor,
      'auth_required' => ServerRestoreErrorKind.authRequired,
      'kakao_required' => ServerRestoreErrorKind.kakaoRequired,
      'account_unavailable' => ServerRestoreErrorKind.accountUnavailable,
      'origin_forbidden' => ServerRestoreErrorKind.originForbidden,
      'dataset_mismatch' => ServerRestoreErrorKind.datasetMismatch,
      'rate_limited' => ServerRestoreErrorKind.rateLimited,
      'purge_in_progress' => ServerRestoreErrorKind.purgeInProgress,
      'service_unavailable' => ServerRestoreErrorKind.serviceUnavailable,
      // F8-4: 요청 자체가 잘못된 계약 오류는 재시도 대상이 아니다.
      'method_not_allowed' ||
      'payload_too_large' ||
      'unsupported_media_type' => ServerRestoreErrorKind.invalidRequest,
      _ => switch (response.statusCode) {
        400 => ServerRestoreErrorKind.invalidRequest,
        401 => ServerRestoreErrorKind.authRequired,
        403 => ServerRestoreErrorKind.kakaoRequired,
        405 ||
        413 ||
        415 => ServerRestoreErrorKind.invalidRequest,
        409 => ServerRestoreErrorKind.datasetMismatch,
        429 => ServerRestoreErrorKind.rateLimited,
        503 => ServerRestoreErrorKind.serviceUnavailable,
        _ => ServerRestoreErrorKind.serviceUnavailable,
      },
    };
    return ServerRestoreFailure(
      kind,
      retryAfter: retry,
      httpStatus: response.statusCode,
    );
  }

  Duration? _retryAfter(String? value) {
    final seconds = int.tryParse(value?.trim() ?? '');
    return seconds == null || seconds < 0 || seconds > 3600
        ? null
        : Duration(seconds: seconds);
  }

  Map<String, Object?> _decode(http.Response response) {
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) return Map<String, Object?>.from(decoded);
    } on FormatException {
      // 아래에서 corruptPayload 로 닫는다.
    }
    throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
  }

  DateTime _time(Object? value) {
    final parsed = value is String ? DateTime.tryParse(value) : null;
    if (parsed == null) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
    return parsed.toUtc();
  }
}
