import 'package:flutter/foundation.dart';

import '../models/app_mode.dart';
import '../models/auto_rating_config.dart';
import '../models/rating_batch_result.dart';
import '../models/report.dart';
import 'local_db_service.dart';
import 'official_ios_failure.dart';
import 'rating_service.dart';
import 'report_policy.dart';
import 'standalone_auth_service.dart';

typedef AutoRatingPageLoader =
    Future<({List<Report> reports, int total})> Function({
      required int page,
      required int pageSize,
    });

typedef AutoRatingSubmitter =
    Future<RatingBatchResult> Function({
      required AppMode appMode,
      required List<Report> selectedReports,
      required int score,
      required bool isStandaloneDemo,
      required bool stopOnFailure,
    });

/// 자동 별점 실행 결과. 화면·로그에 같은 문구를 쓴다.
class AutoRatingRunSummary {
  const AutoRatingRunSummary({
    this.sent = 0,
    this.excluded = 0,
    this.stoppedByRateLimit = false,
    this.stoppedByError = false,
    this.stoppedByRequest = false,
    this.errorReason,
    this.notice,
    this.at,
  });

  final int sent;
  final int excluded;
  final bool stoppedByRateLimit;
  final bool stoppedByError;
  final bool stoppedByRequest;
  final String? errorReason;
  final String? notice;
  final DateTime? at;

  bool get didRun => notice == null;

  String get message {
    if (notice != null) return notice!;
    if (stoppedByRequest) {
      return sent > 0
          ? "자동 별점: 동기화를 멈춰서 $sent건 보낸 뒤 멈췄어요. 남은 신고는 나중에 '자동 별점 제출하기'를 누르면 이어서 보내요."
          : "자동 별점: 동기화를 멈춰서 자동 별점도 멈췄어요. 남은 신고는 나중에 '자동 별점 제출하기'를 누르면 이어서 보내요.";
    }
    if (stoppedByRateLimit) {
      return sent > 0
          ? "자동 별점: $sent건 보낸 뒤 요청이 많아 멈췄어요 (429). 남은 신고는 나중에 '자동 별점 제출하기'를 누르면 이어서 보내요."
          : "자동 별점: 요청이 많아 멈췄어요 (429). 남은 신고는 나중에 '자동 별점 제출하기'를 누르면 이어서 보내요.";
    }
    if (stoppedByError) {
      final reason = (errorReason == null || errorReason!.trim().isEmpty)
          ? '알 수 없는 오류예요'
          : errorReason!.trim();
      return sent > 0
          ? "자동 별점: $sent건 보낸 뒤 오류가 생겨 멈췄어요 ($reason). 남은 신고는 나중에 '자동 별점 제출하기'를 누르면 이어서 보내요."
          : "자동 별점: 오류가 생겨 멈췄어요 ($reason). 남은 신고는 나중에 '자동 별점 제출하기'를 누르면 이어서 보내요.";
    }
    if (sent == 0) return '자동 별점: 새로 보낼 신고가 없어요.';
    if (excluded > 0) {
      return '자동 별점: $sent건 보냈어요 (이미 별점 준 $excluded건 제외).';
    }
    return '자동 별점: $sent건 보냈어요.';
  }
}

/// 동기화 뒤 자동 별점. 제출은 반드시 [RatingService.submit] 의 같은 경로를 쓴다.
class AutoRatingService {
  AutoRatingService._();

  static final ValueNotifier<bool> isRunning = ValueNotifier<bool>(false);
  static final ValueNotifier<AutoRatingRunSummary?> lastSummary =
      ValueNotifier<AutoRatingRunSummary?>(null);

  static bool _running = false;

  @visibleForTesting
  static AutoRatingPageLoader? reportPageLoaderForTest;
  @visibleForTesting
  static AutoRatingSubmitter? submitForTest;
  @visibleForTesting
  static Future<List<String>> Function()? managerLoaderForTest;

  @visibleForTesting
  static void resetForTest() {
    _running = false;
    isRunning.value = false;
    lastSummary.value = null;
    reportPageLoaderForTest = null;
    submitForTest = null;
    managerLoaderForTest = null;
  }

  /// 내 신고의 실제 담당자 목록(공백·빈 값·'미지정' 제외, 가나다 정렬).
  static Future<List<String>> loadDistinctManagers() async {
    final injected = managerLoaderForTest;
    if (injected != null) return injected();
    final db = await LocalDbService.db;
    final rows = await db.rawQuery(
      'SELECT DISTINCT trim(IFNULL(담당자,\'\')) AS manager '
      'FROM ${LocalDbService.effectiveReportsView}',
    );
    final managers = <String>{};
    for (final row in rows) {
      final manager = ReportPolicy.norm(row['manager']);
      if (manager.isEmpty || manager == '미지정') continue;
      managers.add(manager);
    }
    final sorted = managers.toList()..sort();
    return sorted;
  }

  /// 직접 동기화가 끝난 뒤 호출된다. 꺼짐·규칙 없음·데모면 API 호출 없이 끝난다.
  static Future<AutoRatingRunSummary?> runAfterSync({
    required bool isStandaloneDemo,
    void Function(String message)? onLog,
    bool Function()? shouldStop,
  }) async {
    if (_running) return null;
    _running = true;
    isRunning.value = true;
    try {
      if (isStandaloneDemo) return null;
      final config = await AutoRatingConfig.load();
      if (!config.enabled || config.rules.isEmpty) return null;
      return await _run(
        config,
        isStandaloneDemo: isStandaloneDemo,
        onLog: onLog,
        shouldStop: shouldStop,
      );
    } finally {
      _running = false;
      isRunning.value = false;
    }
  }

  /// 「자동 별점 제출하기」 버튼. 스위치가 꺼져 있어도 규칙이 있으면 실행한다.
  static Future<AutoRatingRunSummary?> runManualBatch({
    required bool isStandaloneDemo,
    void Function(String message)? onLog,
  }) async {
    if (_running) {
      return const AutoRatingRunSummary(notice: '자동 별점이 이미 실행 중이에요.');
    }
    _running = true;
    isRunning.value = true;
    try {
      if (isStandaloneDemo) {
        return const AutoRatingRunSummary(notice: '데모 모드에서는 자동 별점을 보낼 수 없어요.');
      }
      final config = await AutoRatingConfig.load();
      if (config.rules.isEmpty) {
        return const AutoRatingRunSummary(notice: '자동 별점 규칙을 먼저 추가해 주세요.');
      }
      return await _run(
        config,
        isStandaloneDemo: isStandaloneDemo,
        onLog: onLog,
      );
    } finally {
      _running = false;
      isRunning.value = false;
    }
  }

  static Future<AutoRatingRunSummary> _run(
    AutoRatingConfig config, {
    required bool isStandaloneDemo,
    void Function(String message)? onLog,
    bool Function()? shouldStop,
  }) async {
    var sent = 0;
    var stoppedByRateLimit = false;
    var stoppedByError = false;
    var stoppedByRequest = shouldStop?.call() ?? false;
    String? errorReason;

    if (stoppedByRequest) {
      final summary = AutoRatingRunSummary(
        stoppedByRequest: true,
        at: DateTime.now(),
      );
      lastSummary.value = summary;
      onLog?.call(summary.message);
      return summary;
    }

    final candidates = await _loadCandidates(config, shouldStop: shouldStop);
    var excluded = candidates.excluded;

    // 같은 점수는 한 번에 보낸다(규칙 순서를 지키며 처음 만난 순서대로 묶는다).
    final groups = <int, List<Report>>{};
    for (final candidate in candidates.items) {
      groups
          .putIfAbsent(candidate.score, () => <Report>[])
          .add(candidate.report);
    }

    final injectedSubmit = submitForTest;
    for (final entry in groups.entries) {
      if (shouldStop?.call() ?? false) {
        stoppedByRequest = true;
        break;
      }
      RatingBatchResult result;
      try {
        result = injectedSubmit != null
            ? await injectedSubmit(
                appMode: AppMode.standalone,
                selectedReports: entry.value,
                score: entry.key,
                isStandaloneDemo: isStandaloneDemo,
                stopOnFailure: true,
              )
            : await _defaultSubmit(
                appMode: AppMode.standalone,
                selectedReports: entry.value,
                score: entry.key,
                isStandaloneDemo: isStandaloneDemo,
                stopOnFailure: true,
                shouldStop: shouldStop,
              );
      } on OfficialRateLimitedException {
        stoppedByRateLimit = true;
        break;
      } catch (error) {
        stoppedByError = true;
        errorReason = _easyError(error);
        break;
      }
      sent += result.successCount;
      excluded += result.skipCount;
      if (result.failureCount > 0) {
        final failure = result.items.firstWhere(
          (item) => item.status == RatingBatchItemStatus.failure,
        );
        if (RatingService.isRateLimitedItem(failure)) {
          stoppedByRateLimit = true;
        } else {
          stoppedByError = true;
          // 별점 결과의 문구는 이미 쉬운 한국어 안내다(내부 예외 문자열이 아니다).
          final message = failure.message.trim();
          errorReason = message.isEmpty ? '알 수 없는 오류예요' : message;
        }
        break;
      }
      if (shouldStop?.call() ?? false) {
        stoppedByRequest = true;
        break;
      }
    }

    final summary = AutoRatingRunSummary(
      sent: sent,
      excluded: excluded,
      stoppedByRateLimit: stoppedByRateLimit,
      stoppedByError: stoppedByError,
      stoppedByRequest: stoppedByRequest,
      errorReason: errorReason,
      at: DateTime.now(),
    );
    lastSummary.value = summary;
    onLog?.call(summary.message);
    return summary;
  }

  static Future<RatingBatchResult> _defaultSubmit({
    required AppMode appMode,
    required List<Report> selectedReports,
    required int score,
    required bool isStandaloneDemo,
    required bool stopOnFailure,
    bool Function()? shouldStop,
  }) => RatingService.submit(
    appMode: appMode,
    selectedReports: selectedReports,
    score: score,
    isStandaloneDemo: isStandaloneDemo,
    stopOnFailure: stopOnFailure,
    shouldStop: shouldStop,
  );

  static Future<({List<_Candidate> items, int excluded})> _loadCandidates(
    AutoRatingConfig config, {
    bool Function()? shouldStop,
  }) async {
    final loader = reportPageLoaderForTest ?? _defaultPageLoader;
    final items = <_Candidate>[];
    final seen = <String>{};
    var excluded = 0;
    var page = 0;
    while (true) {
      if (shouldStop?.call() ?? false) break;
      final result = await loader(page: page, pageSize: 200);
      for (final report in result.reports) {
        final score = config.matchScore(report);
        if (score == null) continue;
        if ((report.rating != null && report.rating! > 0) ||
            report.pollStatus.trim() == '참여 완료') {
          excluded++;
          continue;
        }
        if (!RatingService.isListEligible(report)) continue;
        if (!seen.add(report.reportNumber)) continue;
        items.add(_Candidate(report, score));
      }
      if (result.reports.length < 200) break;
      page++;
      if (page > 1000) break;
    }
    return (items: items, excluded: excluded);
  }

  static Future<({List<Report> reports, int total})> _defaultPageLoader({
    required int page,
    required int pageSize,
  }) => LocalDbService.getReportPage(
    scope: 'rating',
    page: page,
    pageSize: pageSize,
  );

  static String _easyError(Object? error) {
    if (error == null) return '알 수 없는 오류예요';
    final text = officialFailureMessage(error, fallback: '알 수 없는 오류예요').trim();
    return text.isEmpty ? '알 수 없는 오류예요' : text;
  }
}

class _Candidate {
  const _Candidate(this.report, this.score);

  final Report report;
  final int score;
}
