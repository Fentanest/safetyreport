import 'package:package_info_plus/package_info_plus.dart';

class ServerContract {
  static const protocolVersion = 3;
  static String productVersion = '';

  static Future<void> loadProductVersion() async {
    if (productVersion.isNotEmpty) return;
    final info = await PackageInfo.fromPlatform();
    productVersion = '${info.version}+${info.buildNumber}';
  }

  static const apiPrefix = '/api/v1';
  static const apiKeyHeader = 'X-API-Key';
  static const wsEventsPath = '/ws/events';
  static const wsApiKeyQuery = 'api_key';

  static const reportSearchCapability = 'report_search_v1';
  static const reportSearchVersion = 1;
  static const reportSearchIdentityCapability = 'report_search_identity_v1';

  /// 법규 검색 v2(2026-10-16, 서버가 하위호환으로 추가): 서버가 저장 법규를 개별 키로 정규화해 검색하고
  /// 검색 필터 `lawExact` 를 받는다. 이 신호가 없는 서버(v3.3.0 이하)는 법규를 저장값 완전 일치로만 보므로
  /// 앱은 정규화한 키 대신 저장 원문 값을 보내고 `lawExact` 를 보내지 않는다(모르는 키는 400).
  static const lawSearchCapability = 'law_search_v2';
  static const lawSearchVersion = 2;

  /// 원본 응답 보기(2026-10-17, 명세 4절, 추가만): 서버가 `GET /api/v1/reports/{id}/raw-detail`
  /// (API 키 인증 → `{id, fetched_at, source, raw_sha256, json}`, 없음 404, 손상 409)을
  /// 알리는 신호. 이 신호가 없는 구서버에는 Client 모드에서 원본 보기 동작을 보이지 않는다.
  static const rawDetailCapability = 'raw_detail_v1';
  static const rawDetailVersion = 1;

  static bool supportsReportSearchIdentity(Map<dynamic, dynamic> appConfig) =>
      (appConfig['capabilities'] as List? ?? const []).contains(
        reportSearchIdentityCapability,
      );

  static bool supportsLawSearch(Map<dynamic, dynamic> appConfig) =>
      (appConfig['capabilities'] as List? ?? const []).contains(
        lawSearchCapability,
      ) &&
      appConfig['law_search_version'] == lawSearchVersion;

  static bool supportsRawDetail(Map<dynamic, dynamic> appConfig) =>
      (appConfig['capabilities'] as List? ?? const []).contains(
        rawDetailCapability,
      ) &&
      appConfig['raw_detail_version'] == rawDetailVersion;

  static const summaryPath = '$apiPrefix/summary';
  static const filesPath = '$apiPrefix/files';
  static const statsPath = '$apiPrefix/stats';
  static const statsOverviewPath = '$apiPrefix/stats/overview';
  static const statsMapPath = '$apiPrefix/stats/map';
  static const statsMapPointsPath = '$apiPrefix/stats/map/points';
  static const statsMapMissingPath = '$apiPrefix/stats/map/missing';
  static const statsMapProgressPath = '$apiPrefix/stats/map/progress';
  static const maintenanceStatusPath = '$apiPrefix/maintenance/status';
  static const watchlistPath = '$apiPrefix/watchlist';
  static const duplicateGroupsPath = '$apiPrefix/duplicates/groups';
  static const editorSchemaPath = '$apiPrefix/editor/schema';
  // request_id 로 재전송에 안전한(idempotent) 새 경로. 이 경로가 없는(404) 구서버는
  // [crawlEnqueuePath](request_id 없음, 재전송하면 다시 접수될 수 있음)로 대신 받는다 —
  // `notification_background.dart` 의 `drainClientNotifications`/`_sendClientNotification` 참고
  // (2026-10 redroid 실측: 운영 PC 서버에 이 경로가 없어 Doze 중에도 3회 모두 404).
  static const crawlNotificationPath = '$apiPrefix/crawl/notification';
  static const crawlEnqueuePath = '$apiPrefix/crawl/enqueue';
  static const crawlStatusPath = '$apiPrefix/crawl/status';
  static const crawlDonePath = '$apiPrefix/crawl/done';
  static const crawlResultsPath = '$apiPrefix/crawl/results';
  static const crawlConfigPath = '$apiPrefix/crawl/config';
  static const crawlStartPath = '$apiPrefix/crawl/start';
  static const crawlKillPath = '$apiPrefix/crawl/kill';
  static const appConfigPath = '$apiPrefix/app/config';
  static const settingsDbPath = '$apiPrefix/settings/db';
  static const settingsDbUploadPath = '$apiPrefix/settings/db/upload';
  static const settingsPath = '$apiPrefix/settings';
  static const ratingStartPath = '$apiPrefix/rating/start';
  static const filesDownloadPath = '$apiPrefix/files/download';
  static const filesMultiDownloadPath = '$apiPrefix/files/download-multi';
  static const filesDeleteMultiPath = '$apiPrefix/files/delete-multi';
  static const serverVersionPath = '$apiPrefix/server/version';
  static const sunwiPayloadPath = '$apiPrefix/sunwi/payload';

  // 서버의 커뮤니티 계정(서버가 인증·세션 주인, 폰은 토큰을 받지 않음). capability `community_account`.
  static const communityAuthStatusPath = '$apiPrefix/community-auth/status';
  static const communityAuthStartPath = '$apiPrefix/community-auth/start';
  static const communityAuthConfirmPath = '$apiPrefix/community-auth/confirm';
  static const communityAuthCancelPath = '$apiPrefix/community-auth/cancel';
  // 2026-09-27: 서버 `/api/v1/community-auth/disconnect` 는 없앴다(카카오 로그인 필수, 사용자 결정: 경로 삭제).
  static const communityAccountCapability = 'community_account';

  // 커뮤니티 게이트·초기화 (서버 job 제어, Client 모드).
  // 민감 제어(초기화 시작·수동 업로드)는 `X-Community-User-Token`(폰 access token)으로
  // 서버가 GoTrue `/user` 로 검증해 서버 연결 사용자와 같을 때만 허용한다.
  static const communityUserTokenHeader = 'X-Community-User-Token';
  static const communityGatePath = '$apiPrefix/community/gate';
  static const communityRebuildPath = '$apiPrefix/community/rebuild';
  static const communityRebuildStartPath = '$apiPrefix/community/rebuild/start';
  static const communityRebuildResumePath =
      '$apiPrefix/community/rebuild/resume';

  static String normalizeBaseUrl(String baseUrl) =>
      baseUrl.trim().replaceFirst(RegExp(r'/+$'), '');

  static String reportsPath(String category) => '$apiPrefix/reports/$category';
  static String rawDetailPath(String reportId) =>
      '$apiPrefix/reports/${Uri.encodeComponent(reportId)}/raw-detail';
  static String duplicateGroupPath(String groupId) =>
      '$duplicateGroupsPath/$groupId';
  static String editorRecordPath(String category, String recordId) =>
      '$apiPrefix/editor/$category/$recordId';

  static String sunwiExportPath(String kind) => '$apiPrefix/sunwi/export/$kind';

  static Uri apiUri(
    String baseUrl,
    String path, {
    Map<String, String>? queryParameters,
  }) {
    final normalized = normalizeBaseUrl(baseUrl);
    return Uri.parse('$normalized$path').replace(
      queryParameters: queryParameters == null || queryParameters.isEmpty
          ? null
          : queryParameters,
    );
  }

  // 5분류(스키마 6, 2026-10-11) 지원 신호. 서버 `core/utils/taxonomy_compat.py` 가 이 헤더(또는 WS 의 taxonomy=5
  // 쿼리)가 없으면 응답의 safety·living 을 other 로 접어 보낸다. 구서버는 이 헤더를 모르고 그냥 무시한다
  // (`/server/version` 의 `report_taxonomy` 로 서버 지원 여부를 따로 확인한다 — ServerVersionInfo.reportTaxonomy).
  static const taxonomyHeader = 'X-SR-Taxonomy';
  static const taxonomyVersion = '5';

  static Map<String, String> apiHeaders(
    String apiKey, {
    bool includeJsonContentType = true,
  }) {
    final headers = <String, String>{
      apiKeyHeader: apiKey,
      'X-SafetyReport-Client': 'mobile',
      'X-SafetyReport-Version': productVersion,
      'X-SafetyReport-Protocol': '$protocolVersion',
      taxonomyHeader: taxonomyVersion,
    };
    if (includeJsonContentType) {
      headers['Content-Type'] = 'application/json';
    }
    return headers;
  }

  static Uri wsBaseUri(String baseUrl) {
    final uri = Uri.parse(normalizeBaseUrl(baseUrl));
    final scheme = uri.scheme == 'https' ? 'wss' : 'ws';
    return Uri(
      scheme: scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      pathSegments: uri.pathSegments,
    );
  }

  static Uri wsEventsUri(String baseUrl, String apiKey) =>
      wsClientUri(baseUrl, apiKey, wsEventsPath);

  static Uri wsClientUri(String baseUrl, String apiKey, String path) {
    final base = wsBaseUri(baseUrl);
    return base.replace(
      pathSegments: [...base.pathSegments, ...Uri.parse(path).pathSegments],
      queryParameters: {
        wsApiKeyQuery: apiKey,
        'client_type': 'mobile',
        'client_version': productVersion,
        'client_protocol': '$protocolVersion',
        // 5분류 지원 신호(services/ws_manager.py: query_params['taxonomy'] != '5' 면 브로드캐스트를 3분류로 접는다).
        'taxonomy': taxonomyVersion,
      },
    );
  }
}
