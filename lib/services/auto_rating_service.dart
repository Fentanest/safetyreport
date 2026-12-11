import 'package:flutter/foundation.dart';

import '../models/app_mode.dart';
import '../models/auto_rating_config.dart';
import '../models/rating_batch_result.dart';
import '../models/report.dart';
import '../models/report_filter.dart';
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

typedef AutoRatingSubmitter = Future<RatingBatchResult> Function({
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
    this.notFound = 0,
    this.errorReason,
    this.notice,
    this.at,
  });

  final int sent;
  final int excluded;
  final int notFound;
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
          ? "자동 별점: 동기화를 멈춰서 $sent건 보낸 뒤 멈췄어요. 남은 신고는 나중에 별점 탭에서 '규칙대로 별점 주기'를 누르면 이어서 보내요."
          : "자동 별점: 동기화를 멈춰서 자동 별점도 멈췄어요. 남은 신고는 나중에 별점 탭에서 '규칙대로 별점 주기'를 누르면 이어서 보내요.";
    }
    if (stoppedByRateLimit) {
      return sent > 0
          ? "자동 별점: $sent건 보낸 뒤 요청이 많아 멈췄어요 (429). 남은 신고는 나중에 별점 탭에서 '규칙대로 별점 주기'를 누르면 이어서 보내요."
          : "자동 별점: 요청이 많아 멈췄어요 (429). 남은 신고는 나중에 별점 탭에서 '규칙대로 별점 주기'를 누르면 이어서 보내요.";
    }
    if (stoppedByError) {
      var reason = (errorReason == null || errorReason!.trim().isEmpty)
          ? '알 수 없는 오류예요'
          : errorReason!.trim();
      reason = reason.replaceFirst(RegExp(r'[.。]\s*$'), '');
      return sent > 0
          ? "자동 별점: $sent건 보낸 뒤 오류가 생겨 멈췄어요 ($reason). 남은 신고는 나중에 별점 탭에서 '규칙대로 별점 주기'를 누르면 이어서 보내요."
          : "자동 별점: 오류가 생겨 멈췄어요 ($reason). 남은 신고는 나중에 별점 탭에서 '규칙대로 별점 주기'를 누르면 이어서 보내요.";
    }
    if (sent == 0 && notFound > 0) {
      return '자동 별점: 새로 보낼 신고가 없어요 (찾지 못한 신고 $notFound건).';
    }
    if (sent == 0) return '자동 별점: 새로 보낼 신고가 없어요.';
    if (excluded > 0 && notFound > 0) {
      return '자동 별점: $sent건 보냈어요 (이미 별점 준 $excluded건 제외, 찾지 못한 신고 $notFound건).';
    }
    if (excluded > 0) {
      return '자동 별점: $sent건 보냈어요 (이미 별점 준 $excluded건 제외).';
    }
    if (notFound > 0) {
      return '자동 별점: $sent건 보냈어요 (찾지 못한 신고 $notFound건).';
    }
    return '자동 별점: $sent건 보냈어요.';
  }
}

/// 같은 점수의 신고 묶음. 확인 창의 점수별 건수와 실제 제출에 함께 쓴다.
class AutoRatingScoreGroup {
  const AutoRatingScoreGroup({required this.score, required this.reports});

  final int score;
  final List<Report> reports;
}

/// 「규칙대로 별점 주기」 확인 창에서 보여 주고 그대로 제출하는 계획.
class AutoRatingBatchPlan {
  const AutoRatingBatchPlan({
    required this.groups,
    required this.excluded,
    required this.unmatched,
  });

  /// 점수 내림차순.
  final List<AutoRatingScoreGroup> groups;

  /// 이미 별점이 있거나 참여 완료라 제외한 건수.
  final int excluded;

  /// 규칙에 맞지 않아 건너뛴 건수.
  final int unmatched;

  int get matchedCount =>
      groups.fold<int>(0, (sum, group) => sum + group.reports.length);

  bool get isEmpty => matchedCount == 0;

  String get summaryText {
    final parts = <String>[
      for (final group in groups) '${group.score}점 ${group.reports.length}건',
      if (unmatched > 0) '규칙에 맞지 않아 건너뜀 $unmatched건',
    ];
    return parts.join(', ');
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

  static Future<AutoRatingRunSummary> _run(
    AutoRatingConfig config, {
    required bool isStandaloneDemo,
    void Function(String message)? onLog,
    bool Function()? shouldStop,
  }) async {
    if (shouldStop?.call() ?? false) {
      return _finish(const AutoRatingRunSummary(stoppedByRequest: true), onLog);
    }
    final candidates = await _loadCandidates(config, shouldStop: shouldStop);
    final groups = <int, List<Report>>{};
    for (final candidate in candidates.items) {
      groups
          .putIfAbsent(candidate.score, () => <Report>[])
          .add(candidate.report);
    }
    return _executeGroups(
      groups,
      isStandaloneDemo: isStandaloneDemo,
      onLog: onLog,
      shouldStop: shouldStop,
      excluded: candidates.excluded,
    );
  }

  /// 확인 창에서 계산한 계획을 그대로 제출한다.
  static Future<AutoRatingRunSummary> executePlan(
    AutoRatingBatchPlan plan, {
    required bool isStandaloneDemo,
    void Function(String message)? onLog,
    bool Function()? shouldStop,
  }) async {
    if (_running) {
      return const AutoRatingRunSummary(notice: '자동 별점이 이미 실행 중이에요.');
    }
    _running = true;
    isRunning.value = true;
    try {
      return await _executeGroups(
        {for (final group in plan.groups) group.score: group.reports},
        isStandaloneDemo: isStandaloneDemo,
        onLog: onLog,
        shouldStop: shouldStop,
        excluded: plan.excluded,
      );
    } finally {
      _running = false;
      isRunning.value = false;
    }
  }

  static Future<AutoRatingRunSummary> _executeGroups(
    Map<int, List<Report>> groups, {
    required bool isStandaloneDemo,
    void Function(String message)? onLog,
    bool Function()? shouldStop,
    int excluded = 0,
  }) async {
    var sent = 0;
    var notFound = 0;
    var stoppedByRateLimit = false;
    var stoppedByError = false;
    var stoppedByRequest = false;
    String? errorReason;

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
        if (stopsOfficialIosRun(error)) rethrow;
        stoppedByError = true;
        errorReason = _easyError(error);
        break;
      }
      sent += result.successCount;
      excluded += result.skipCount;
      if (result.failureCount > 0) {
        RatingBatchItem? blockingFailure;
        for (final item in result.items) {
          if (item.status != RatingBatchItemStatus.failure) continue;
          if (RatingService.isNotFoundItem(item)) {
            // 찾지 못한 신고는 그 신고만의 확정 실패다. 배치를 멈추지 않는다.
            notFound++;
            continue;
          }
          blockingFailure ??= item;
        }
        if (blockingFailure != null) {
          if (RatingService.isRateLimitedItem(blockingFailure)) {
            stoppedByRateLimit = true;
          } else {
            stoppedByError = true;
            // 별점 결과의 문구는 이미 쉬운 한국어 안내다(내부 예외 문자열이 아니다).
            final message = blockingFailure.message.trim();
            errorReason = message.isEmpty ? '알 수 없는 오류예요' : message;
          }
          break;
        }
      }
      if (shouldStop?.call() ?? false) {
        stoppedByRequest = true;
        break;
      }
    }

    return _finish(
      AutoRatingRunSummary(
        sent: sent,
        excluded: excluded,
        notFound: notFound,
        stoppedByRateLimit: stoppedByRateLimit,
        stoppedByError: stoppedByError,
        stoppedByRequest: stoppedByRequest,
        errorReason: errorReason,
      ),
      onLog,
    );
  }

  static AutoRatingRunSummary _finish(
    AutoRatingRunSummary summary,
    void Function(String message)? onLog,
  ) {
    final finished = AutoRatingRunSummary(
      sent: summary.sent,
      excluded: summary.excluded,
      notFound: summary.notFound,
      stoppedByRateLimit: summary.stoppedByRateLimit,
      stoppedByError: summary.stoppedByError,
      stoppedByRequest: summary.stoppedByRequest,
      errorReason: summary.errorReason,
      notice: summary.notice,
      at: DateTime.now(),
    );
    lastSummary.value = finished;
    onLog?.call(finished.message);
    return finished;
  }

  /// 확인 창에 보여 줄 계획을 계산한다. [selectedReports]가 있으면 그 신고만 본다.
  static Future<AutoRatingBatchPlan> planBatch({
    required bool isStandaloneDemo,
    List<Report>? selectedReports,
    ReportFilter filter = const ReportFilter(),
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    bool Function()? shouldStop,
  }) async {
    final config = await AutoRatingConfig.load();
    final groups = <int, List<Report>>{};
    var excluded = 0;
    var unmatched = 0;

    if (!isStandaloneDemo && config.rules.isNotEmpty) {
      if (selectedReports != null) {
        final counted = _planFromReports(
          selectedReports,
          config,
          groups,
          shouldStop: shouldStop,
        );
        excluded += counted.excluded;
        unmatched += counted.unmatched;
      } else {
        final candidates = await _loadCandidates(
          config,
          shouldStop: shouldStop,
          filter: filter,
          excludeWithdraw: excludeWithdraw,
          useRepresentativeRecords: useRepresentativeRecords,
        );
        excluded += candidates.excluded;
        unmatched += candidates.unmatched;
        for (final candidate in candidates.items) {
          groups
              .putIfAbsent(candidate.score, () => <Report>[])
              .add(candidate.report);
        }
      }
    }

    final sorted = groups.entries.toList()
      ..sort((a, b) => b.key.compareTo(a.key));
    return AutoRatingBatchPlan(
      groups: [
        for (final entry in sorted)
          AutoRatingScoreGroup(score: entry.key, reports: entry.value),
      ],
      excluded: excluded,
      unmatched: unmatched,
    );
  }

  static ({int excluded, int unmatched}) _planFromReports(
    List<Report> reports,
    AutoRatingConfig config,
    Map<int, List<Report>> groups, {
    bool Function()? shouldStop,
  }) {
    var excluded = 0;
    var unmatched = 0;
    for (final report in reports) {
      if (shouldStop?.call() ?? false) break;
      if ((report.rating != null && report.rating! > 0) ||
          report.pollStatus.trim() == '참여 완료') {
        excluded++;
        continue;
      }
      if (!RatingService.isListEligible(report)) {
        unmatched++;
        continue;
      }
      final score = config.matchScore(report);
      if (score == null) {
        unmatched++;
        continue;
      }
      groups.putIfAbsent(score, () => <Report>[]).add(report);
    }
    return (excluded: excluded, unmatched: unmatched);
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

  static Future<({List<_Candidate> items, int excluded, int unmatched})>
  _loadCandidates(
    AutoRatingConfig config, {
    bool Function()? shouldStop,
    ReportFilter filter = const ReportFilter(),
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async {
    final loader = reportPageLoaderForTest;
    final items = <_Candidate>[];
    final seen = <String>{};
    var excluded = 0;
    var unmatched = 0;
    var page = 0;
    while (true) {
      if (shouldStop?.call() ?? false) break;
      final result = loader != null
          ? await loader(page: page, pageSize: 200)
          : await LocalDbService.getReportPage(
              scope: 'rating',
              page: page,
              pageSize: 200,
              filter: filter,
              excludeWithdraw: excludeWithdraw,
              useRepresentativeRecords: useRepresentativeRecords,
            );
      for (final report in result.reports) {
        if (shouldStop?.call() ?? false) break;
        if ((report.rating != null && report.rating! > 0) ||
            report.pollStatus.trim() == '참여 완료') {
          excluded++;
          continue;
        }
        if (!RatingService.isListEligible(report)) {
          unmatched++;
          continue;
        }
        final score = config.matchScore(report);
        if (score == null) {
          unmatched++;
          continue;
        }
        if (!seen.add(report.reportNumber)) continue;
        items.add(_Candidate(report, score));
      }
      if (result.reports.length < 200) break;
      page++;
      if (page > 1000) break;
    }
    return (items: items, excluded: excluded, unmatched: unmatched);
  }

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
