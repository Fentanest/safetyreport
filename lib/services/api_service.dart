import 'server_error_message.dart';
import '../community/client_server_consent.dart';
import 'client_compatibility.dart';
import 'performance_trace.dart';
import 'server_connection_service.dart';
import 'app_prefs_keys.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'dart:math';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'file_storage.dart';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart' show debugPrint;

import '../models/report.dart';
import '../models/report_filter.dart';
import '../models/report_map.dart';
import '../models/duplicate_group.dart';
import '../models/file_item.dart';
import '../models/agency_stats.dart';
import '../models/sunwi.dart';
import 'network_retry_config.dart';
import 'network_request_exception.dart';
import 'server_contract.dart';
import 'map_pin_basis.dart';
import '../models/stats_overview.dart';
import 'report_category.dart' as report_category;

/// 상태를 분류에 쓰는 호출부도 사용자 문구를 해석하지 않게 한다.
class ApiHttpException implements Exception, UserFacingError {
  const ApiHttpException(this.message, {required this.httpStatus});
  final String message;
  @override
  final int httpStatus;
  @override
  String get userMessage => message;
  @override
  String toString() => httpStatusMessage(message, httpStatus);
}

class ApiFeatureUnavailableException implements Exception {
  final String message;

  const ApiFeatureUnavailableException(this.message, {this.httpStatus});
  final int? httpStatus;

  @override
  String toString() => httpStatusMessage(message, httpStatus);
}

class DownloadedFilePayload {
  final String filename;
  final Uint8List bytes;

  const DownloadedFilePayload({required this.filename, required this.bytes});
}

class DeleteFilesResult {
  final int deletedCount;
  final List<String> errors;

  const DeleteFilesResult({required this.deletedCount, required this.errors});
}

/// DB 다운로드 진행: 받은 바이트, 전체 크기(서버가 알려 주지 않으면 null).
typedef DownloadProgress = void Function(int received, int? total);

/// 진행 중인 DB 다운로드를 끊는다(취소 버튼). 요청을 실제로 닫는다.
class DownloadCancel {
  http.Client? _client;
  bool _cancelled = false;
  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    _client?.close();
  }
}

/// 사용자가 DB 다운로드를 취소함.
class DownloadCancelled implements Exception {
  const DownloadCancelled();

  @override
  String toString() => 'DB 받기를 취소했어요.';
}

/// 신고 상세 원본 1건(2026-10-17, 명세 4절 — 서버 `GET /api/v1/reports/{id}/raw-detail`).
/// `json` 은 신고자 키 5개가 이미 빠진 저장 원본 그대로(객체)다.
class RawDetailPayload {
  final String id;
  final String fetchedAt;
  final String source;
  final String sha256;
  final Map<String, dynamic> json;

  const RawDetailPayload({
    required this.id,
    required this.fetchedAt,
    required this.source,
    required this.sha256,
    required this.json,
  });
}

/// 원본 없음(404 `{error: "raw_detail_missing"}`, ID 이탈 포함).
class RawDetailMissing implements Exception {
  const RawDetailMissing([this.httpStatus]);
  final int? httpStatus;

  @override
  String toString() =>
      httpStatusMessage('아직 저장된 원본이 없어요. DB 최적화가 끝나면 채워져요.', httpStatus);
}

/// 저장 원본 손상(409 `{error: "raw_detail_corrupt"}`).
class RawDetailCorrupt implements Exception {
  const RawDetailCorrupt([this.httpStatus]);
  final int? httpStatus;

  @override
  String toString() => httpStatusMessage('저장된 원본이 손상됐어요.', httpStatus);
}

class ApiService {
  final String baseUrl;
  final String apiKey;

  ApiService({required this.baseUrl, required this.apiKey});

  Map<String, String> get _headers => ServerContract.apiHeaders(apiKey);

  Future<http.Response> _sendWithRetry(
    Future<http.Response> Function(http.Client) request, {
    bool retry = true,
    Duration timeout = const Duration(seconds: 20),
    bool Function()? isCancelled,
  }) async {
    void checkCancelled() {
      if (isCancelled?.call() == true) throw const QueryCancelled();
    }

    checkCancelled();
    await ClientCompatibility.ensure(baseUrl, apiKey);
    checkCancelled();
    Object? lastError;
    final attempts = retry ? mobileMaxRetryAttempts : 1;
    for (var attempt = 1; attempt <= attempts; attempt++) {
      checkCancelled();
      final owned = http.Client();
      final cancelled = Completer<http.Response>();
      final poll = isCancelled == null
          ? null
          : Timer.periodic(const Duration(milliseconds: 50), (_) {
              if (isCancelled() && !cancelled.isCompleted) {
                owned.close();
                cancelled.completeError(const QueryCancelled());
              }
            });
      try {
        final networkTimer = Stopwatch()..start();
        final response = await Future.any([
          request(owned),
          cancelled.future,
        ]).timeout(timeout);
        checkCancelled();
        PerformanceTrace.record('client.http_request_and_buffer', networkTimer);
        if (response.statusCode == 403) {
          try {
            final body = jsonDecode(response.body);
            if (body is Map &&
                (body['code'] == 'COMMUNITY_ONBOARDING_REQUIRED' ||
                    body['detail'] == 'COMMUNITY_ONBOARDING_REQUIRED')) {
              ClientServerConsent.rejected(baseUrl, apiKey);
            }
          } catch (_) {}
        }
        if (response.statusCode == 409) {
          final message = ServerConnectionService.upgradeMessage(response.body);
          if (message != null) {
            ClientCompatibility.reject(
              baseUrl,
              apiKey,
              httpStatusMessage(message, response.statusCode),
            );
          }
        }
        return response;
      } on SocketException catch (e) {
        lastError = e;
      } on http.ClientException catch (e) {
        lastError = e;
      } on TimeoutException catch (e) {
        lastError = e;
      } finally {
        poll?.cancel();
        owned.close();
      }
      if (attempt < attempts) {
        await Future.delayed(const Duration(seconds: mobileRetryDelaySeconds));
      }
    }
    debugPrint('[api] request_retry_exhausted: $lastError');
    throw NetworkRequestException(
      '네트워크 연결 문제로 $attempts번 시도했지만 연결하지 못했어요. 인터넷 연결을 확인하고 다시 시도해 주세요.',
      cause: lastError,
    );
  }

  Future<http.StreamedResponse> _sendMultipartWithRetry(
    Uri uri,
    String filePath,
  ) async {
    await ClientCompatibility.ensure(baseUrl, apiKey);
    Object? lastError;
    for (var attempt = 1; attempt <= mobileMaxRetryAttempts; attempt++) {
      try {
        final req = http.MultipartRequest('POST', uri);
        req.headers.addAll(
          ServerContract.apiHeaders(apiKey, includeJsonContentType: false),
        );
        req.files.add(await http.MultipartFile.fromPath('file', filePath));
        final response = await req.send().timeout(const Duration(minutes: 5));
        if (response.statusCode == 409) {
          final body = await http.Response.fromStream(response);
          final message = ServerConnectionService.upgradeMessage(body.body);
          if (message != null) {
            ClientCompatibility.reject(
              baseUrl,
              apiKey,
              httpStatusMessage(message, response.statusCode),
            );
          }
          return http.StreamedResponse(
            Stream.value(body.bodyBytes),
            body.statusCode,
            headers: body.headers,
          );
        }
        return response;
      } on SocketException catch (e) {
        lastError = e;
      } on http.ClientException catch (e) {
        lastError = e;
      } on TimeoutException catch (e) {
        lastError = e;
      }
      if (attempt < mobileMaxRetryAttempts) {
        await Future.delayed(const Duration(seconds: mobileRetryDelaySeconds));
      }
    }
    debugPrint('[api] multipart_retry_exhausted: $lastError');
    throw NetworkRequestException(
      '네트워크 연결 문제로 자료를 보내지 못했어요. 인터넷 연결을 확인하고 다시 시도해 주세요.',
      cause: lastError,
    );
  }

  String _filenameFromResponse(
    http.Response response, {
    required String fallback,
  }) {
    final contentDisposition = response.headers['content-disposition'];
    if (contentDisposition == null || contentDisposition.isEmpty) {
      return fallback;
    }
    final match = RegExp(
      r'filename=\"?([^\";]+)\"?',
    ).firstMatch(contentDisposition);
    if (match == null) return fallback;
    return Uri.decodeComponent(match.group(1) ?? fallback);
  }

  dynamic _decodeResponse(http.Response response) {
    final body = PerformanceTrace.sync(
      'client.http_body_utf8',
      () => utf8.decode(response.bodyBytes),
    );
    return PerformanceTrace.sync('client.json_decode', () => jsonDecode(body));
  }

  Future<DashboardStats> getSummary() async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.summaryPath),
        headers: _headers,
      ),
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response);
      return PerformanceTrace.sync(
        'client.report_objects',
        () => DashboardStats.fromJson(json['data']),
      );
    } else {
      throw Exception(httpStatusMessage('요약을 불러오지 못했어요.', response.statusCode));
    }
  }

  Future<({List<Report> reports, int total})> getReportsPage(
    String category, {
    int offset = 0,
    int limit = 200,
    String dedupe = 'canonical',
    ReportFilter? searchFilter,
    bool Function()? isCancelled,
  }) async {
    if ((!report_category.categories.contains(category) &&
            !(searchFilter != null && category == 'all')) ||
        offset < 0 ||
        limit < 1 ||
        limit > 200) {
      throw ArgumentError('잘못된 페이지');
    }
    final uri = ServerContract.apiUri(
      baseUrl,
      '${ServerContract.reportsPath(category)}/${searchFilter == null ? 'page' : 'search'}',
      queryParameters: {
        'offset': '$offset',
        'limit': '$limit',
        'dedupe': dedupe,
        if (searchFilter != null) ...{
          'search_version': '${ServerContract.reportSearchVersion}',
          'filter': jsonEncode(searchFilter.toSearchJson()),
        },
      },
    );
    final response = await _sendWithRetry(
      (client) => client.get(uri, headers: _headers),
      isCancelled: isCancelled,
    );
    if (isCancelled?.call() == true) throw const QueryCancelled();
    if (response.statusCode == 404 && searchFilter == null) {
      throw ApiFeatureUnavailableException(
        '앱을 최신 버전으로 업데이트하고 목록을 다시 열어 주세요.',
        httpStatus: response.statusCode,
      );
    }
    if (response.statusCode != 200) {
      throw ApiHttpException(
        '페이지를 불러오지 못했어요.',
        httpStatus: response.statusCode,
      );
    }
    final body = _decodeResponse(response) as Map;
    if (searchFilter != null &&
        (body['search_version'] != ServerContract.reportSearchVersion ||
            body['category'] != category ||
            body['offset'] != offset ||
            body['limit'] != limit ||
            body['dedupe_mode'] != dedupe ||
            body['filter'] is! Map ||
            searchFilter.toSearchJson().entries.any(
              (e) =>
                  jsonEncode((body['filter'] as Map)[e.key]) !=
                  jsonEncode(e.value),
            ))) {
      throw const FormatException('검색 계약과 다른 서버 응답');
    }
    final data = body['data'] as List;
    if (data.length > limit || body['total'] is! int) {
      throw const FormatException('페이지 계약과 다른 서버 응답');
    }
    return (
      reports: PerformanceTrace.sync(
        'client.report_objects',
        () => data
            .map(
              (r) => Report.fromJson({
                ...Map<String, dynamic>.from(r as Map),
                if (category != 'all') 'category': category,
              }),
            )
            .toList(),
      ),
      total: body['total'] as int,
    );
  }

  Future<List<Report>> getReports(String category, {String? dedupe}) async {
    final uri = ServerContract.apiUri(
      baseUrl,
      ServerContract.reportsPath(category),
      queryParameters: (dedupe == null || dedupe.isEmpty)
          ? null
          : {'dedupe': dedupe},
    );
    final response = await _sendWithRetry(
      (client) => client.get(uri, headers: _headers),
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response);
      var list = json['data'] as List? ?? [];
      final fallbackCategory = report_category.categories.contains(category)
          ? category
          : '';
      return list.map((item) {
        final data = Map<String, dynamic>.from(item as Map);
        final currentCategory = data['category']?.toString().trim() ?? '';
        if (fallbackCategory.isNotEmpty && currentCategory.isEmpty) {
          data['category'] = fallbackCategory;
        }
        return Report.fromJson(data);
      }).toList();
    } else {
      throw Exception(
        httpStatusMessage('신고 목록을 불러오지 못했어요.', response.statusCode),
      );
    }
  }

  Future<List<DuplicateGroup>> getDuplicateGroups({String? status}) async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(
          baseUrl,
          ServerContract.duplicateGroupsPath,
          queryParameters: status == null || status.isEmpty
              ? null
              : {'status': status},
        ),
        headers: _headers,
      ),
    );
    if (response.statusCode == 404) {
      throw ApiFeatureUnavailableException(
        appUpdateRequiredMessage,
        httpStatus: response.statusCode,
      );
    }
    if (response.statusCode != 200) {
      throw Exception(
        httpStatusMessage('중복 신고 묶음을 불러오지 못했어요.', response.statusCode),
      );
    }
    final json = _decodeResponse(response) as Map<String, dynamic>;
    final list = json['data'] as List? ?? const [];
    return list
        .map(
          (item) =>
              DuplicateGroup.fromJson(Map<String, dynamic>.from(item as Map)),
        )
        .toList();
  }

  Future<void> updateDuplicateGroup(
    String groupId, {
    String? representativeId,
    String? duplicateStatus,
    String? representativeMode,
    String? note,
  }) async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(
          baseUrl,
          ServerContract.duplicateGroupPath(groupId),
        ),
        headers: _headers,
        body: jsonEncode({
          'representative_id': ?representativeId,
          'duplicate_status': ?duplicateStatus,
          'representative_mode': ?representativeMode,
          'note': ?note,
        }),
      ),
    );
    if (response.statusCode != 200) {
      throw Exception(
        httpStatusMessage('중복 신고 묶음을 저장하지 못했어요.', response.statusCode),
      );
    }
  }

  Future<Map<String, dynamic>> getEditorSchema() async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.editorSchemaPath),
        headers: _headers,
      ),
    );
    if (response.statusCode == 404) {
      throw ApiFeatureUnavailableException(
        appUpdateRequiredMessage,
        httpStatus: response.statusCode,
      );
    }
    if (response.statusCode != 200) {
      throw Exception(
        httpStatusMessage('수정할 수 있는 항목을 불러오지 못했어요.', response.statusCode),
      );
    }
    final json = _decodeResponse(response) as Map<String, dynamic>;
    return Map<String, dynamic>.from(json['data'] as Map);
  }

  Future<Map<String, dynamic>> getEditableRecord(
    String category,
    String recordId,
  ) async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(
          baseUrl,
          ServerContract.editorRecordPath(category, recordId),
        ),
        headers: _headers,
      ),
    );
    if (response.statusCode == 404) {
      throw ApiFeatureUnavailableException(
        appUpdateRequiredMessage,
        httpStatus: response.statusCode,
      );
    }
    if (response.statusCode != 200) {
      throw Exception(
        httpStatusMessage('수정할 신고를 불러오지 못했어요.', response.statusCode),
      );
    }
    final json = _decodeResponse(response) as Map<String, dynamic>;
    return Map<String, dynamic>.from(json['data'] as Map);
  }

  Future<void> saveEditableRecord(
    String category,
    String recordId,
    Map<String, dynamic> values,
  ) async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(
          baseUrl,
          ServerContract.editorRecordPath(category, recordId),
        ),
        headers: _headers,
        body: jsonEncode({'values': values}),
      ),
    );
    if (response.statusCode == 404) {
      throw ApiFeatureUnavailableException(
        appUpdateRequiredMessage,
        httpStatus: response.statusCode,
      );
    }
    if (response.statusCode != 200) {
      throw Exception(
        httpStatusMessage('수정 내용을 저장하지 못했어요.', response.statusCode),
      );
    }
  }

  Future<List<FileItem>> getFiles(String path) async {
    final uri = ServerContract.apiUri(
      baseUrl,
      ServerContract.filesPath,
      queryParameters: path.isNotEmpty ? {'path': path} : null,
    );
    final response = await _sendWithRetry(
      (client) => client.get(uri, headers: _headers),
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response);
      final list = json['data'] as List? ?? [];
      return list.map((i) => FileItem.fromJson(i)).toList();
    } else {
      throw Exception(
        httpStatusMessage('파일 목록을 불러오지 못했어요.', response.statusCode),
      );
    }
  }

  Future<DownloadedFilePayload> downloadFile(String path) async {
    final uri = ServerContract.apiUri(
      baseUrl,
      ServerContract.filesDownloadPath,
      queryParameters: {'path': path},
    );
    final response = await _sendWithRetry(
      (client) => client.get(
        uri,
        headers: ServerContract.apiHeaders(
          apiKey,
          includeJsonContentType: false,
        ),
      ),
      timeout: const Duration(minutes: 2),
    );
    if (response.statusCode == 404) {
      throw ApiFeatureUnavailableException(
        appUpdateRequiredMessage,
        httpStatus: response.statusCode,
      );
    }
    if (response.statusCode != 200) {
      throw Exception(httpStatusMessage('파일을 받지 못했어요.', response.statusCode));
    }
    return DownloadedFilePayload(
      filename: _filenameFromResponse(response, fallback: path.split('/').last),
      bytes: response.bodyBytes,
    );
  }

  Future<DownloadedFilePayload> downloadFilesArchive(List<String> paths) async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(baseUrl, ServerContract.filesMultiDownloadPath),
        headers: _headers,
        body: jsonEncode({'paths': paths}),
      ),
      timeout: const Duration(minutes: 2),
    );
    if (response.statusCode == 404) {
      throw ApiFeatureUnavailableException(
        appUpdateRequiredMessage,
        httpStatus: response.statusCode,
      );
    }
    if (response.statusCode != 200) {
      throw Exception(
        httpStatusMessage('여러 파일을 받지 못했어요.', response.statusCode),
      );
    }
    return DownloadedFilePayload(
      filename: _filenameFromResponse(
        response,
        fallback: 'safetyreport_files.zip',
      ),
      bytes: response.bodyBytes,
    );
  }

  Future<DeleteFilesResult> deleteFiles(List<String> paths) async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(baseUrl, ServerContract.filesDeleteMultiPath),
        headers: _headers,
        body: jsonEncode({'paths': paths}),
      ),
    );
    if (response.statusCode == 404) {
      throw ApiFeatureUnavailableException(
        appUpdateRequiredMessage,
        httpStatus: response.statusCode,
      );
    }
    if (response.statusCode != 200) {
      throw Exception(httpStatusMessage('파일을 삭제하지 못했어요.', response.statusCode));
    }
    final json = _decodeResponse(response) as Map<String, dynamic>;
    final rawErrors = json['errors'] as List? ?? const [];
    return DeleteFilesResult(
      deletedCount: (json['deleted_count'] as num?)?.toInt() ?? 0,
      errors: rawErrors
          .map(
            (error) => koreanServerText(
              error,
              fallback: '파일을 삭제하지 못했어요. 잠시 뒤 다시 시도해 주세요.',
            ),
          )
          .toList(),
    );
  }

  /// 신고 상세 원본(2026-10-17, 명세 4절, 추가만). 200 → payload, 404 → [RawDetailMissing],
  /// 409 → [RawDetailCorrupt]. 그 밖의 상태·네트워크 오류는 그대로 던진다(화면에서 재시도).
  Future<RawDetailPayload> fetchRawDetail(String reportId) async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.rawDetailPath(reportId)),
        headers: _headers,
      ),
    );
    if (response.statusCode == 404) throw const RawDetailMissing(404);
    if (response.statusCode == 409) throw const RawDetailCorrupt(409);
    if (response.statusCode != 200) {
      throw Exception(
        httpStatusMessage('저장된 원본을 불러오지 못했어요.', response.statusCode),
      );
    }
    final body = _decodeResponse(response) as Map<String, dynamic>;
    final json = body['json'];
    if (json is! Map) throw const RawDetailCorrupt(200);
    return RawDetailPayload(
      id: (body['id'] ?? reportId).toString(),
      fetchedAt: (body['fetched_at'] ?? '').toString(),
      source: (body['source'] ?? '').toString(),
      sha256: (body['raw_sha256'] ?? '').toString(),
      json: Map<String, dynamic>.from(json),
    );
  }

  /// Use the existing compact overview, never download category bodies for laws.
  /// The server does not expose distinct custom statuses; standard status labels
  /// remain selectable, with page-discovered values added by the provider.
  Future<({List<String> statuses, List<String> laws})>
  getFilterOptions() async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.statsOverviewPath),
        headers: _headers,
      ),
    );
    if (response.statusCode != 200) {
      throw ApiFeatureUnavailableException(
        '서버에서 필터 목록을 불러오지 못했어요.',
        httpStatus: response.statusCode,
      );
    }
    final body = _decodeResponse(response) as Map;
    final section = (body['data'] as Map)['all'] as Map;
    final laws = (section['violation_laws'] as List? ?? const [])
        .whereType<Map>()
        .map((r) => r['filter']?.toString() ?? r['name']?.toString() ?? '')
        .toList();
    return (
      statuses: ['수용', '일부수용', '불수용', '처리중', '보완요청', '취하', '기타', '답변완료'],
      laws: laws,
    );
  }

  /// 통계 요약 + 월별 추이. 구서버(엔드포인트 없음)는 [ApiFeatureUnavailableException].
  Future<StatsOverview> getStatsOverview({String? year, String? law}) async {
    final params = <String, String>{};
    if (year != null && year != 'all') params['year'] = year;
    if (law != null) params['law'] = law;
    final uri = ServerContract.apiUri(
      baseUrl,
      ServerContract.statsOverviewPath,
      queryParameters: params.isNotEmpty ? params : null,
    );
    final response = await _sendWithRetry(
      (client) => client.get(uri, headers: _headers),
    );
    if (response.statusCode == 404) {
      throw ApiFeatureUnavailableException(
        '앱을 최신 버전으로 업데이트하면 통계 요약과 월별 추이를 볼 수 있어요.',
        httpStatus: response.statusCode,
      );
    }
    if (response.statusCode == 200) {
      final json = _decodeResponse(response);
      return StatsOverview.fromJson(json['data'] as Map<String, dynamic>);
    }
    throw Exception(
      httpStatusMessage('통계 요약을 불러오지 못했어요.', response.statusCode),
    );
  }

  Future<AgencyStats> getStats({String? year, String? law}) async {
    final params = <String, String>{};
    if (year != null && year != 'all') params['year'] = year;
    if (law != null) params['law'] = law;
    final uri = ServerContract.apiUri(
      baseUrl,
      ServerContract.statsPath,
      queryParameters: params.isNotEmpty ? params : null,
    );
    final response = await _sendWithRetry(
      (client) => client.get(uri, headers: _headers),
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response);
      return AgencyStats.fromJson(json['data'] as Map<String, dynamic>);
    } else {
      throw Exception(httpStatusMessage('통계를 불러오지 못했어요.', response.statusCode));
    }
  }

  Future<ReportMapPayload> getReportMapStats({
    String? year,
    String category = 'all',
    List<double>? bounds,
    double zoom = 7,
    String dedupe = 'canonical',
    String pinBasis = 'coords',
  }) async {
    final params = <String, String>{
      'max_points': '1024',
      'zoom': '${zoom.round().clamp(0, 19)}',
      'dedupe': dedupe,
    };
    if (normalizeMapPinBasis(pinBasis) == 'address') {
      params['pin_basis'] = 'address';
    }
    if (bounds != null) params['bounds'] = bounds.join(',');
    if (year != null && year != 'all') params['year'] = year;
    if (category != 'all') params['category'] = category;
    final uri = ServerContract.apiUri(
      baseUrl,
      ServerContract.statsMapPointsPath,
      queryParameters: params.isNotEmpty ? params : null,
    );
    final response = await _sendWithRetry(
      (client) => client.get(uri, headers: _headers),
      timeout: const Duration(minutes: 2),
    );
    if (response.statusCode == 404) {
      throw ApiFeatureUnavailableException(
        '앱을 최신 버전으로 업데이트하고 지도를 다시 열어 주세요.',
        httpStatus: response.statusCode,
      );
    }
    if (response.statusCode == 200) {
      final json = _decodeResponse(response) as Map<String, dynamic>;
      final payload = ReportMapPayload.fromJson(
        json['data'] as Map<String, dynamic>,
      );
      if (payload.points.length > 1024) {
        throw const FormatException('지도 점 수 제한을 지키지 않은 서버 응답');
      }
      return payload;
    }
    throw Exception(
      httpStatusMessage('지도 통계를 불러오지 못했어요.', response.statusCode),
    );
  }

  Future<GeocodeBackfillProgress> getReportMapProgress() async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.statsMapProgressPath),
        headers: _headers,
      ),
      timeout: const Duration(minutes: 2),
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response) as Map<String, dynamic>;
      final data = json['data'] is Map
          ? Map<String, dynamic>.from(json['data'] as Map)
          : const <String, dynamic>{};
      return GeocodeBackfillProgress.fromJson(data);
    }
    throw Exception(
      httpStatusMessage('지도 진행률을 불러오지 못했어요.', response.statusCode),
    );
  }

  Future<ReportMapMissingPayload> getReportMapMissingGroups({
    String? year,
    String category = 'all',
    String pinBasis = 'coords',
  }) async {
    final params = <String, String>{};
    if (normalizeMapPinBasis(pinBasis) == 'address') {
      params['pin_basis'] = 'address';
    }
    if (year != null && year != 'all') params['year'] = year;
    if (category != 'all') params['category'] = category;
    final uri = ServerContract.apiUri(
      baseUrl,
      ServerContract.statsMapMissingPath,
      queryParameters: params.isNotEmpty ? params : null,
    );
    final response = await _sendWithRetry(
      (client) => client.get(uri, headers: _headers),
      timeout: const Duration(minutes: 2),
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response) as Map<String, dynamic>;
      final data = json['data'] is Map
          ? Map<String, dynamic>.from(json['data'] as Map)
          : const <String, dynamic>{};
      return ReportMapMissingPayload.fromJson(data);
    }
    throw Exception(
      httpStatusMessage('변환하지 못한 주소 목록을 불러오지 못했어요.', response.statusCode),
    );
  }

  Future<SunwiPayload> getSunwiPayload() async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.sunwiPayloadPath),
        headers: _headers,
      ),
      timeout: const Duration(minutes: 2),
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response) as Map<String, dynamic>;
      return SunwiPayload.fromJson(json['data'] as Map<String, dynamic>);
    }
    throw Exception(httpStatusMessage('신고현황을 불러오지 못했어요.', response.statusCode));
  }

  Future<Map<String, dynamic>> exportSunwiCsv(String kind) async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(baseUrl, ServerContract.sunwiExportPath(kind)),
        headers: _headers,
      ),
      timeout: const Duration(minutes: 2),
    );
    if (response.statusCode == 200) {
      return _decodeResponse(response) as Map<String, dynamic>;
    }
    throw Exception(
      httpStatusMessage('신고현황 CSV를 만들지 못했어요.', response.statusCode),
    );
  }

  Future<List<Report>> getWatchlist() async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.watchlistPath),
        headers: _headers,
      ),
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response);
      final list = json['data'] as List? ?? [];
      return list.map((i) => Report.fromJson(i)).toList();
    } else {
      throw Exception(
        httpStatusMessage('감시 목록을 불러오지 못했어요.', response.statusCode),
      );
    }
  }

  Future<void> updateWatchlist(
    List<String> reportNumbers, {
    bool add = false,
  }) async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(baseUrl, ServerContract.watchlistPath),
        headers: _headers,
        body: jsonEncode({
          'report_numbers': reportNumbers,
          'action': add ? 'add' : 'remove',
        }),
      ),
    );
    if (response.statusCode != 200) {
      throw Exception(
        httpStatusMessage('감시 목록을 갱신하지 못했어요.', response.statusCode),
      );
    }
  }

  Future<void> enqueueCrawl(String reportNumber) async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(baseUrl, ServerContract.crawlEnqueuePath),
        headers: _headers,
        body: jsonEncode({'report_number': reportNumber}),
      ),
      retry: false,
    );
    if (response.statusCode != 200) {
      // 한글 안내는 유지하되 서버의 영문 진단은 화면에 전달하지 않는다.
      String? detail;
      try {
        final body = _decodeResponse(response);
        if (body is Map && body['detail'] != null) {
          detail = serverResponseMessage(
            body,
            fallback: '신고를 동기화 대기 목록에 넣지 못했어요.',
          );
        }
      } catch (_) {}
      throw Exception(
        httpStatusMessage(
          detail ?? '신고를 동기화 대기 목록에 넣지 못했어요.',
          response.statusCode,
        ),
      );
    }
  }

  Future<Map<String, dynamic>> getCrawlStatus() async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.crawlStatusPath),
        headers: _headers,
      ),
    );
    if (response.statusCode == 200) {
      return _decodeResponse(response) as Map<String, dynamic>;
    }
    throw Exception(httpStatusMessage('상태를 확인하지 못했어요.', response.statusCode));
  }

  Future<Map<String, dynamic>> getCrawlDone() async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.crawlDonePath),
        headers: _headers,
      ),
    );
    if (response.statusCode == 200) {
      return _decodeResponse(response) as Map<String, dynamic>;
    }
    throw Exception(
      httpStatusMessage('완료 여부를 확인하지 못했어요.', response.statusCode),
    );
  }

  /// 서버의 업데이트 뒤 한 번 훑기 작업 진행(하단 표시줄용). 구서버(엔드포인트 없음)·오류면 null.
  Future<Map<String, dynamic>?> fetchMaintenanceStatus() async {
    try {
      final response = await http
          .get(
            ServerContract.apiUri(
              baseUrl,
              ServerContract.maintenanceStatusPath,
            ),
            headers: _headers,
          )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) return null;
      final json = _decodeResponse(response) as Map<String, dynamic>;
      return json['data'] as Map<String, dynamic>?;
    } catch (_) {
      return null;
    }
  }

  Future<List<Map<String, dynamic>>> fetchCrawlResults() async {
    // 기기별 읽은 위치(서버 결정 D-5). 구서버는 모르는 매개변수를 무시하고 예전처럼 응답한다.
    final deviceId = await deviceInstallId();
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(
          baseUrl,
          ServerContract.crawlResultsPath,
          queryParameters: {'device_id': deviceId},
        ),
        headers: _headers,
      ),
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response);
      return (json['data'] as List? ?? []).cast<Map<String, dynamic>>();
    }
    throw Exception(httpStatusMessage('결과를 불러오지 못했어요.', response.statusCode));
  }

  Future<Map<String, dynamic>> getCrawlConfig() async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.crawlConfigPath),
        headers: _headers,
      ),
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response);
      return json['data'] as Map<String, dynamic>;
    }
    throw Exception(httpStatusMessage('설정을 불러오지 못했어요.', response.statusCode));
  }

  /// 크롤링 시작. 서버는 API 방식·회원 로그인만 쓴다(레거시·비회원·최소 크롤링은 2026-09-25 제거).
  Future<void> startCrawl({
    required String crawlMode,
    required String queueList,
  }) async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(baseUrl, ServerContract.crawlStartPath),
        headers: _headers,
        body: jsonEncode({'crawl_mode': crawlMode, 'queue_list': queueList}),
      ),
      timeout: const Duration(minutes: 10), // 이전 공유 자료 업로드를 마친 뒤 서버 크롤링을 시작한다.
    );
    if (response.statusCode != 200) {
      final msg = serverResponseMessage(
        utf8.decode(response.bodyBytes, allowMalformed: true),
        fallback: '동기화를 시작하지 못했어요.',
      );
      throw Exception(httpStatusMessage(msg, response.statusCode));
    }
  }

  Future<void> killCrawl() async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(baseUrl, ServerContract.crawlKillPath),
        headers: _headers,
      ),
    );
    if (response.statusCode != 200) {
      final msg = serverResponseMessage(
        utf8.decode(response.bodyBytes, allowMalformed: true),
        fallback: '중지하지 못했어요.',
      );
      throw Exception(httpStatusMessage(msg, response.statusCode));
    }
  }

  Future<Map<String, dynamic>> getAppConfig({
    bool Function()? isCancelled,
  }) async {
    final response = await _sendWithRetry(
      (client) => client.get(
        ServerContract.apiUri(baseUrl, ServerContract.appConfigPath),
        headers: _headers,
      ),
      isCancelled: isCancelled,
    );
    if (response.statusCode == 200) {
      final json = _decodeResponse(response);
      return json['data'] as Map<String, dynamic>;
    }
    throw Exception(httpStatusMessage('앱 설정을 불러오지 못했어요.', response.statusCode));
  }

  /// 서버 DB 를 [targetPath] 로 흘려 받는다(메모리에 통째로 두지 않는다).
  ///
  /// 예전 `downloadDb()` 는 파일 전체를 한 요청에 2분 안에 받아야 했고, 넘기면 이전 요청을 끊지 않은 채 처음부터 다시(최대 5회)
  /// 받아 느린 회선에서 같은 파일을 여럿 동시에 받다가 최대 약 10분 동안 스피너만 돌았다(1.3.5 Client DB 백업 증상).
  /// - 전체 시간 제한 대신 [idleTimeout] 동안 한 바이트도 오지 않으면 멈추고 요청을 실제로 닫는다.
  /// - 큰 파일이라 자동으로 처음부터 다시 받지 않는다(사용자가 다시 누른다).
  /// - `<targetPath>.part` 에 받다가, 끝까지 받고 크기가 `Content-Length` 와 맞을 때만 이름을 바꾼다. 실패·취소면 조각을 지운다.
  /// 반환: 받은 바이트 수.
  Future<int> downloadDbToFile(
    String targetPath, {
    DownloadProgress? onProgress,
    DownloadCancel? cancel,
    Duration idleTimeout = const Duration(seconds: 30),
    http.Client? client,
  }) async {
    return PrivateFiles.withActivity(File(targetPath), () async {
      final c = client ?? http.Client();
      cancel?._client = c;
      var received = 0;
      try {
        if (cancel?.isCancelled ?? false) throw const DownloadCancelled();
        await ClientCompatibility.ensure(baseUrl, apiKey, client: c);
        final request = http.Request(
          'GET',
          ServerContract.apiUri(baseUrl, ServerContract.settingsDbPath),
        )..headers.addAll(_headers);
        final response = await c.send(request).timeout(idleTimeout);
        if (response.statusCode != 200) {
          var detail = '';
          try {
            final body = await response.stream.bytesToString().timeout(
              idleTimeout,
            );
            final j = jsonDecode(body);
            final message = ServerConnectionService.upgradeMessage(body);
            if (response.statusCode == 409 && message != null) {
              ClientCompatibility.reject(
                baseUrl,
                apiKey,
                httpStatusMessage(message, response.statusCode),
              );
            }
            if (j is Map) {
              detail =
                  ' ${serverResponseMessage(j, fallback: '잠시 뒤 다시 시도해 주세요.')}';
            }
          } on ClientCompatibilityException {
            rethrow;
          } catch (_) {}
          throw Exception(
            httpStatusMessage('DB를 받지 못했어요.$detail', response.statusCode),
          );
        }
        final total = response.contentLength;
        onProgress?.call(0, total);
        await PrivateFiles.writeStream(
          File(targetPath),
          response.stream.timeout(idleTimeout),
          check: () {
            if (cancel?.isCancelled ?? false) throw const DownloadCancelled();
          },
          onChunk: (chunk) {
            received += chunk.length;
            onProgress?.call(received, total);
          },
          validate: (_, count) async {
            if (count == 0) throw Exception('서버에서 빈 DB 파일을 받았어요. 다시 시도해 주세요.');
            if (total != null && count != total) {
              throw Exception(
                'DB를 받다가 중간에 끊겼어요. (${_mb(count)} / ${_mb(total)}) 다시 시도해 주세요.',
              );
            }
          },
        );
        return received;
      } on TimeoutException {
        if (cancel?.isCancelled ?? false) throw const DownloadCancelled();
        throw Exception(
          '서버에서 ${idleTimeout.inSeconds}초 동안 데이터가 오지 않아 DB 받기를 멈췄어요. '
          '(받은 크기 ${_mb(received)}) 네트워크 상태를 확인하고 다시 시도해 주세요.',
        );
      } catch (e) {
        if (cancel?.isCancelled ?? false) throw const DownloadCancelled();
        rethrow;
      } finally {
        cancel?._client = null;
        if (client == null) c.close();
      }
    });
  }

  static String _mb(int bytes) => '${(bytes / 1048576).toStringAsFixed(1)}MB';

  /// .db 파일을 서버에 업로드해 복원. 서버는 모바일/서버 형식 자동 감지.
  /// 반환: {status, kind, imported, backup}
  Future<Map<String, dynamic>> uploadDb(String filePath) async {
    final uri = ServerContract.apiUri(
      baseUrl,
      ServerContract.settingsDbUploadPath,
    );
    final streamed = await _sendMultipartWithRetry(uri, filePath);
    final res = await http.Response.fromStream(streamed);
    if (res.statusCode != 200) {
      String detail = '잠시 뒤 다시 시도해 주세요.';
      try {
        final j = jsonDecode(res.body);
        detail = serverResponseMessage(j, fallback: detail);
      } catch (_) {}
      throw Exception(httpStatusMessage('업로드하지 못했어요. $detail', res.statusCode));
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> updateSettings(Map<String, dynamic> settings) async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(baseUrl, ServerContract.settingsPath),
        headers: _headers,
        body: jsonEncode(settings),
      ),
    );
    if (response.statusCode != 200) {
      throw Exception(httpStatusMessage('설정을 저장하지 못했어요.', response.statusCode));
    }
  }

  Future<(bool, String)> startRatingBatch({
    required List<String> reportNumbers,
    required int score,
    String cause = '',
  }) async {
    final response = await _sendWithRetry(
      (client) => client.post(
        ServerContract.apiUri(baseUrl, ServerContract.ratingStartPath),
        headers: _headers,
        body: jsonEncode({
          'report_numbers': reportNumbers,
          'score': score,
          // 공통 사유 — 서버가 capabilities 에 rating_cause 를 알릴 때만 채워진다(구서버는 이 필드를 무시)
          if (cause.isNotEmpty) 'cause': cause,
        }),
      ),
      timeout: const Duration(seconds: 30),
    );
    try {
      final json = _decodeResponse(response) as Map<String, dynamic>;
      final ok =
          response.statusCode == 200 && json['status']?.toString() == 'success';
      final message = serverResponseMessage(
        json,
        fallback: ok ? '별점을 보내기 시작했어요.' : '별점을 보내지 못했어요. 다시 시도해 주세요.',
      );
      return (
        ok,
        ok ? message : httpStatusMessage(message, response.statusCode),
      );
    } catch (_) {
      if (response.statusCode == 302) {
        return (
          false,
          httpStatusMessage(appUpdateRequiredMessage, response.statusCode),
        );
      }
      return (
        false,
        httpStatusMessage('서버의 별점 응답을 읽지 못했어요.', response.statusCode),
      );
    }
  }

  Future<String?> fetchCurrentRatingLog() async {
    final uri = ServerContract.apiUri(
      baseUrl,
      ServerContract.filesDownloadPath,
      queryParameters: {'path': 'logs/current_rating.log'},
    );
    final response = await _sendWithRetry(
      (client) => client.get(
        uri,
        headers: ServerContract.apiHeaders(
          apiKey,
          includeJsonContentType: false,
        ),
      ),
      timeout: const Duration(seconds: 20),
    );
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      throw Exception(
        httpStatusMessage('별점 기록을 불러오지 못했어요.', response.statusCode),
      );
    }
    return utf8.decode(response.bodyBytes, allowMalformed: true);
  }

  String get wsBaseUrl {
    return ServerContract.wsBaseUri(baseUrl).toString();
  }
}

/// 설치마다 한 번 만드는 기기 식별자(무작위 32자리, 개인정보 아님).
Future<String> deviceInstallId() async {
  final prefs = await SharedPreferences.getInstance();
  final existing = prefs.getString(AppPrefsKeys.deviceInstallId);
  if (existing != null && existing.isNotEmpty) return existing;
  final random = Random.secure();
  final id = List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  await prefs.setString(AppPrefsKeys.deviceInstallId, id);
  return id;
}
