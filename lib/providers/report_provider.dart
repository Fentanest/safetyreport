import '../services/law_values.dart';
export '../models/report_filter.dart';
import '../models/report_filter.dart';
import '../models/report_coordinates.dart';
import '../services/performance_trace.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_mode.dart';
import '../models/app_theme_mode.dart';
import '../models/rating_batch_result.dart';
import '../models/report.dart';
import '../models/report_sort.dart';
import '../community/upload_hooks.dart';
import '../community/community_store.dart';
import '../community/reconfirmation/post_bind_reapproval.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/sharing/sharing_assembly.dart';
import '../community/rebuild/community_rebuild.dart' show CommunityRebuildGuard;
import '../community/gate/community_account_client.dart';
import '../services/api_service.dart';
import '../services/app_prefs_keys.dart';
import '../services/community_auth_service.dart';
import '../community/community_wiring.dart';
import '../community/auth/auth_commit_fence.dart';
import '../services/db_optimize.dart';
import '../services/db_failure.dart';
import '../services/sync_operation_admission.dart';
import '../community/raw_backfill_runtime.dart';
import '../services/local_db_service.dart';
import '../services/maintenance_service.dart';
import '../services/permission_service.dart';
import '../services/rating_service.dart';
import '../services/report_filter_spec.dart';
import '../services/report_display_search.dart';
import '../services/report_policy.dart';
import '../services/background_login_check.dart';
import '../services/review_prompt_service.dart';
import '../services/standalone_auth_service.dart';
import '../services/standalone_auto_sync_service.dart';
import '../services/sync_engine.dart';
import '../services/server_connection_service.dart';
import '../services/server_contract.dart';

const _defaultStatusOrder = <String>[
  '수용',
  '일부수용',
  '불수용',
  '처리중',
  '보완요청',
  '취하',
  '기타',
  '답변완료',
];

String _canonicalStatusLabel(String status) =>
    ReportPolicy.displayStatus(status);

const _recentAnswerStatuses = ReportPolicy.completedStatuses;

typedef _ReportPage = ({List<Report> reports, int total});

class _PageRead {
  final readers = <bool Function()>{};
  late final Future<_ReportPage> future;
  bool cancelled = false;
}

class ReportProvider with ChangeNotifier {
  AppMode _appMode = AppMode.server;
  AppThemeMode _themeMode = AppThemeMode.system;
  bool _showMapAddressLabels = true;
  String _standaloneUsername = '';
  String _standalonePhoneNumber = '';
  bool _isStandaloneDemo = false;
  String _baseUrl = '';
  String _apiKey = '';

  /// 화면·진행 중 조회가 "이 결과를 아직 써도 되는가"를 보는 세대. 표시 필터(취하 숨기기·대표건만 반영)
  /// 변경도 올라간다 — 필터가 바뀌면 필터 적용 전에 시작한 조회의 결과는 새 화면에 쓰지 않아야 하기 때문이다.
  /// 실제 계정·DB 교체(모드 전환·계정 변경·로그아웃)도 올라간다. 그래서 늦은 응답 버리기·캐시 무효화에는 맞지만,
  /// **계정·자료셋 정체성**(예: Standalone 초기화 다시 불러오기의 scope) 판정에는 쓰지 않는다 — 그건
  /// [accountConfigEpoch] 가 맡는다(Astra 재검수2 검토 항목 4, 2026-10-12). 표시 필터만 바뀌어도 다시 불러오기가
  /// 계정이 바뀐 것으로 오판해 멈추는 사고가 있었다.
  int _datasetEpoch = 0;
  int get datasetEpoch => _datasetEpoch;

  /// 진행 중인 요약·분류·중복 조회 수(SQ-B11). 하나라도 돌면 [isLoading] 이 true 다.
  /// 먼저 끝난 조회가 다른 조회의 스피너를 끄지 않게 플래그 하나 대신 센다.
  int _loadingCount = 0;
  bool _isInitialized = false;
  String? _errorMessage;
  DashboardStats? _stats;
  List<Report> _trafficReports = [];
  List<Report> _parkingReports = [];
  List<Report> _safetyReports = [];
  List<Report> _livingReports = [];
  List<Report> _otherReports = [];
  List<Report> _duplicateReports = [];
  Set<String> _watchlistNumbers = {};
  List<String> _filterStatuses = [];
  List<String> _filterLaws = [];

  /// Legacy callers keep only a 200-row preview, never the full category.
  /// Real list/search/editor screens own their SQL/server pages.
  final Set<String> _loadedCategories = <String>{};
  Future<void>? _summaryLoadFuture;
  final Map<String, Future<void>> _categoryLoadFutures =
      <String, Future<void>>{};
  Future<void>? _duplicateLoadFuture;
  Future<void>? _watchlistLoadFuture;
  Future<void>? _appConfigLoadFuture;

  /// 서버가 `/api/v1/app/config` 의 `capabilities` 로 알린 기능(Client 모드). 구서버는 빈 목록.
  List<String> _serverCapabilities = const [];

  /// 지금 연결한 서버의 기능 목록을 받았는가. 서버·모드를 바꾸면 false(알 수 없음)로 돌아가고,
  /// 그동안 기능 게이트 UI 는 숨긴다(SQ-B08 — 예전에는 이전 서버 목록이 남아 지원하지 않는 API 를 불렀다).
  bool _serverCapabilitiesKnown = false;
  bool get serverCapabilitiesKnown => _serverCapabilitiesKnown;

  /// 서버·모드가 바뀔 때 이전 서버의 기능 목록과 진행 중 조회를 버린다.
  void _forgetServerCapabilities() {
    _serverCapabilities = const [];
    _serverCapabilitiesKnown = false;
    _serverLawSearchSupported = null;
    _serverIdentitySearchSupported = null;
    _serverRawDetailSupported = null;
    _appConfigLoadFuture = null;
  }

  /// 서버가 법규 검색 v2(`law_search_v2`)를 알렸는가. null = 아직 모름.
  bool? _serverLawSearchSupported;

  /// 통계 기관 키·담당자 정확값 검색 지원. null = 아직 모름.
  bool? _serverIdentitySearchSupported;

  /// 서버가 원본 응답 보기(`raw_detail_v1`)를 알렸는가. null = 아직 모름.
  bool? _serverRawDetailSupported;

  /// 상세 원본(원본 응답)을 볼 수 있는가. Standalone 은 로컬 DB라 항상, Client 는
  /// 서버가 `raw_detail_v1` 을 알린 뒤에만 — 모르는 동안·구서버는 동작을 숨긴다.
  bool get rawDetailSupported =>
      _appMode == AppMode.standalone || (_serverRawDetailSupported ?? false);

  /// 정규화한 개별 법규 키와 `lawExact`(저장 키 소속 판정)를 쓸 수 있는가. Standalone 은 항상.
  /// Client 는 서버가 `law_search_v2` 를 알린 뒤에만 — 모르는 동안·구서버(v3.3.0 이하)는 예전처럼
  /// 저장 원문 값을 선택지·상세 링크·검색 값으로 쓴다(구서버는 저장값 완전 일치만 본다).
  bool get lawKeySearchSupported =>
      _appMode == AppMode.standalone || (_serverLawSearchSupported ?? false);

  bool get reportSearchIdentitySupported =>
      _appMode == AppMode.standalone ||
      (_serverIdentitySearchSupported ?? false);

  /// 별점 공통 사유를 보낼 수 있는가 — Standalone 은 항상, Client 는 서버가 rating_cause 를 알릴 때만.
  bool get ratingCauseSupported =>
      _appMode == AppMode.standalone ||
      (_serverCapabilitiesKnown &&
          _serverCapabilities.contains('rating_cause'));

  /// 연결된 서버가 "서버의 커뮤니티 계정" API 를 알리는가(Client 모드). 구서버는 false.
  bool get communityAccountSupported =>
      _appMode == AppMode.server &&
      _serverCapabilitiesKnown &&
      _serverCapabilities.contains(ServerContract.communityAccountCapability);

  /// `/server/version` 의 report_taxonomy 로 확인한 값(2026-10-11, Astra 검토 항목 5).
  /// null = 아직 확인 전 — 실제로 구서버라고 확인되기 전까지는 5분류로 보고 평소대로 안전신고·
  /// 생활불편을 조회한다(연결 초기 짧은 창 동안 기존 동작을 바꾸지 않는다, `onGatePassed` 가
  /// 탭이 뜨기 전에 먼저 확인한다). 확인해서 구서버로 밝혀지면 그 뒤로는 3분류로 본다.
  bool? _serverSupportsFiveCategoriesKnown;

  /// 서버가 5분류(안전신고·생활불편 분리)를 지원하는가. Standalone 은 항상 지원한다.
  bool get supportsFiveCategories =>
      _appMode == AppMode.standalone ||
      (_serverSupportsFiveCategoriesKnown ?? true);

  /// [refreshServerTaxonomySupport] 진행 중인 확인을 공유한다(Astra 검토 항목 5-A, 중복 요청 금지).
  /// 서버·모드가 바뀌면 [_forgetServerTaxonomySupport] 가 버린다 — 늦게 끝난 이전 연결의 확인이
  /// 새 연결의 호출과 섞이지 않는다.
  Future<void>? _taxonomyLoadFuture;

  /// 서버·모드가 바뀔 때 이전 서버의 분류 지원 여부를 버린다(미확인 기본값으로 되돌림).
  /// 진행 중이던 확인 Future 도 같이 버려, 그 결과가 끝나더라도 새 연결에 적용되지 않게 한다
  /// (적용 전 epoch·baseUrl·apiKey 재확인은 [_refreshServerTaxonomySupportImpl] 이 한 번 더 한다).
  void _forgetServerTaxonomySupport() {
    _serverSupportsFiveCategoriesKnown = null;
    _taxonomyLoadFuture = null;
  }

  /// `/server/version` 으로 서버의 report_taxonomy 를 확인해 저장한다(Client 모드만 의미 있음).
  /// 조회 자체가 실패하면(네트워크 오류 등) 이전 값을 유지한다 — 일시적 실패로 알던 서버가
  /// 갑자기 구서버로 보이면 안 된다. 같은 연결에 대해 이미 진행 중인 확인이 있으면 그 Future 를
  /// 그대로 돌려줘 중복 요청을 보내지 않는다(Astra 검토 항목 5-A).
  Future<void> refreshServerTaxonomySupport() {
    if (_appMode != AppMode.server || _baseUrl.isEmpty || _apiKey.isEmpty) {
      return Future.value();
    }
    final inFlight = _taxonomyLoadFuture;
    if (inFlight != null) return inFlight;
    final future = _refreshServerTaxonomySupportImpl();
    _taxonomyLoadFuture = future;
    return future.whenComplete(() {
      if (identical(_taxonomyLoadFuture, future)) {
        _taxonomyLoadFuture = null;
      }
    });
  }

  Future<void> _refreshServerTaxonomySupportImpl() async {
    final epoch = _datasetEpoch;
    final baseUrl = _baseUrl;
    final apiKey = _apiKey;
    final info = await ServerConnectionService.fetchVersionInfo(
      baseUrl: baseUrl,
      apiKey: apiKey,
    );
    // 늦게 도착한 이전 연결의 응답이 그 사이 바뀐 지금 연결의 분류 지원 여부를 덮지 않게, 적용
    // 직전에 요청 당시 epoch·baseUrl·apiKey 가 지금과 같은지 다시 확인한다(Astra 검토 항목 5-B, 신규 회귀).
    if (epoch != _datasetEpoch ||
        _baseUrl != baseUrl ||
        _apiKey != apiKey ||
        _appMode != AppMode.server) {
      return;
    }
    if (!info.hasVersion) return; // 조회 실패 — 이전 값 유지.
    final supportsFive = info.supportsFiveCategories;
    if (_serverSupportsFiveCategoriesKnown != supportsFive) {
      _serverSupportsFiveCategoriesKnown = supportsFive;
      notifyListeners();
    }
  }

  /// 안전신고·생활불편 요청 전 공통 게이트(Astra 검토 항목 5-A). 능력이 아직 미확인이면 같은 연결에 대한
  /// 확인을 먼저 기다린다 — [refreshServerTaxonomySupport] 자체가 진행 중인 확인을 공유하므로
  /// 안전신고·생활불편을 동시에 요청해도 확인은 한 번만 나간다. 확인 뒤 구서버로 밝혀졌으면
  /// true(요청 자체를 건너뛴다). 확인이 실패해 그래도 미확인이면 false — 호출자가 평소대로
  /// 요청을 보내고, 그 요청이 400(Invalid category)으로 실패하면 [_markLegacyCategoryIfRejected]
  /// 가 그때 구서버로 확정한다.
  Future<bool> _shouldSkipLegacyOnlyCategory(String category) async {
    if ((category != 'safety' && category != 'living') ||
        _appMode != AppMode.server) {
      return false;
    }
    if (_serverSupportsFiveCategoriesKnown == null) {
      await refreshServerTaxonomySupport();
    }
    return _serverSupportsFiveCategoriesKnown == false;
  }

  /// `ApiService.getReportsPage` 가 안전신고·생활불편 요청에 400(Invalid category)으로 실패했는지
  /// 판별해 구서버로 확정한다(Astra 검토 항목 5-A). `getReportsPage` 의 구조화된 HTTP 상태를
  /// 읽고, 구 어댑터의 '실패: 400' 문구는 호환용으로만 읽는다. 그 외 오류(네트워크 오류 등)는
  /// 구서버 판정에 쓰지 않는다. 확인 대기 중 연결이 바뀌었으면(epoch·baseUrl·apiKey) 지금 연결에 적용하지 않는다
  /// (Astra 검토 항목 5-B 와 같은 보호).
  bool _markLegacyCategoryIfRejected(
    String category,
    Object error, {
    required int epoch,
    required String baseUrl,
    required String apiKey,
  }) {
    final rejected = error is ApiHttpException
        ? error.httpStatus == 400
        : RegExp(r'실패:\s*400\b').hasMatch(error.toString());
    if ((category != 'safety' && category != 'living') ||
        epoch != _datasetEpoch ||
        _baseUrl != baseUrl ||
        _apiKey != apiKey ||
        !rejected) {
      return false;
    }
    if (_serverSupportsFiveCategoriesKnown != false) {
      _serverSupportsFiveCategoriesKnown = false;
      notifyListeners();
    }
    return true;
  }

  /// `getReportsPage` 를 부르고, 안전신고·생활불편이 구서버 400 으로 거부되면 빈 페이지로 바꾼다
  /// (Astra 검토 항목 5-A). 다른 오류는 그대로 올린다. [_readServerPageOwned]·[resolveReportCategory] 공용.
  Future<({List<Report> reports, int total})> _getReportsPageLegacyAware(
    String category, {
    required int offset,
    int limit = 200,
    required String dedupe,
    bool Function()? isCancelled,
  }) async {
    final epoch = _datasetEpoch;
    final baseUrl = _baseUrl;
    final apiKey = _apiKey;
    try {
      return await _api.getReportsPage(
        category,
        offset: offset,
        limit: limit,
        dedupe: dedupe,
        isCancelled: isCancelled,
      );
    } catch (e) {
      if (_markLegacyCategoryIfRejected(
        category,
        e,
        epoch: epoch,
        baseUrl: baseUrl,
        apiKey: apiKey,
      )) {
        return (reports: const <Report>[], total: 0);
      }
      rethrow;
    }
  }

  ReportFilter _filter = const ReportFilter();
  bool _excludeWithdraw = true;
  bool _useRepresentativeRecords = true;

  /// 실제 자료가 바뀌었을 때만 오르는 번호(SQ-P02). 목록·지도·통계·첨부 캐시 범위가 이 값을 본다.
  /// 오르는 때: 로컬 DB 쓰기 revision·data_version·연결이 바뀐 refreshAll, Client 의 refreshAll(변경·사용자 요청 뒤에만 불림),
  /// 받은 변경 알림, [markDataChanged] 를 부르는 명시적 변경. 모드·자료 전환은 [datasetEpoch] 가 따로 맡는다.
  int _dataRevision = 0;
  int get dataRevision => _dataRevision;

  /// 마지막으로 본 로컬 DB 쓰기 표시(연결·쓰기 revision·data_version). 같으면 refreshAll 이 [dataRevision] 을 올리지 않는다.
  String? _lastLocalDataStamp;

  /// 자료가 바뀌었음을 알린다. 보이는 화면은 한 번 다시 읽고, 숨은 탭은 다시 보일 때 읽는다.
  void markDataChanged() {
    _dataRevision++;
    notifyListeners();
  }

  // 통계 탭에 들어왔다는 신호(통계 화면 전용). 자료 변경 신호가 아니다 — 다른 화면은 [dataRevision] 을 본다(SQ-P02).
  // 파일·전국 현황 nonce 는 각 화면 진입 신호다.
  int _statsRefreshNonce = 0;
  int _filesRefreshNonce = 0;
  int _sunwiRefreshNonce = 0;
  int get statsRefreshNonce => _statsRefreshNonce;
  int get filesRefreshNonce => _filesRefreshNonce;
  int get sunwiRefreshNonce => _sunwiRefreshNonce;
  void bumpStatsRefresh() {
    _statsRefreshNonce++;
    notifyListeners();
  }

  void bumpFilesRefresh() {
    _filesRefreshNonce++;
    notifyListeners();
  }

  void bumpSunwiRefresh() {
    _sunwiRefreshNonce++;
    notifyListeners();
  }

  // SyncEngine.emitChanges 호출 시마다 증가. main.dart 가 watch 하다가
  // _checkPendingChanges() 재실행 → pending_crawl_changes 소비 + 카드 시트 표시.
  int _pendingChangesNonce = 0;
  int get pendingChangesNonce => _pendingChangesNonce;
  StreamSubscription<void>? _changesEmittedSub;

  AppMode get appMode => _appMode;
  AppThemeMode get themeMode => _themeMode;
  bool get showMapAddressLabels => _showMapAddressLabels;
  String get standaloneUsername => _standaloneUsername;
  String get standalonePhoneNumber => _standalonePhoneNumber;
  bool get isStandaloneDemo => _isStandaloneDemo;
  String get baseUrl => _baseUrl;
  String get apiKey => _apiKey;
  bool get isLoading => _loadingCount > 0;
  bool get isInitialized => _isInitialized;
  bool get isConfigured {
    if (_appMode == AppMode.standalone) return _standaloneUsername.isNotEmpty;
    return _baseUrl.isNotEmpty && _apiKey.isNotEmpty;
  }

  String? get errorMessage => _errorMessage;
  DashboardStats? get stats => _stats;
  bool get excludeWithdraw => _excludeWithdraw;
  bool get useRepresentativeRecords => _useRepresentativeRecords;
  List<Report> get trafficReports => _trafficReports;
  List<Report> get parkingReports => _parkingReports;
  List<Report> get safetyReports => _safetyReports;
  List<Report> get livingReports => _livingReports;
  List<Report> get otherReports => _otherReports;
  List<Report> get duplicateReports => _duplicateReports;
  Set<String> get watchlistNumbers => _watchlistNumbers;
  bool isInWatchlist(String reportNumber) =>
      _watchlistNumbers.contains(reportNumber);
  // 2026-10-11 사용자 지시로 '기타' 를 안전신고·생활불편·기타로 세분화(5분류).
  static const _kCoreCategories = [
    'traffic',
    'parking',
    'safety',
    'living',
    'other',
  ];

  bool get hasLoadedCategoryReports =>
      _kCoreCategories.every(_loadedCategories.contains);

  List<Report> get recentAnswerReports {
    if (!hasLoadedCategoryReports) {
      return _stats?.recentAnswers ?? const <Report>[];
    }

    final today = DateTime.now();
    final lowerBound = _formatDateOnly(today.subtract(const Duration(days: 3)));
    final upperBound = _formatDateOnly(today);
    final byReportNumber = <String, Report>{};

    for (final report in [
      ..._trafficReports,
      ..._parkingReports,
      ..._safetyReports,
      ..._livingReports,
      ..._otherReports,
    ]) {
      if (!_isRecentAnswerReport(
        report,
        lowerBound: lowerBound,
        upperBound: upperBound,
      )) {
        continue;
      }

      final key = report.reportNumber.isNotEmpty
          ? report.reportNumber
          : '${report.category}:${report.name}:${report.responseDate}';
      final existing = byReportNumber[key];
      if (existing == null ||
          _compareRecentAnswerReports(report, existing) < 0) {
        byReportNumber[key] = report;
      }
    }

    final items = byReportNumber.values.toList();
    items.sort(_compareRecentAnswerReports);
    return items;
  }

  /// 신고번호로 카테고리(traffic/parking/safety/living/other)를 추정.
  /// 1) Report.category 가 채워져 있으면 그대로 사용
  /// 2) 그렇지 않으면 현재 로드된 카테고리 리스트에서 매칭되는 것 검색
  String? findCategory(Report report) {
    final fromModel = report.category.trim();
    if (_kCoreCategories.contains(fromModel)) {
      return fromModel;
    }
    final number = report.reportNumber;
    if (number.isEmpty) return null;
    if (_trafficReports.any((r) => r.reportNumber == number)) return 'traffic';
    if (_parkingReports.any((r) => r.reportNumber == number)) return 'parking';
    if (_safetyReports.any((r) => r.reportNumber == number)) return 'safety';
    if (_livingReports.any((r) => r.reportNumber == number)) return 'living';
    if (_otherReports.any((r) => r.reportNumber == number)) return 'other';
    return null;
  }

  /// 상세 시트의 "같은 조건으로 검색"이 열 분류 탭을 정한다(SQ-P09).
  ///
  /// 분류만 확인한다. 목록은 드릴다운 화면의 페이지 조회가 직접 읽으므로 여기서
  /// 분류 목록(200건)을 미리 읽거나 `_loadedCategories` 에 올리지 않는다
  /// (올리면 이후 모든 refreshAll 이 그 분류를 다시 읽는다).
  /// 분류 정보가 없으면 단건(Standalone) 또는 페이지 조회(Client)로 찾는다.
  Future<String?> categoryForNavigation(Report report) async {
    return findCategory(report) ?? await resolveReportCategory(report);
  }

  /// Unknown notification categories are resolved without retaining all reports.
  Future<String?> resolveReportCategory(Report report) async {
    final epoch = _datasetEpoch;
    if (_appMode == AppMode.standalone) {
      final found = await LocalDbService.getReportByNumber(report.reportNumber);
      return epoch == _datasetEpoch ? found?.category : null;
    }
    // The canonical server has category pages, but no single-report lookup.
    // This rare, explicit navigation fallback holds at most one 200-row page.
    for (final category in _kCoreCategories) {
      // 구서버(Astra 검토 항목 5-A)는 안전신고·생활불편을 모른다 — 확인하고 건너뛴다.
      if (await _shouldSkipLegacyOnlyCategory(category)) continue;
      var offset = 0;
      while (epoch == _datasetEpoch) {
        final page = await _getReportsPageLegacyAware(
          category,
          offset: offset,
          dedupe: 'raw',
        );
        if (epoch != _datasetEpoch) return null;
        if (page.reports.any((r) => r.reportNumber == report.reportNumber)) {
          return category;
        }
        offset += page.reports.length;
        if (page.reports.isEmpty || offset >= page.total) break;
      }
    }
    return null;
  }

  /// Refresh compact filter metadata without Report bodies; local values use DISTINCT.
  Future<void> fetchFilterOptions() async {
    if (!isConfigured) return;
    final epoch = _datasetEpoch;
    final options = _appMode == AppMode.standalone
        ? await LocalDbService.getFilterOptions()
        : await _api.getFilterOptions();
    if (epoch != _datasetEpoch) return;
    final statuses = _appMode == AppMode.standalone
        ? options.statuses
        : {..._filterStatuses, ...options.statuses}.toList();
    final laws = _appMode == AppMode.standalone
        ? options.laws
        : {..._filterLaws, ...options.laws}.toList();
    if (_sameList(statuses, _filterStatuses) && _sameList(laws, _filterLaws)) {
      return;
    }
    _filterStatuses = statuses;
    _filterLaws = laws;
    notifyListeners();
  }

  int categoryToTabIndex(String? category) {
    switch (category) {
      case 'parking':
        return 1;
      case 'safety':
        return 2;
      case 'living':
        return 3;
      case 'other':
        return 4;
      default:
        return 0;
    }
  }

  ReportFilter get filter => _filter;

  // 대시보드 상태 카드(SyncStatusCard)와 크롤링 탭(CrawlScreen)이 공유하는 '진행 중' 신호(SQ-B13).
  // CrawlScreen 이 열려 있을 때만 서버 상태로 갱신되던 문제(화면을 나가거나 WS 가 끊긴 뒤 크롤링이
  // 끝나도 대시보드가 계속 '크롤링 중'으로 남음 — 2026-10 사용자 보고)를 고치려고
  // [_syncingConfirmedAt]/[refreshCrawlStatus] 로 재확인 지점(탭 복귀·앱 재개)과 오래된 값 만료를 둔다.
  bool _isSyncing = false;
  DateTime? _syncingConfirmedAt;

  /// 테스트에서 만료 시간을 줄여 확인할 수 있게 둔다. 운영 기본값은 20분
  /// (그 안에는 '진행 중'이 재확인되지 않아도 그대로 보인다 — 긴 전체 크롤링을 거짓으로 끄지 않는다).
  @visibleForTesting
  Duration syncingStaleAfter = const Duration(minutes: 20);

  /// [_syncingConfirmedAt] 이후 [syncingStaleAfter] 가 지나면 화면 표시만 '진행 중 아님'으로 접는다.
  /// 실제 서버 상태는 다음 [refreshCrawlStatus] 가 바로 다시 맞춘다 — 값 자체([_isSyncing])는 바꾸지
  /// 않으므로 재확인이 성공하면 바로 원래 값으로 돌아온다.
  bool get isSyncing {
    // Standalone 은 화면이 아니라 엔진 실행 상태로 본다 — 동기화 화면을 나간 뒤 끝나도 표시가 남지 않게
    // (2026-10-26 사용자 보고: 동기화가 끝났는데 대시보드·앱바 표시가 계속 돎).
    if (appMode == AppMode.standalone) return _engineSyncing;
    if (!_isSyncing) return false;
    final confirmedAt = _syncingConfirmedAt;
    if (confirmedAt == null) return false;
    return DateTime.now().difference(confirmedAt) <= syncingStaleAfter;
  }

  void setSyncing(bool val) {
    _syncingConfirmedAt = DateTime.now();
    if (_isSyncing == val) return;
    _isSyncing = val;
    notifyListeners();
  }

  /// Standalone 수집(전체·증분·다시 불러오기·대기열 처리)이 도는 중인가. [SyncEngine.runStateChanges] 로 맞춘다.
  /// 별점 주기도 같은 알림(FGS)을 쓰지만 수집이 아니므로 세지 않는다.
  bool _engineSyncing = false;
  bool _engineSyncWired = false;

  void _onSyncEngineRunningChanged() {
    final active = SyncEngine.isRunning || StandaloneAutoSyncService.isRunning;
    if (active == _engineSyncing) return;
    _engineSyncing = active;
    notifyListeners();
    // 끝나면 화면이 열려 있지 않아도 자료를 다시 읽는다. 바뀐 것이 있을 때만 dataRevision 이 올라
    // 목록·통계·중복 신고 등이 스스로 새로 읽는다(2026-10-26 사용자 보고).
    if (!active &&
        _appMode == AppMode.standalone &&
        !_isStandaloneDemo &&
        isConfigured) {
      unawaited(refreshAll().catchError((_) {}));
    }
  }

  bool _crawlStatusChecking = false;

  /// Client 모드 크롤링 실행 여부를 서버에서 다시 확인해 [isSyncing] 을 맞춘다 — 대시보드·크롤링 탭
  /// 둘 다 이 메서드를 거쳐야 같은 소스를 쓴다(SQ-B13). [apiOverride] 를 주면 그 [ApiService] 로만 확인하고
  /// (크롤링 탭이 자신의 서버 연결로 호출), 없으면 Provider 자신의 서버 설정으로 확인한다(대시보드 진입,
  /// 앱 포그라운드 복귀처럼 크롤링 탭이 열려 있지 않을 때). 호출자가 추가로 쓸 원본 상태 맵을 돌려준다
  /// (확인하지 않았거나 실패하면 null).
  Future<Map<String, dynamic>?> refreshCrawlStatus({
    ApiService? apiOverride,
  }) async {
    final api =
        apiOverride ??
        (_appMode == AppMode.server && isConfigured ? _api : null);
    if (api == null) return null;
    if (_crawlStatusChecking) return null;
    _crawlStatusChecking = true;
    try {
      final status = await api.getCrawlStatus();
      setSyncing(status['running'] == true);
      return status;
    } catch (_) {
      return null;
    } finally {
      _crawlStatusChecking = false;
    }
  }

  bool get hasFilter => !_filter.isEmpty;

  List<Report> get filteredTrafficReports => _applyFilter(_trafficReports);
  List<Report> get filteredParkingReports => _applyFilter(_parkingReports);
  List<Report> get filteredSafetyReports => _applyFilter(_safetyReports);
  List<Report> get filteredLivingReports => _applyFilter(_livingReports);
  List<Report> get filteredOtherReports => _applyFilter(_otherReports);
  List<Report> get ratingEligibleReports => _sortRatingReports(
    [
      ..._trafficReports,
      ..._parkingReports,
      ..._safetyReports,
      ..._livingReports,
      ..._otherReports,
    ].where(RatingService.isListEligible),
  );
  List<Report> get filteredRatingEligibleReports => _sortRatingReports(
    _applyFilter(
      ratingEligibleReports,
      filter: _filter.withoutRatingStateFilters(),
    ),
  );
  // 중복차량은 서버에서 이미 그룹/정렬되므로 필터 미적용
  List<Report> get filteredDuplicateReports => _duplicateReports;

  List<String> get availableStatuses {
    final seen = <String>{};
    final discovered = <String>[];

    void collect(Iterable<Report> reports) {
      for (final report in reports) {
        final status = _canonicalStatusLabel(report.status);
        if (status.isEmpty || !seen.add(status)) continue;
        discovered.add(status);
      }
    }

    for (final value in _filterStatuses) {
      final status = _canonicalStatusLabel(value);
      if (status.isNotEmpty && seen.add(status)) discovered.add(status);
    }
    collect(_trafficReports);
    collect(_parkingReports);
    collect(_safetyReports);
    collect(_livingReports);
    collect(_otherReports);
    for (final status in _filter.statuses) {
      final trimmed = _canonicalStatusLabel(status);
      if (trimmed.isEmpty || !seen.add(trimmed)) continue;
      discovered.add(trimmed);
    }

    final preferred = _defaultStatusOrder.where(seen.contains).toList();
    final extras =
        discovered
            .where((status) => !_defaultStatusOrder.contains(status))
            .toList()
          ..sort((a, b) => a.compareTo(b));
    return [...preferred, ...extras];
  }

  List<String> get availableLaws {
    final seen = <String>{};
    final discovered = <String>[];
    var hasEmptyLaw = false;

    final keyed = lawKeySearchSupported;
    void collectValue(String value) {
      // 구서버(law_search_v2 없음)는 저장값 완전 일치 — 원문 값(앞뒤 공백 제거)을 그대로 선택지로 둔다.
      final trimmed = value.trim();
      final laws = keyed ? readLaws(value) : [if (trimmed.isNotEmpty) trimmed];
      if (laws.isEmpty || value == kEmptyLawFilterValue) {
        hasEmptyLaw = true;
      } else {
        for (final law in laws) {
          if (seen.add(law)) discovered.add(law);
        }
      }
    }

    void collect(Iterable<Report> reports) {
      for (final report in reports) {
        collectValue(report.law);
      }
    }

    for (final law in _filterLaws) {
      collectValue(law);
    }
    collect(_trafficReports);
    collect(_parkingReports);
    collect(_safetyReports);
    collect(_livingReports);
    collect(_otherReports);

    final selectedLaw = keyed
        ? canonicalLaw(_filter.law.trim())
        : _filter.law.trim();
    if (selectedLaw == kEmptyLawFilterValue) {
      hasEmptyLaw = true;
    } else if (selectedLaw.isNotEmpty && seen.add(selectedLaw)) {
      discovered.add(selectedLaw);
    }

    discovered.sort((a, b) => a.compareTo(b));
    if (hasEmptyLaw) {
      discovered.insert(0, kEmptyLawFilterValue);
    }
    return discovered;
  }

  bool _contains(String source, String query) =>
      ReportFilterSpec.matchesText(source, query);

  String _formatDateOnly(DateTime time) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)}';
  }

  String? _extractDateOnly(String raw) {
    final match = RegExp(r'^(\d{4}-\d{2}-\d{2})').firstMatch(raw.trim());
    return match?.group(1);
  }

  int _compareRecentAnswerReports(Report left, Report right) {
    final leftSynced = left.syncedAt ?? -1;
    final rightSynced = right.syncedAt ?? -1;
    if (leftSynced != rightSynced) {
      return rightSynced.compareTo(leftSynced);
    }
    final responseComp = right.responseDate.compareTo(left.responseDate);
    if (responseComp != 0) return responseComp;
    return right.reportNumber.compareTo(left.reportNumber);
  }

  bool _isRecentAnswerReport(
    Report report, {
    required String lowerBound,
    required String upperBound,
  }) {
    final status = report.status.trim();
    if (!_recentAnswerStatuses.contains(status)) return false;

    final responseDate = _extractDateOnly(report.responseDate);
    if (responseDate == null || responseDate.isEmpty) return false;

    return responseDate.compareTo(lowerBound) >= 0 &&
        responseDate.compareTo(upperBound) <= 0;
  }

  List<Report> _sortRatingReports(Iterable<Report> reports) {
    final items = reports.toList(growable: false);
    items.sort((left, right) {
      final reportNumberComp = right.reportNumber.compareTo(left.reportNumber);
      if (reportNumberComp != 0) return reportNumberComp;
      final syncedLeft = left.syncedAt ?? -1;
      final syncedRight = right.syncedAt ?? -1;
      if (syncedLeft != syncedRight) {
        return syncedRight.compareTo(syncedLeft);
      }
      return right.date.compareTo(left.date);
    });
    return items;
  }

  List<Report> _applyFilter(List<Report> reports, {ReportFilter? filter}) {
    final displaySearch = ReportDisplaySearch(filter ?? _filter);
    final f = displaySearch.rawFilter;
    return reports.where((r) {
      if (!displaySearch.matchesReport(r)) return false;
      if (!_contains(r.name, f.name)) return false;
      if (!_contains(r.reportNumber, f.reportNumber)) return false;
      if (!_contains(r.id, f.id)) return false;
      if (f.ratings.isNotEmpty) {
        final ratingToken = (r.rating == null || r.rating! <= 0)
            ? '__none__'
            : r.rating.toString();
        if (!f.ratings.contains(ratingToken)) return false;
      }
      if (!_contains(r.ratingCause, f.ratingCause)) return false;
      if (f.agencyKey.isNotEmpty) {
        if (registryKeyedAgency(r.agencyCode, r.agency).key != f.agencyKey) {
          return false;
        }
      } else if (!_contains(r.agency, f.agency)) {
        return false;
      }
      if (f.managerExact) {
        if (!ReportFilterSpec.matchesExactText(r.manager, f.manager)) {
          return false;
        }
      } else if (!_contains(r.manager, f.manager)) {
        return false;
      }
      if (!_contains(r.carNumber, f.carNumber)) return false;
      if (!ReportFilterSpec.matchesLaw(
        r.law,
        f.law,
        exact: f.lawExact,
        legacy: !lawKeySearchSupported,
      )) {
        return false;
      }
      if (!_contains(r.location, f.location)) return false;
      if (f.coordinates != null &&
          reportCoordinates(r.latitude, r.longitude) != f.coordinates) {
        return false;
      }
      if (!_contains(r.fineInfo, f.fine)) return false;
      if (!_contains(r.supplementCount.toString(), f.supplementCount)) {
        return false;
      }
      if (!_contains(r.reportContent, f.reportContent)) return false;
      if (!_contains(r.processContent, f.processContent)) return false;
      if (f.statuses.isNotEmpty &&
          !f.statuses.contains(_canonicalStatusLabel(r.status))) {
        return false;
      }
      // 날짜·시각 범위: 서버·웹과 같은 의미(앞자리 비교, 형식이 맞지 않으면 제외 — ReportFilterSpec)
      for (final range in [
        (r.date, f.reportDateStart, f.reportDateEnd, false),
        (r.occurrenceDate, f.occurDateStart, f.occurDateEnd, false),
        (r.responseDate, f.responseDateStart, f.responseDateEnd, false),
        (r.occurrenceTime, f.occurTimeStart, f.occurTimeEnd, true),
      ]) {
        if (!ReportFilterSpec.inRange(
          range.$1,
          range.$2,
          range.$3,
          time: range.$4,
        )) {
          return false;
        }
      }
      if (f.excludePolice && r.agency.contains('경찰')) return false;
      if (f.onlyPolice && !r.agency.contains('경찰')) return false;
      if (f.pollStatus.isNotEmpty && r.pollStatus.trim() != f.pollStatus) {
        return false;
      }
      return true;
    }).toList();
  }

  void setFilter(ReportFilter filter) {
    if (filter == _filter) return;
    _filter = filter;
    notifyListeners();
  }

  void clearFilter() {
    if (_filter == const ReportFilter()) return;
    _filter = const ReportFilter();
    notifyListeners();
  }

  static bool _sameList<T>(List<T> a, List<T> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _sameSet<T>(Set<T> a, Set<T> b) =>
      identical(a, b) || (a.length == b.length && a.containsAll(b));

  Future<void> fetchAppConfig() {
    if (!isConfigured) return Future.value();
    final inFlight = _appConfigLoadFuture;
    if (inFlight != null) return inFlight;
    final future = _fetchAppConfigImpl();
    _appConfigLoadFuture = future;
    return future.whenComplete(() {
      if (identical(_appConfigLoadFuture, future)) {
        _appConfigLoadFuture = null;
      }
    });
  }

  Future<void> _fetchAppConfigImpl() async {
    final epoch = _datasetEpoch;
    if (_appMode == AppMode.standalone) {
      final prefs = await SharedPreferences.getInstance();
      if (epoch != _datasetEpoch) return;
      final exclude = prefs.getBool('standaloneExcludeWithdraw') ?? true;
      final representative =
          prefs.getBool('standaloneUseRepresentativeRecords') ?? true;
      // 값이 같으면 알리지 않는다(SQ-P07 — 매 refreshAll 마다 전체 화면 재빌드 방지).
      if (exclude == _excludeWithdraw &&
          representative == _useRepresentativeRecords) {
        return;
      }
      _excludeWithdraw = exclude;
      _useRepresentativeRecords = representative;
      notifyListeners();
      return;
    }
    try {
      final cfg = await _api.getAppConfig();
      if (epoch != _datasetEpoch) return;
      final exclude = cfg['exclude_withdraw'] as bool? ?? false;
      final representative = cfg['use_representative_records'] as bool? ?? true;
      _serverSearchSupported =
          (cfg['capabilities'] as List? ?? const []).contains(
            ServerContract.reportSearchCapability,
          ) &&
          cfg['report_search_version'] == ServerContract.reportSearchVersion;
      final capabilities = [
        for (final c in (cfg['capabilities'] as List? ?? const [])) '$c',
      ];
      final lawSearch = ServerContract.supportsLawSearch(cfg);
      final lawSearchChanged = lawSearch != _serverLawSearchSupported;
      _serverLawSearchSupported = lawSearch;
      final identitySearch = ServerContract.supportsReportSearchIdentity(cfg);
      final identitySearchChanged =
          identitySearch != _serverIdentitySearchSupported;
      _serverIdentitySearchSupported = identitySearch;
      final rawDetail = ServerContract.supportsRawDetail(cfg);
      final rawDetailChanged = rawDetail != _serverRawDetailSupported;
      _serverRawDetailSupported = rawDetail;
      if (!lawSearchChanged &&
          !identitySearchChanged &&
          !rawDetailChanged &&
          exclude == _excludeWithdraw &&
          representative == _useRepresentativeRecords &&
          _serverCapabilitiesKnown &&
          _sameList(capabilities, _serverCapabilities)) {
        return;
      }
      _excludeWithdraw = exclude;
      _useRepresentativeRecords = representative;
      _serverCapabilities = capabilities;
      _serverCapabilitiesKnown = true;
      notifyListeners();
    } catch (e) {
      // 기능 목록은 "알 수 없음"으로 남는다(게이트 UI 숨김). 다음 refreshAll 이 다시 묻는다.
      debugPrint('[ReportProvider] 서버 앱 설정 조회 실패: $e');
    }
  }

  /// standalone 전용 설정 토글 — SharedPreferences 영속화 + 데이터 재로드
  Future<void> setStandaloneFilter({
    bool? excludeWithdraw,
    bool? useRepresentativeRecords,
  }) async {
    final sourceEpoch = accountConfigEpoch;
    final sourceDatasetEpoch = _datasetEpoch;
    final prefs = await SharedPreferences.getInstance();
    if (sourceEpoch != accountConfigEpoch ||
        sourceDatasetEpoch != _datasetEpoch) {
      return;
    }
    if (excludeWithdraw != null) {
      if (!await prefs.setBool('standaloneExcludeWithdraw', excludeWithdraw)) {
        throw StateError('취하 제외 설정을 저장하지 못했어요.');
      }
    }
    if (useRepresentativeRecords != null) {
      if (!await prefs.setBool(
        'standaloneUseRepresentativeRecords',
        useRepresentativeRecords,
      )) {
        throw StateError('대표건 설정을 저장하지 못했어요.');
      }
    }
    if (sourceEpoch != accountConfigEpoch ||
        sourceDatasetEpoch != _datasetEpoch) {
      return;
    }
    final changed =
        (excludeWithdraw != null && excludeWithdraw != _excludeWithdraw) ||
        (useRepresentativeRecords != null &&
            useRepresentativeRecords != _useRepresentativeRecords);
    _excludeWithdraw = excludeWithdraw ?? _excludeWithdraw;
    _useRepresentativeRecords =
        useRepresentativeRecords ?? _useRepresentativeRecords;
    if (changed) {
      _datasetEpoch++;
      _resetDatasetView();
    }
    notifyListeners();
    await refreshAll();
  }

  Future<void>? _initialization;

  /// Splash timing applies only while the startup database open is pending.
  static final startupDatabasePending = ValueNotifier<bool>(false);

  /// Test only: control the lifetime of the startup open without real I/O.
  @visibleForTesting
  static Future<void> Function()? openDatabaseForInit;

  // Repeated startup callers observe the same open; an unfinished migration is
  // never abandoned/reopened when an interface deadline passes.
  Future<void> init() => _initialization ??= _init();

  Future<void> _init() async {
    try {
      final prefs = await SharedPreferences.getInstance().timeout(
        const Duration(seconds: 5),
      );
      _appMode = AppModeX.fromString(prefs.getString(AppPrefsKeys.appMode));
      _themeMode = AppThemeModeX.fromString(
        prefs.getString(AppPrefsKeys.themeMode),
      );
      _showMapAddressLabels =
          prefs.getBool(AppPrefsKeys.showMapAddressLabels) ?? true;
      _standaloneUsername =
          prefs.getString(AppPrefsKeys.standaloneUsername) ?? '';
      _standalonePhoneNumber =
          prefs.getString(AppPrefsKeys.standalonePhoneNumber) ?? '';
      _isStandaloneDemo =
          prefs.getBool(AppPrefsKeys.standaloneDemoMode) ?? false;
      _baseUrl = prefs.getString(AppPrefsKeys.baseUrl) ?? '';
      _apiKey = prefs.getString(AppPrefsKeys.apiKey) ?? '';
      await prefs.remove(AppPrefsKeys.standaloneKakaoRestApiKey);

      _changesEmittedSub ??= SyncEngine.changesEmitted.listen((_) {
        _pendingChangesNonce++;
        notifyListeners();
      });
      if (!_engineSyncWired) {
        _engineSyncWired = true;
        SyncEngine.runStateChanges.addListener(_onSyncEngineRunningChanged);
      }

      // 시작 화면 업그레이드 표시와 실제 DB 열기를 연결한다(명세 3-4): 17→18 변환이
      // 실제로 일어나는 지점이다. 시작 화면(_StartupLoadingScreen)이 보이는 동안 변환
      // 단계 로그가 남는다. 실패해도 시작을 막지 않는다(뒤 흐름이 표면화한다).
      // 게이트 전에는 설정 로드·DB 열기만 한다. BackgroundLoginCheck 예약·drain·자동 동기화·
      // WsService 시작은 게이트 통과 뒤 onGatePassed() 에서 1회 실행한다.
      startupDatabasePending.value = true;
      try {
        final open = openDatabaseForInit;
        if (open != null) {
          await open();
        } else {
          await LocalDbService.db;
        }
        // 새 프로세스에서도 마지막 최적화 오류를 표시줄에 보인다 — 영속분을 복원한다.
        await DbOptimize.restorePersistedError();
      } catch (e, st) {
        _errorMessage = describeDbFailure(e, includeDetails: false);
        await DbFailureDiagnostics.record(
          e,
          st,
          stage: DbFailureStage.startupOpen,
          dbPath: LocalDbService.getDbPath,
        );
        // Only a settled failure reaches recovery. Pending opens keep startup
        // unready, including beyond the splash's delayed-start notice.
      } finally {
        startupDatabasePending.value = false;
      }
    } catch (e) {
      _errorMessage = '앱을 시작하지 못했어요: $e';
      ReviewPromptService.markSessionError();
    } finally {
      _isInitialized = true;
      notifyListeners();
    }
  }

  /// 테스트 주입용 훅. null 이면 실제 서비스를 부른다.
  /// F18: 게이트 전에는 이 훅들이 호출되지 않아야 한다.
  static Future<void> Function()? scheduleLoginCheckHook;
  static Future<void> Function(PersonalOnlyCapture? startupCapture)?
  drainAndRefreshHook;
  static Future<bool> Function()? startWsServiceHook;

  String ratingCauseDraft = '';
  final _ratingInFlight = <String>{};
  bool _gatePassed = false;
  bool _sharedMaintenanceDeferred = false;

  final _serverPageInFlight =
      <(int, int, bool, String, int, int, String), _PageRead>{};
  bool? _serverSearchSupported;

  Future<bool> supportsServerSearch({bool Function()? isCancelled}) async {
    if (isCancelled?.call() == true) throw const QueryCancelled();
    final known = _serverSearchSupported;
    if (known != null) return known;
    final epoch = _datasetEpoch;
    final cfg = await _api.getAppConfig(isCancelled: isCancelled);
    if (epoch != _datasetEpoch || isCancelled?.call() == true) {
      throw const QueryCancelled();
    }
    _serverLawSearchSupported = ServerContract.supportsLawSearch(cfg);
    _serverIdentitySearchSupported =
        ServerContract.supportsReportSearchIdentity(cfg);
    _serverRawDetailSupported = ServerContract.supportsRawDetail(cfg);
    return _serverSearchSupported =
        (cfg['capabilities'] as List? ?? const []).contains(
          ServerContract.reportSearchCapability,
        ) &&
        cfg['report_search_version'] == ServerContract.reportSearchVersion;
  }

  void _resetDatasetView() {
    _serverSearchSupported = null;
    _serverLawSearchSupported = null;
    _serverIdentitySearchSupported = null;
    _serverRawDetailSupported = null;
    _serverPageInFlight.clear();
    _stats = null;
    _trafficReports = [];
    _parkingReports = [];
    _safetyReports = [];
    _livingReports = [];
    _otherReports = [];
    _duplicateReports = [];
    _watchlistNumbers = {};
    _filterStatuses = [];
    _filterLaws = [];
    _loadedCategories.clear();
    _lastLocalDataStamp = null;
    _summaryLoadFuture = null;
    _categoryLoadFutures.clear();
    _duplicateLoadFuture = null;
    _watchlistLoadFuture = null;
  }

  /// 카카오 인증·동의가 풀리면 Client의 백그라운드 서버 연결도 끊는다.
  void onGateBlocked() {
    SyncEngine.stop();
    StandaloneAuthService.stopKeepAlive();
    unawaited(CommunityUploadHooks.cancelBackgroundJobsNow());
    _datasetEpoch++;
    _resetDatasetView();
    _gatePassed = false;
    _stats = null;
    _trafficReports = [];
    _parkingReports = [];
    _safetyReports = [];
    _livingReports = [];
    _otherReports = [];
    _duplicateReports = [];
    _filterStatuses = [];
    _filterLaws = [];
    _loadedCategories.clear();
    notifyListeners();
    if (_appMode == AppMode.server) {
      unawaited(PermissionService.stopWsService());
    }
  }

  /// 게이트가 ok 로 처음 바뀔 때 1회 + 이후 resume(`CommunityGate.addOnFirstPassed` 연결).
  /// T6 의 `registerBackgroundJobs()`·`catchUp('resume')` 도 여기서 부른다.
  Future<void> onGatePassed() => _onGatePassed();

  Future<void> onPersonalGatePassed() => _onGatePassed(personalOnly: true);

  Future<void> onSharingStartupReady() =>
      _onGatePassed(personalOnly: true, resumeMaintenance: true);

  Future<void> _onGatePassed({
    bool personalOnly = false,
    bool resumeMaintenance = false,
  }) async {
    if (resumeMaintenance) {
      if (!_gatePassed || !_sharedMaintenanceDeferred) return;
    } else {
      if (_gatePassed) return;
      _gatePassed = true;
    }
    _sharedMaintenanceDeferred = false;
    final epoch = _datasetEpoch;
    try {
      if (!isConfigured) return;
      if (resumeMaintenance) {
        await _drainAndRefresh();
        if (epoch == _datasetEpoch) _startDbOptimizeIfNeeded();
        return;
      }
      if (_appMode == AppMode.standalone) {
        if (!_isStandaloneDemo) {
          await StandaloneAuthService.reloadStatus();
          StandaloneAuthService.startKeepAlive();
          if (scheduleLoginCheckHook != null) {
            await scheduleLoginCheckHook!();
          } else {
            unawaited(BackgroundLoginCheck.schedule());
          }
          fetchWatchlistNumbers();
          fetchAppConfig();
          try {
            await refreshAll();
          } catch (_) {
            // 로컬 표시 갱신 실패는 drain·예약을 막지 않는다.
          }
          if (epoch == _datasetEpoch && !_isStandaloneDemo) {
            await _drainAndRefresh();
            // DB 최적화(상세 원본 기반 재파싱, 명세 3절): Standalone 만. done 이면 아무 것도 안 함.
            // fine_estimate 재전송(resendFineEstimateNow)과 별개로 돈다.
            if (epoch == _datasetEpoch) _startDbOptimizeIfNeeded();
          }
        } else {
          try {
            await refreshAll();
          } catch (_) {}
        }
      } else {
        // 안전신고·생활불편 탭이 뜨기 전에 구서버(3분류) 여부를 먼저 안다(Astra 검토 항목 5).
        await refreshServerTaxonomySupport();
        fetchWatchlistNumbers();
        fetchAppConfig();
        if (startWsServiceHook != null) {
          await startWsServiceHook!();
        } else {
          unawaited(PermissionService.startWsService());
        }
      }
      if (!personalOnly) await startSharingWork();
    } catch (e) {
      _errorMessage = '앱을 시작하지 못했어요: $e';
      notifyListeners();
    }
  }

  /// 공유 작업 시작: 업로드·자정 작업 예약, 따라잡기, 과태료 추정 재전송. 게이트 통과와 공유 카드의
  /// 앱 안 회복(시작 때 공용 저장소를 열지 못했던 경우)이 같은 함수를 쓴다.
  ///
  /// 업로드·자정 작업은 공유가 실제로 동작할 때만 시작한다(선택 + 서버 허용).
  /// 미선택·철회 뒤에는 예약하지 않는다. 개인 시작은 공유와 무관하게 돈다.
  /// 공유 판정을 읽지 못하면(로컬 기록 읽기 실패) 개인 시작 오류로 바꾸지 않는다:
  /// 모름은 비활성이 아니므로(D225) 예약을 켜지도 끄지도 않고 원 오류를 진단에 남긴다.
  Future<void> startSharingWork() async {
    final bool sharingActive;
    try {
      sharingActive = await SharingScope.isSharingActive();
    } catch (error) {
      RuntimeDiagnostics.sharingStatusFailure(
        error,
        SharingStatusCheck.startSharingWork,
      );
      return;
    }
    if (sharingActive) {
      await CommunityUploadHooks.registerBackgroundJobsNow();
      await CommunityUploadHooks.catchUpNow('gate-passed');
      // fine_estimate(observation-v5(fine_estimate 추가)) 기존 신고 다시 보내기 — 크롤링 없이 로컬 DB 로 한 번만.
      // Client 는 PC 서버가 올리므로 여기서 부르지 않는다.
      unawaited(CommunityUploadHooks.resendFineEstimateNow());
    } else {
      await CommunityUploadHooks.cancelBackgroundJobsNow();
    }
  }

  /// 테스트·게이트 상실 복귀용. 다음 onGatePassed() 가 다시 실행된다.
  void resetGatePassedForTest() {
    _gatePassed = false;
  }

  @override
  void dispose() {
    _datasetEpoch++;
    _serverPageInFlight.clear();
    _changesEmittedSub?.cancel();
    if (_engineSyncWired) {
      SyncEngine.runStateChanges.removeListener(_onSyncEngineRunningChanged);
    }
    StandaloneAuthService.stopKeepAlive();
    super.dispose();
  }

  /// foreground 복귀 시 호출 (main.dart AppLifecycleState.resumed).
  /// 초기화 필요·진행 중에는 자동 동기화 시작을 막고 조회만 한다.
  Future<void> checkAutoSyncOnResume() async {
    if (_appMode != AppMode.standalone || !isConfigured) return;
    if (_isStandaloneDemo) {
      await refreshAll();
      return;
    }
    if (!_gatePassed) return;
    // 백그라운드 로그인 점검(다른 isolate)이 남긴 결과를 화면에 반영한다.
    await StandaloneAuthService.reloadStatus();
    StandaloneAuthService.startKeepAlive();
    await StandaloneAuthService.refreshSessionIfNeeded();
    // 앱 복귀: 재시도 시각이 지난 공유 업로드를 바로 이어서(초기화 중에도 — 업로드는 수집과 별개).
    if (SyncEngine.sharingStartupBlock == null) {
      CommunityUploadHooks.wakeUploadNow('recovery');
    }
    if (CommunityRebuildGuard.active) return;
    await _drainAndRefresh();
  }

  /// drain 트리거 + UI 갱신. onGatePassed() 와 checkAutoSyncOnResume 공통.
  /// 큐가 비어있으면 drainIfPending 첫 iteration 에서 즉시 break 하므로 비용 거의 없음.
  Future<void> _drainAndRefresh() async {
    final startupBlock = SyncEngine.sharingStartupBlock;
    final startupCapture = startupBlock == null
        ? null
        : PersonalOnlyCapture(startupBlock.captureReason);
    if (startupCapture != null) _sharedMaintenanceDeferred = true;
    if (drainAndRefreshHook != null) {
      await drainAndRefreshHook!(startupCapture);
      return;
    }
    // 수집 판정은 이 isolate의 공유 판정 서비스(D235). 연동한 폰의 자동 수집도 공유 관측을 만든다.
    await StandaloneAutoSyncService.drainIfPending(
      sharing: startupCapture ?? await collectionCaptureJudge(),
    );
    if (startupCapture == null && _appMode == AppMode.standalone) {
      await refreshAll();
    }
  }

  /// DB 교체(백업 복원·서버 DB 가져오기) 완료 뒤 최적화 재판단
  /// (Sol 재검수 R2 #2, 성공·실패 공통 종료에서 호출 — `LocalDbService.onDatabaseReplaced`
  /// 훅·설정 화면 되돌리기/복원 버튼).
  /// Standalone(데모 제외)에서만 `DbOptimize.maybeStart` 로 새 DB 의 메타부터 다시
  /// 판단한다. Client·데모·미설정은 아무 것도 안 한다.
  /// 모드 전환(setConfig/setStandaloneConfig/resetConfig)에서는 부르지 않는다 —
  /// 전환마다 게이트가 리셋돼 뒤따르는 onGatePassed() 가 같은 재판단을 수행한다. 전환
  /// 직후 바로 시작하면 백그라운드 독점을 잡아 뒤따르는 백업·복원이 거부되므로 두지 않는다.
  void reevaluateDbOptimize() {
    if (_appMode == AppMode.standalone && !_isStandaloneDemo) {
      // Standalone: maybeStart 안에서 needsRun 뒤 새 DB 기준으로 표시를 다시
      // 맞춘다(닫힌 DB 를 훅에서 바로 열면 되돌리기 위젯 시험이 끝나지 않는다).
      _startDbOptimizeIfNeeded();
      return;
    }
    // Client·데모·미설정: 최적화는 시작하지 않지만 표시만 새 DB 기준으로 맞춘다.
    unawaited(_reconcileDisplayAsync());
  }

  Future<void> _reconcileDisplayAsync() async {
    try {
      await DbOptimize.resyncDisplayAfterDatabaseReplaced();
    } catch (_) {}
  }

  /// DB 최적화 시작/이어서(Standalone 만, Client 는 서버가 함 — 명세 3-1).
  /// SyncEngine 이 돌고 있으면 끝난 뒤, 초기화(rebuild) 필요 상태면 초기화 우선(서버 wait_for_turn 과 같음).
  bool _dbOptimizeWired = false;
  Future<void>? _stoppingDbOptimize;

  void _startDbOptimizeIfNeeded() {
    if (_appMode != AppMode.standalone ||
        _isStandaloneDemo ||
        SyncEngine.sharingStartupBlock != null) {
      return;
    }
    // 화면 밖 시작 경로(재시도 타이머·동기화 성공 재판단)가 현재 모드를 다시 확인한다.
    DbOptimize.startAllowed ??= () =>
        _appMode == AppMode.standalone &&
        !_isStandaloneDemo &&
        SyncEngine.sharingStartupBlock == null;
    // 보류 starter 는 미리 등록한다 — 앱 재시작 뒤(정적 상태 초기화)에도 기동 경로에서
    // 영속 보류를 꺼내 시작할 수 있게(서버 maybe_start 의 재시작 복구와 같음).
    DbOptimize.manualStarter ??= () async {
      if (SyncEngine.sharingStartupBlock != null) return false;
      return SyncEngine.runDeferredManual(
        sharing: await collectionCaptureJudge(),
      );
    };
    DbOptimize.drainStarter ??= () async {
      if (SyncEngine.sharingStartupBlock != null) return false;
      return StandaloneAutoSyncService.runDeferredDrain(
        sharing: await collectionCaptureJudge(),
      );
    };
    if (!_dbOptimizeWired) {
      _dbOptimizeWired = true;
      DbOptimize.addAfterFinishHook(() async {
        await refreshAll();
      });
    }
    // 최적화의 재파싱 관측도 이 isolate의 수집 판정으로 남긴다(D235).
    final epoch = _datasetEpoch;
    final stopping = _stoppingDbOptimize;
    unawaited(() async {
      await stopping;
      if (identical(_stoppingDbOptimize, stopping)) _stoppingDbOptimize = null;
      if (epoch != _datasetEpoch || SyncEngine.sharingStartupBlock != null) {
        return;
      }
      final sharing = await collectionCaptureJudge();
      if (epoch != _datasetEpoch) return;
      await DbOptimize.maybeStart(
        sharing: sharing,
        isSyncing: () =>
            SyncEngine.isRunning || StandaloneAutoSyncService.isRunning,
        rebuildPending: () async => SyncEngine.rebuildBlocks != null
            ? await SyncEngine.rebuildBlocks!()
            : false,
      );
    }());
  }

  Future<void> setConfig(String url, String key) async {
    SyncEngine.stop();
    if (_appMode == AppMode.standalone) {
      await StandaloneAuthService.clearToken();
    }
    DbOptimize.cancelScheduledRetry();
    StandaloneAuthService.invalidateOperations();
    await PermissionService.stopWsService();
    StandaloneAuthService.stopKeepAlive();
    unawaited(BackgroundLoginCheck.cancel());
    unawaited(
      CommunityUploadHooks.cancelBackgroundJobsNow(),
    ); // Client·데모·초기화: 공유 업로드 작업 해제
    final cleanUrl = url.endsWith('/') ? url.substring(0, url.length - 1) : url;
    _datasetEpoch++;
    _resetDatasetView();
    _forgetServerCapabilities();
    _forgetServerTaxonomySupport();
    ratingCauseDraft = '';
    _appMode = AppMode.server;
    _isStandaloneDemo = false;
    _baseUrl = cleanUrl;
    _apiKey = key;
    _errorMessage = null;
    _filterStatuses = [];
    _filterLaws = [];
    _loadedCategories.clear();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      'native_config_generation',
      (prefs.getInt('native_config_generation') ?? 0) + 1,
    );
    await prefs.setString(AppPrefsKeys.appMode, AppMode.server.name);
    await prefs.setString(AppPrefsKeys.baseUrl, _baseUrl);
    await prefs.setString(AppPrefsKeys.apiKey, _apiKey);
    await prefs.remove(AppPrefsKeys.standaloneDemoMode);
    await LocalDbService.closeDb();

    _preparedOfficialId = null;
    accountConfigEpoch++;
    notifyListeners();
    if (_gatePassed && isConfigured) await PermissionService.startWsService();
  }

  /// 앱 조립 시 CommunityGate의 서버 계약 검증/바인딩 해제를 연결한다.
  /// 실제 계정·DB 교체 세대 — Client 서버 설정 변경([setConfig]), Standalone 계정·데모 전환
  /// ([setStandaloneConfig]), 로그아웃([resetConfig])에서만 올라간다. 표시 필터 변경([setStandaloneFilter])
  /// 으로는 올라가지 않는다 — Standalone 초기화 다시 불러오기의 scope·scopeGeneration(`main.dart`
  /// `standaloneRebuild`·`standaloneRebuildScope`)이 이 값을 본다(Astra 재검수2 검토 항목 4).
  /// DB 복원·서버 DB 가져오기는 여기 얹지 않는다 — `CommunityStore.rotateDataset` 이 돌리는
  /// `local_dataset_id` 자체가 바뀌어 CommunityRebuild 의 scope 비교가 이미 따로 잡아낸다.
  int accountConfigEpoch = 0;
  int? _reauthenticatedAccountEpoch;
  int? get reauthenticatedAccountEpoch => _reauthenticatedAccountEpoch;
  bool _accountRestartPending = false;
  String? _preparedOfficialId;
  Future<bool> Function(String username)? officialAccountNeedsReset;
  Future<bool> Function(String username)? readOfficialAccountNeedsReset;
  Future<void> Function({AccountChangeGuard? guard})? releaseOfficialAccount;

  Future<void> prepareStandaloneAccount(
    String username, {
    Future<bool> Function()? confirmAccountReset,
  }) => _prepareStandaloneAccount(
    username,
    confirmAccountReset: confirmAccountReset,
  );

  Future<void> _prepareStandaloneAccount(
    String username, {
    Future<bool> Function()? confirmAccountReset,
    Future<void> Function(
      SharedPreferences prefs,
      int revision,
      String authenticatedId,
      CommunityStore store,
    )?
    saveReauthentication,
  }) async {
    SyncEngine.stop();
    _stoppingDbOptimize = DbOptimize.requestStop()?.then(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    RawBackfillRuntime.stop();
    StandaloneAuthService.invalidateOperations();
    StandaloneAuthService.stopKeepAlive();
    final credentials = StandaloneAuthService.credentialGeneration;
    final epoch = accountConfigEpoch;
    final candidate = username.trim().toLowerCase();
    final previous =
        _preparedOfficialId ?? _standaloneUsername.trim().toLowerCase();
    final wasDemo = _isStandaloneDemo;
    final localReset = previous.isNotEmpty && previous != candidate && !wasDemo;
    void checkScope() {
      if (epoch != accountConfigEpoch) {
        throw const AccountChangeFailure('provider_changed');
      }
    }

    try {
      if (candidate.isEmpty) {
        throw ForeignDatabaseException('안전신문고 로그인 계정을 확인하지 못했어요.');
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      checkScope();
      final configured = _standaloneUsername.trim().toLowerCase();
      final saved = prefs.getString(AppPrefsKeys.standaloneUsername);
      final sameExistingAccount =
          !wasDemo &&
          _appMode == AppMode.standalone &&
          configured.isNotEmpty &&
          previous == configured &&
          configured == candidate &&
          saved?.trim().toLowerCase() == configured &&
          prefs.getString(AppPrefsKeys.appMode) == AppMode.standalone.name &&
          prefs.getBool(AppPrefsKeys.standaloneDemoMode) != true;
      if (!wasDemo &&
          _appMode == AppMode.standalone &&
          configured.isNotEmpty &&
          previous == candidate &&
          !sameExistingAccount) {
        throw const AccountChangeFailure('configuration_changed');
      }
      final expectedRevision = prefs.getInt('native_config_generation') ?? 0;
      final expectedSession = sameExistingAccount
          ? await StandaloneAuthService.readReauthenticationSession(candidate)
          : null;
      final verifyReauthentication =
          sameExistingAccount &&
              (expectedSession?.ready == true || saveReauthentication != null)
          ? () async {
              checkScope();
              await prefs.reload();
              final current =
                  await StandaloneAuthService.readReauthenticationSession(
                    candidate,
                  );
              checkScope();
              if (StandaloneAuthService.credentialGeneration != credentials ||
                  (prefs.getInt('native_config_generation') ?? 0) !=
                      expectedRevision ||
                  prefs.getString(AppPrefsKeys.appMode) !=
                      AppMode.standalone.name ||
                  prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true ||
                  prefs.getString(AppPrefsKeys.standaloneUsername) != saved ||
                  _appMode != AppMode.standalone ||
                  _isStandaloneDemo ||
                  _standaloneUsername.trim().toLowerCase() != candidate ||
                  (_preparedOfficialId ?? configured) != previous ||
                  expectedSession?.ready != true ||
                  current?.ready != true ||
                  current?.encode() != expectedSession?.encode() ||
                  current?.username.trim().toLowerCase() != candidate) {
                throw const AccountChangeFailure('configuration_changed');
              }
            }
          : null;
      final attempt = RuntimeDiagnostics.nextCall();
      final restart = await LocalDbService.prepareOfficialAccountChange(
        diagnosticAttempt: attempt,
        resetRequired: localReset,
        existingAccountRevision: sameExistingAccount ? expectedRevision : null,
        unknownPreviousAccount:
            !wasDemo && _appMode == AppMode.standalone && previous.isEmpty,
        verifyReauthentication: verifyReauthentication,
        saveReauthentication: saveReauthentication == null
            ? null
            : (store) => saveReauthentication(
                prefs,
                expectedRevision,
                expectedSession!.username,
                store,
              ),
        readRemoteResetRequired: readOfficialAccountNeedsReset == null
            ? null
            : () => readOfficialAccountNeedsReset!(username),
        targetUsername: candidate,
        previousUsername:
            !wasDemo &&
                _appMode == AppMode.standalone &&
                configured == previous &&
                saved?.trim().toLowerCase() == previous
            ? saved
            : null,
        allowCompletedRecovery: localReset,
        requestRestart: _accountRestartPending,
        // 원격(서버 연결) 해제는 개인 변경과 분리한다. 206에 닿지 못해도 개인
        // 계정 변경은 진행하고, 남는 서버 연결은 공유 설정 때 1:1 규칙으로 다룬다.
        // 서버가 분명히 "해제 필요"라고 한 때만 여기서 해제한다.
        remoteResetRequired: () async {
          try {
            return await officialAccountNeedsReset?.call(username) ?? false;
          } on CommunityAccountError catch (e) {
            if (e.serviceUnavailable) return false;
            rethrow;
          }
        },
        checkMemoryScope: () {
          checkScope();
          if (credentials != StandaloneAuthService.credentialGeneration) {
            throw const AccountChangeFailure('credentials_changed');
          }
        },
        releaseBinding: releaseOfficialAccount,
        confirmReset: confirmAccountReset,
        // 공유 판정용 scopeReader: OWNER 공용 로컬 증거 + 엄격 세션 읽기.
        // 조립 없이는 진입 게이트의 거절 문구로 닫는다(조용히 통과 금지).
        // AuthFenceWait를 그대로 두지 않는 이유: 계정 변경 호출부는 거절을
        // ForeignDatabaseException 문구로 보여 주기로 돼 있다.
        scopeReader: (store) {
          try {
            return CommunityWiring.sharedScopeReaderFor(
              store,
              readLocal: LocalDbService.readLocalSharedEvidence,
            );
          } on AuthFenceWait catch (error) {
            RuntimeDiagnostics.emit(
              RuntimeDiagEvent.owner,
              RuntimeDiagStage.error,
              code: 'transition_provider_unavailable',
              call: attempt,
              error: error,
            );
            throw ForeignDatabaseException(
              '공유 상태를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.',
            );
          }
        },
      );
      if (localReset) {
        await StandaloneAuthService.clearOtherAccountSession(username);
      }
      checkScope();
      _preparedOfficialId = candidate;
      _accountRestartPending = _accountRestartPending || restart;
    } catch (_) {
      final preserve =
          !localReset &&
          previous.isNotEmpty &&
          previous == candidate &&
          !wasDemo &&
          await _hasStoredOfficialSession(previous);
      // Do not clear credentials installed by a newer login while we waited.
      if (!preserve &&
          credentials == StandaloneAuthService.credentialGeneration) {
        await StandaloneAuthService.clearToken();
      }
      rethrow;
    }
  }

  Future<bool> _hasStoredOfficialSession(String username) async {
    try {
      return await StandaloneAuthService.readReauthenticationSession(
            username,
          ) !=
          null;
    } catch (_) {
      // Unreadable credentials cannot be proved to belong to this account.
      return false;
    }
  }

  Future<void> setStandaloneConfig(
    String username, {
    required String phoneNumber,
    bool isDemoMode = false,
    Future<bool> Function()? confirmAccountReset,
  }) async {
    SyncEngine.stop();
    StandaloneAuthService.invalidateOperations();
    await PermissionService.stopWsService();
    if (!isDemoMode) {
      final phone = phoneNumber.replaceAll(RegExp(r'[^0-9]'), '');
      String? reauthenticated;
      await _prepareStandaloneAccount(
        username,
        confirmAccountReset: confirmAccountReset,
        saveReauthentication: (prefs, revision, authenticatedId, store) async {
          final completeReceipt =
              await PostBindReapproval.prepareOfficialSaveReceipt(
                store,
                prefs,
                username: authenticatedId,
                previous: revision,
              );
          if (!await prefs.setString(
                AppPrefsKeys.standalonePhoneNumber,
                phone,
              ) ||
              (prefs.getString(AppPrefsKeys.standaloneUsername) !=
                      authenticatedId &&
                  !await prefs.setString(
                    AppPrefsKeys.standaloneUsername,
                    authenticatedId,
                  )) ||
              !await prefs.setInt('native_config_generation', revision + 1)) {
            throw const AccountChangeFailure('configuration_changed');
          }
          await completeReceipt?.call();
          reauthenticated = authenticatedId;
        },
      );
      if (reauthenticated case final String account) {
        _standaloneUsername = account;
        _standalonePhoneNumber = phone;
        _preparedOfficialId = null;
        _accountRestartPending = false;
        _datasetEpoch++;
        accountConfigEpoch++;
        _reauthenticatedAccountEpoch = accountConfigEpoch;
        _gatePassed = false;
        notifyListeners();
        return;
      }
    }
    final wasStandaloneLive =
        _appMode == AppMode.standalone && !_isStandaloneDemo;
    if (!wasStandaloneLive) _gatePassed = false;
    if (isDemoMode) {
      StandaloneAuthService.stopKeepAlive();
      await StandaloneAuthService.clearToken();
      unawaited(BackgroundLoginCheck.cancel());
      unawaited(
        CommunityUploadHooks.cancelBackgroundJobsNow(),
      ); // 데모: 공유 업로드 작업 해제
    } else {
      // 새 모드의 게이트를 통과한 뒤 keep-alive·예약을 시작한다.
      if (!_gatePassed) {
        StandaloneAuthService.stopKeepAlive();
      }
    }
    _gatePassed = false;
    _datasetEpoch++;
    _resetDatasetView();
    _forgetServerCapabilities();
    _forgetServerTaxonomySupport();
    ratingCauseDraft = '';
    _appMode = AppMode.standalone;
    _standaloneUsername = username;
    _standalonePhoneNumber = isDemoMode
        ? phoneNumber.trim()
        : phoneNumber.replaceAll(RegExp(r'[^0-9]'), '');
    _isStandaloneDemo = isDemoMode;
    _errorMessage = null;
    _filterStatuses = [];
    _filterLaws = [];
    _loadedCategories.clear();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      'native_config_generation',
      (prefs.getInt('native_config_generation') ?? 0) + 1,
    );
    await prefs.setString(AppPrefsKeys.appMode, AppMode.standalone.name);
    await prefs.setString(AppPrefsKeys.standaloneUsername, username);
    await prefs.setString(
      AppPrefsKeys.standalonePhoneNumber,
      _standalonePhoneNumber,
    );
    final wasDemo = prefs.getBool(AppPrefsKeys.standaloneDemoMode) ?? false;
    await prefs.setBool(AppPrefsKeys.standaloneDemoMode, isDemoMode);
    if (wasDemo != isDemoMode) {
      await LocalDbService.closeDb(); // 데모 ↔ 실제 DB 파일 전환(M-24)
    }

    if (!isDemoMode && _accountRestartPending) {
      // Reapplied under admission by prepareStandaloneAccount, including after
      // an intervening import. No unguarded DB reopen is needed here.
      _accountRestartPending = false;
    }
    _preparedOfficialId = null;
    accountConfigEpoch++;
    notifyListeners();
  }

  Future<void> setShowMapAddressLabels(bool value) async {
    if (_showMapAddressLabels == value) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.showMapAddressLabels, value);
    _showMapAddressLabels = value;
    notifyListeners();
  }

  Future<void> setThemeMode(AppThemeMode value) async {
    if (_themeMode == value) return;
    _themeMode = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.themeMode, value.name);
    notifyListeners();
  }

  Future<void> resetConfig() async {
    // Close canonical authority before any mode/settings identity effects.
    // Missing transition protection is a Wait, never a successful reset.
    await CommunityAuthService.instance.clearForModeChange();
    SyncEngine.stop();
    DbOptimize.cancelScheduledRetry();
    StandaloneAuthService.invalidateOperations();
    await PermissionService.stopWsService();
    _gatePassed = false;
    StandaloneAuthService.stopKeepAlive();
    unawaited(BackgroundLoginCheck.cancel());
    unawaited(
      CommunityUploadHooks.cancelBackgroundJobsNow(),
    ); // Client·데모·초기화: 공유 업로드 작업 해제
    _datasetEpoch++;
    _resetDatasetView();
    ratingCauseDraft = '';
    _appMode = AppMode.server;
    _baseUrl = '';
    _apiKey = '';
    _standaloneUsername = '';
    _standalonePhoneNumber = '';
    _isStandaloneDemo = false;
    _stats = null;
    _trafficReports = [];
    _parkingReports = [];
    _safetyReports = [];
    _livingReports = [];
    _otherReports = [];
    _duplicateReports = [];
    _watchlistNumbers = {};
    _filterStatuses = [];
    _filterLaws = [];
    _loadedCategories.clear();
    _errorMessage = null;

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      'native_config_generation',
      (prefs.getInt('native_config_generation') ?? 0) + 1,
    );
    await prefs.remove(AppPrefsKeys.appMode);
    await prefs.remove(AppPrefsKeys.baseUrl);
    await prefs.remove(AppPrefsKeys.apiKey);
    await prefs.remove(AppPrefsKeys.standaloneKakaoRestApiKey);
    await prefs.remove(AppPrefsKeys.standaloneUsername);
    await prefs.remove(AppPrefsKeys.standalonePhoneNumber);
    await prefs.remove(AppPrefsKeys.standaloneDemoMode);
    await StandaloneAuthService.clearToken();
    // 실제 모드 변경: Standalone 커뮤니티 세션·대기 로그인을 지운다(M05). 서버의 커뮤니티 계정은 건드리지 않는다.
    _forgetServerCapabilities();
    _forgetServerTaxonomySupport();
    await LocalDbService.closeDb();

    _preparedOfficialId = null;
    accountConfigEpoch++;
    notifyListeners();
  }

  ApiService get _api => ApiService(baseUrl: _baseUrl, apiKey: _apiKey);

  DashboardStats _normalizeSummaryForFilters(DashboardStats stats) {
    if (stats.excludeWithdraw != true) return stats;
    return stats.copyWith(
      recentAnswers: stats.recentAnswers
          .where((report) => report.status != '취하')
          .toList(),
      watchlist: stats.watchlist
          .where((report) => report.status != '취하')
          .toList(),
    );
  }

  Future<void> fetchSummary() {
    if (!isConfigured) return Future.value();
    final inFlight = _summaryLoadFuture;
    if (inFlight != null) return inFlight;
    final future = _fetchSummaryImpl();
    _summaryLoadFuture = future;
    return future.whenComplete(() {
      if (identical(_summaryLoadFuture, future)) {
        _summaryLoadFuture = null;
      }
    });
  }

  /// 조회 하나를 시작한다. 다른 조회가 이미 돌고 있으면 [isLoading] 은 그대로라 알리지 않는다.
  void _beginLoad({bool clearError = false}) {
    final changed = _loadingCount == 0 || (clearError && _errorMessage != null);
    _loadingCount++;
    if (clearError) _errorMessage = null;
    if (changed) notifyListeners();
  }

  /// 조회 하나를 끝낸다. 자료셋이 바뀐 뒤 끝난 조회도 개수는 줄인다(스피너가 남지 않게).
  /// [notify] 가 false 면(이전 자료셋의 결과) 결과 반영 없이 개수만 맞춘다.
  void _endLoad({required bool notify}) {
    if (_loadingCount > 0) _loadingCount--;
    if (notify || _loadingCount == 0) notifyListeners();
  }

  Future<void> _fetchSummaryImpl() async {
    final epoch = _datasetEpoch;
    _beginLoad(clearError: true);
    try {
      DashboardStats result;
      if (_appMode == AppMode.standalone) {
        result = _normalizeSummaryForFilters(
          await LocalDbService.computeSummary(
            excludeWithdraw: _excludeWithdraw,
            useRepresentativeRecords: _useRepresentativeRecords,
            isCancelled: () => epoch != _datasetEpoch,
          ),
        );
      } else {
        result = _normalizeSummaryForFilters(
          await _api.getSummary().timeout(
            const Duration(seconds: 5),
            onTimeout: () {
              throw Exception('서버 응답 지연');
            },
          ),
        );
      }
      if (epoch != _datasetEpoch) return;
      PerformanceTrace.sync('summary.provider_update', () => _stats = result);
    } catch (e) {
      if (epoch != _datasetEpoch) return;
      _errorMessage = _appMode == AppMode.standalone
          ? '휴대폰 DB 오류: $e'
          : '서버에 연결하지 못했어요: $e';
      _stats = null;
    } finally {
      _endLoad(notify: epoch == _datasetEpoch);
    }
  }

  /// 이 기기 DB에서 한 페이지를 읽는다. Standalone 목록의 단일 조회 경로다.
  Future<({List<Report> reports, int total})> readReportPage({
    String category = 'all',
    String scope = '',
    String? metric,
    String? missingAddress,
    String? answerYear,
    ReportFilter filter = const ReportFilter(),
    int page = 0,
    int pageSize = 200,
    bool Function()? isCancelled,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    ReportSort sort = ReportSort.defaults,
    bool groupPage = false,
    bool compact = false,
  }) => LocalDbService.getReportPage(
    category: category,
    scope: scope,
    metric: metric,
    missingAddress: missingAddress,
    answerYear: answerYear,
    filter: filter,
    page: page,
    pageSize: pageSize,
    isCancelled: isCancelled,
    excludeWithdraw: excludeWithdraw,
    useRepresentativeRecords: useRepresentativeRecords,
    sort: sort,
    groupPage: groupPage,
    compact: compact,
  );

  /// 카테고리 별 fetch 공통 경로 — 모드 분기와 결과 저장만 다르고 형태는 동일.
  /// `traffic` / `parking` / `other` 만 정식 카테고리. 알 수 없는 값은 무시.
  Future<({List<Report> reports, int total})> readServerPage(
    String category, {
    int offset = 0,
    int limit = 200,
    bool Function()? isCancelled,
  }) => _readServerPageShared(
    category,
    offset: offset,
    limit: limit,
    isCancelled: isCancelled,
  );

  Future<({List<Report> reports, int total})> readServerSearchPage(
    String category, {
    required ReportFilter filter,
    int offset = 0,
    int limit = 200,
    bool Function()? isCancelled,
  }) => _readServerPageShared(
    category,
    offset: offset,
    limit: limit,
    // law_search_v2 를 모르는 서버는 lawExact 를 400 으로 거절한다 — 그 서버의 법규는 원래 저장값 완전 일치다.
    searchFilter: filter.copyWith(
      lawExact: lawKeySearchSupported && filter.lawExact,
      agencyKey: reportSearchIdentitySupported ? filter.agencyKey : '',
      managerExact: reportSearchIdentitySupported && filter.managerExact,
    ),
    isCancelled: isCancelled,
  );

  Future<({List<Report> reports, int total})> _readServerPageShared(
    String category, {
    int offset = 0,
    int limit = 200,
    ReportFilter? searchFilter,
    bool Function()? isCancelled,
  }) {
    final epoch = _datasetEpoch;
    // 자료가 바뀐 뒤의 요청은 바뀌기 전에 시작한 요청을 공유하지 않는다(SQ-P02: 통계 탭 신호가 아닌 dataRevision).
    final key = (
      epoch,
      _dataRevision,
      _useRepresentativeRecords,
      category,
      offset,
      limit,
      searchFilter == null ? '' : jsonEncode(searchFilter.toSearchJson()),
    );
    final reader = isCancelled ?? () => false;
    var owner = _serverPageInFlight[key];
    if (owner == null || owner.cancelled) {
      final next = _PageRead();
      next.readers.add(reader);
      bool cancelled() {
        if (epoch != _datasetEpoch || next.readers.every((r) => r())) {
          next.cancelled = true;
        }
        return next.cancelled;
      }

      next.future =
          _readServerPageOwned(
            category,
            offset: offset,
            limit: limit,
            searchFilter: searchFilter,
            isCancelled: cancelled,
          ).whenComplete(() {
            if (identical(_serverPageInFlight[key], next)) {
              _serverPageInFlight.remove(key);
            }
          });
      _serverPageInFlight[key] = next;
      owner = next;
    } else {
      owner.readers.add(reader);
    }
    final pending = owner;
    return pending.future.whenComplete(() => pending.readers.remove(reader));
  }

  Future<({List<Report> reports, int total})> _readServerPageOwned(
    String category, {
    int offset = 0,
    int limit = 200,
    ReportFilter? searchFilter,
    bool Function()? isCancelled,
  }) async {
    // 구서버(3분류, Astra 검토 항목 5) 는 안전신고·생활불편 엔드포인트가 없다(400). 안전신고·생활불편은
    // 구서버에서 원래 '기타'에 있었으므로 — 미확인이면 먼저 확인을 기다리고(Astra 검토 항목 5-A), 구서버로
    // 확정되면 요청 자체를 보내지 않고 빈 목록으로 본다.
    if (searchFilter == null && await _shouldSkipLegacyOnlyCategory(category)) {
      return (reports: const <Report>[], total: 0);
    }
    final epoch = _datasetEpoch;
    final page = searchFilter != null
        ? await _api.getReportsPage(
            category,
            offset: offset,
            limit: limit,
            dedupe: _useRepresentativeRecords ? 'canonical' : 'raw',
            searchFilter: searchFilter,
            isCancelled: isCancelled,
          )
        : await _getReportsPageLegacyAware(
            category,
            offset: offset,
            limit: limit,
            dedupe: _useRepresentativeRecords ? 'canonical' : 'raw',
            isCancelled: isCancelled,
          );
    if (epoch == _datasetEpoch) {
      // Preserve custom values discovered on visible pages; keep only metadata.
      _filterStatuses = {
        ..._filterStatuses,
        ...page.reports.map((r) => r.status),
      }.toList();
      _filterLaws = {
        ..._filterLaws,
        ...page.reports.map((r) => r.law),
      }.toList();
    }
    return page;
  }

  Future<void> fetchCategoryReports(String category) {
    if (!isConfigured || !_kCoreCategories.contains(category)) {
      return Future.value();
    }
    final inFlight = _categoryLoadFutures[category];
    if (inFlight != null) return inFlight;
    final future = _fetchCategoryReportsImpl(category);
    _categoryLoadFutures[category] = future;
    return future.whenComplete(() {
      if (identical(_categoryLoadFutures[category], future)) {
        _categoryLoadFutures.remove(category);
      }
    });
  }

  Future<void> _fetchCategoryReportsImpl(String category) async {
    final epoch = _datasetEpoch;
    _beginLoad();
    try {
      final page = _appMode == AppMode.standalone
          ? await LocalDbService.getReportPage(
              category: category,
              excludeWithdraw: _excludeWithdraw,
              useRepresentativeRecords: _useRepresentativeRecords,
            )
          : await readServerPage(category);
      final reports = page.reports;
      if (epoch != _datasetEpoch) return;
      switch (category) {
        case 'traffic':
          _trafficReports = reports;
          break;
        case 'parking':
          _parkingReports = reports;
          break;
        case 'safety':
          _safetyReports = reports;
          break;
        case 'living':
          _livingReports = reports;
          break;
        case 'other':
          _otherReports = reports;
          break;
      }
      _loadedCategories.add(category);
    } catch (e) {
      if (epoch != _datasetEpoch) return;
      _errorMessage = '${_categoryLabel(category)} 내역을 불러오지 못했어요: $e';
      ReviewPromptService.markSessionError();
    } finally {
      _endLoad(notify: epoch == _datasetEpoch);
    }
  }

  /// 분류 라벨(`report_category.CATEGORY_LABELS` 와 같다, 2026-10-11 5분류).
  static String _categoryLabel(String category) {
    switch (category) {
      case 'traffic':
        return '교통위반';
      case 'parking':
        return '주정차위반';
      case 'safety':
        return '안전신고';
      case 'living':
        return '생활불편';
      case 'other':
        return '기타';
      default:
        return category;
    }
  }

  /// 화면이 분류 라벨을 직접 하드코딩하지 않도록 공개한다(탭·칩 등).
  static String categoryLabel(String category) => _categoryLabel(category);

  // 기존 API 호환 — 화면 측은 카테고리 이름을 직접 알지 않아도 되도록 thin wrapper 유지.
  Future<void> fetchTrafficReports() => fetchCategoryReports('traffic');
  Future<void> fetchParkingReports() => fetchCategoryReports('parking');
  Future<void> fetchSafetyReports() => fetchCategoryReports('safety');
  Future<void> fetchLivingReports() => fetchCategoryReports('living');
  Future<void> fetchOtherReports() => fetchCategoryReports('other');

  Future<void> fetchDuplicateReports() {
    if (!isConfigured) return Future.value();
    final inFlight = _duplicateLoadFuture;
    if (inFlight != null) return inFlight;
    final future = _fetchDuplicateReportsImpl();
    _duplicateLoadFuture = future;
    return future.whenComplete(() {
      if (identical(_duplicateLoadFuture, future)) {
        _duplicateLoadFuture = null;
      }
    });
  }

  Future<void> _fetchDuplicateReportsImpl() async {
    final epoch = _datasetEpoch;
    _beginLoad();
    try {
      if (_appMode == AppMode.standalone) {
        final loaded = await LocalDbService.getDuplicateVehicleReports(
          excludeWithdraw: _excludeWithdraw,
        );
        if (epoch != _datasetEpoch) return;
        _duplicateReports = loaded;
      } else {
        final loaded = await _api.getReports('duplicates');
        if (epoch != _datasetEpoch) return;
        _duplicateReports = loaded;
      }
    } catch (e) {
      if (epoch != _datasetEpoch) return;
      _errorMessage = '중복차량 내역을 불러오지 못했어요: $e';
      ReviewPromptService.markSessionError();
    } finally {
      _endLoad(notify: epoch == _datasetEpoch);
    }
  }

  Future<void> fetchWatchlistNumbers() {
    if (!isConfigured) return Future.value();
    final inFlight = _watchlistLoadFuture;
    if (inFlight != null) return inFlight;
    final future = _fetchWatchlistNumbersImpl();
    _watchlistLoadFuture = future;
    return future.whenComplete(() {
      if (identical(_watchlistLoadFuture, future)) {
        _watchlistLoadFuture = null;
      }
    });
  }

  Future<void> _fetchWatchlistNumbersImpl() async {
    final epoch = _datasetEpoch;
    try {
      final Set<String> numbers;
      if (_appMode == AppMode.standalone) {
        numbers = await LocalDbService.getWatchlistNumbers();
      } else {
        final reports = await _api.getWatchlist();
        numbers = reports.map((r) => r.reportNumber).toSet();
      }
      if (epoch != _datasetEpoch) return;
      // 같은 목록이면 알리지 않는다(SQ-P07).
      if (_sameSet(numbers, _watchlistNumbers)) return;
      _watchlistNumbers = numbers;
      notifyListeners();
    } catch (_) {}
  }

  /// 감시 목록 추가·해제(SQ-B10). 요청 중 모드·서버·자료셋이 바뀌면([datasetEpoch]) 결과를 새 자료셋에 쓰지 않는다.
  /// 같은 Set 을 제자리에서 바꾸지 않고 새 Set 을 넣어, 이전 값을 들고 비교하는 화면이 변경을 알아채게 한다.
  Future<void> addToWatchlist(List<String> reportNumbers) =>
      _changeWatchlist(reportNumbers, add: true);

  Future<void> removeFromWatchlist(List<String> reportNumbers) =>
      _changeWatchlist(reportNumbers, add: false);

  Future<void> _changeWatchlist(
    List<String> reportNumbers, {
    required bool add,
  }) async {
    final epoch = _datasetEpoch;
    final Set<String> next;
    if (_appMode == AppMode.standalone) {
      next = await LocalDbService.changeWatchlist(
        add: add ? reportNumbers : const [],
        remove: add ? const [] : reportNumbers,
      );
      if (epoch != _datasetEpoch) return;
    } else {
      await _api.updateWatchlist(reportNumbers, add: add);
      if (epoch != _datasetEpoch) return;
      next = add
          ? {..._watchlistNumbers, ...reportNumbers}
          : ({..._watchlistNumbers}..removeAll(reportNumbers));
    }
    _watchlistNumbers = next;
    notifyListeners();
  }

  Future<void> enqueueCrawl(String reportNumber) async {
    await _api.enqueueCrawl(reportNumber);
  }

  Future<void> ensureCategoryReportsLoaded({bool forceRefresh = false}) async {
    if (!isConfigured) return;

    final pending = _kCoreCategories
        .where((c) => forceRefresh || !_loadedCategories.contains(c))
        .toList();
    if (pending.isEmpty) return;

    if (_appMode == AppMode.standalone) {
      // Standalone 은 sqflite 단일 connection 이라 직렬 실행. (자세한 배경은 CLAUDE.md
      // 의 "refreshAll 직렬화" 절 참조.)
      for (final c in pending) {
        await fetchCategoryReports(c);
      }
      return;
    }

    await Future.wait(pending.map(fetchCategoryReports));
  }

  Future<void> refreshSummaryAndRecentAnswers() async {
    if (!isConfigured) return;
    await fetchSummary();
  }

  Future<void> startCrawlQueue(List<String> reportNumbers) async {
    // 큐 지정 크롤링은 목록 전체를 다시 보지 않는다 — 모드는 full 로 보낸다(예전 설정의 min 은 레거시 전용이라 없앰)
    await _api.startCrawl(
      crawlMode: 'full',
      queueList: reportNumbers.join('\n'),
    );
  }

  Future<RatingBatchResult> submitRatings(
    List<Report> reports, {
    required int score,
    String cause = '',
  }) async {
    final numbers = reports.map((r) => r.reportNumber).toSet();
    if (numbers.any(_ratingInFlight.contains)) {
      throw StateError('이미 별점을 주는 신고가 있어요. 끝난 뒤 다시 시도해 주세요.');
    }
    _ratingInFlight.addAll(numbers);
    final epoch = _datasetEpoch;
    try {
      final result = await RatingService.submit(
        appMode: _appMode,
        selectedReports: reports,
        score: score,
        cause: ratingCauseSupported ? cause : '',
        api: _appMode == AppMode.server ? _api : null,
        isStandaloneDemo: _isStandaloneDemo,
      );

      if (epoch != _datasetEpoch) return result;
      if (result.failureCount == 0 && ratingCauseDraft == cause) {
        ratingCauseDraft = '';
      }
      try {
        await refreshAll();
        final reportLookup = <String, Report>{};
        for (final report in [
          ..._trafficReports,
          ..._parkingReports,
          ..._safetyReports,
          ..._livingReports,
          ..._otherReports,
          ..._duplicateReports,
        ]) {
          reportLookup[report.reportNumber] = report;
        }
        return result.enrichWithReports(reportLookup);
      } catch (_) {
        return result;
      }
    } finally {
      _ratingInFlight.removeAll(numbers);
    }
  }

  Future<void> _refreshSummaryAfterMutation(int epoch) async {
    final pending = _summaryLoadFuture;
    if (pending != null) await pending;
    if (epoch != _datasetEpoch) return;
    if (identical(_summaryLoadFuture, pending)) {
      _summaryLoadFuture = null;
    }
    // A pre-mutation read may have completed after sync/filter refresh began.
    // Read again; unchanged revisions hit the compact cache.
    await fetchSummary();
  }

  Future<void> refreshAll() async {
    if (!isConfigured) return;
    final epoch = _datasetEpoch;
    _errorMessage = null;
    if (_appMode == AppMode.standalone) {
      // sqflite 는 단일 connection 으로 모든 작업을 직렬화하므로
      // 병렬 읽기는 같은 native 큐에서 서로 기다리므로 순차 실행한다.
      await _refreshSummaryAfterMutation(epoch);
      for (final c in _loadedCategories.toList()) {
        await fetchCategoryReports(c);
      }
      if (_duplicateReports.isNotEmpty) await fetchDuplicateReports();
      await fetchWatchlistNumbers();
      // 업데이트 뒤 한 번 훑기: 촬영 시각을 아직 못 읽은 주정차 사진(6개월 이내). 대상이 없으면 바로 끝난다.
      if (!_isStandaloneDemo && SyncEngine.sharingStartupBlock == null) {
        unawaited(
          MaintenanceService.startPhotoBackfill(
            share: PhotoShareGate.of(SharingScope.service),
          ),
        );
      }
    } else {
      await Future.wait([
        _refreshSummaryAfterMutation(epoch),
        ..._loadedCategories.toList().map(fetchCategoryReports),
        fetchWatchlistNumbers(),
        fetchAppConfig(),
        refreshServerTaxonomySupport(),
      ]);
    }
    if (epoch != _datasetEpoch) return;
    // SQ-P02: 자료가 실제로 바뀐 때만 화면들에 다시 읽으라고 알린다.
    // Standalone 은 DB 쓰기 표시(연결·쓰기 revision·data_version)로 판정한다 — 앱 복귀처럼 대기열이 비어 아무것도
    // 쓰지 않은 refreshAll 은 목록·지도·통계를 다시 읽게 하지 않는다. 표시를 읽지 못하면 바뀐 것으로 본다.
    // Client 의 refreshAll 은 변경(크롤링 완료·별점·수정·DB 가져오기)이나 사용자 요청 뒤에만 불리므로 바뀐 것으로 본다.
    if (_appMode == AppMode.standalone) {
      String? stamp;
      try {
        stamp = await LocalDbService.readDataStamp();
      } catch (_) {
        stamp = null;
      }
      if (epoch != _datasetEpoch) return;
      if (stamp != null && stamp == _lastLocalDataStamp) return;
      _lastLocalDataStamp = stamp;
    }
    markDataChanged();
  }

  /// Client 모드 하단 표시줄용: 서버의 한 번 훑기 작업 진행. 구서버·오류면 null.
  Future<Map<String, dynamic>?> fetchMaintenanceStatus() =>
      _api.fetchMaintenanceStatus();

  bool matchesFilter(Report report, {ReportFilter? filter}) =>
      _applyFilter([report], filter: filter).isNotEmpty;

  List<Report> applyFilterToReports(List<Report> reports) =>
      _applyFilter(reports);
}
