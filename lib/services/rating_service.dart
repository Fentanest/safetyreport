import 'official_ios_failure.dart';
import 'work_log.dart';

import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../models/app_mode.dart';
import '../models/rating_batch_result.dart';
import '../models/report.dart';
import 'local_db_service.dart';
import 'report_policy.dart';
import 'standalone_api_service.dart';
import 'standalone_auth_service.dart';
import 'sync_engine.dart';

class RatingService {
  static const _blockedStatuses = {'취하', '답변 대기', '처리중'};

  /// 공통 사유 안전 상한(유니코드 코드포인트 수). 서버 `rating_eligibility.RATING_CAUSE_MAX` 와 같다.
  static const ratingCauseMax = 1000;

  /// 서버 `_TRIM_CHARS`·JS `trim()` 과 같은 문자(공백·탭·줄바꿈·NBSP·전각 공백·BOM 등).
  static const _causeTrimChars = <int>{
    0x20, 0x09, 0x0A, 0x0B, 0x0C, 0xA0, 0x1680, //
    0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008,
    0x2009, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF,
  };

  /// 줄바꿈을 \n 으로 맞추고 앞뒤 공백을 뗀다(가운데 줄바꿈 유지). 서버 `normalize_cause` 와 같다.
  static String normalizeCause(String? text) {
    final runes = (text ?? '')
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .runes
        .toList();
    var start = 0;
    var end = runes.length;
    while (start < end && _causeTrimChars.contains(runes[start])) {
      start++;
    }
    while (end > start && _causeTrimChars.contains(runes[end - 1])) {
      end--;
    }
    return String.fromCharCodes(runes.sublist(start, end));
  }

  /// 정리한 사유가 상한을 넘으면 안내 문구. 서버 `cause_error` 와 같은 문구.
  static String? causeError(String? text) {
    final length = normalizeCause(text).runes.length;
    return length > ratingCauseMax
        ? '사유는 $ratingCauseMax자까지 쓸 수 있어요. (지금 $length자)'
        : null;
  }

  /// 429(요청 제한)로 제출을 멈췄을 때 별점 결과에 남기는 문구. AutoRatingService 가 이 표시로 중단을 판별한다.
  static const rateLimitedMessage = '요청이 많아 잠시 막혔어요 (429)';

  /// 429로 멈춰 아직 시도하지 못한 수동 별점 대상에 남기는 문구.
  static const rateLimitedNotAttemptedMessage = '요청이 많아 보내지 않았어요 (429)';

  /// 앱이 백그라운드에서 계속 실행되지 못해 제출을 멈췄을 때 남기는 문구.
  static const backgroundStoppedMessage = '앱이 백그라운드에서 계속 실행되지 못해 별점을 멈췄어요.';

  /// 안전신문고에서 이 신고·휴대폰 조합을 찾지 못한 확정 실패 문구.
  static const notFoundMessage = '안전신문고에서 신고를 찾지 못했거나 휴대폰 번호가 맞지 않아요.';

  static bool isRateLimitedItem(RatingBatchItem item) =>
      item.status == RatingBatchItemStatus.failure &&
      item.message.contains('429');

  static bool isNotFoundItem(RatingBatchItem item) =>
      item.status == RatingBatchItemStatus.failure &&
      item.message == notFoundMessage;

  static Future<RatingBatchResult> submit({
    required AppMode appMode,
    required List<Report> selectedReports,
    required int score,
    String cause = '',
    // Kept so existing callers keep compiling; the standalone path ignores it.
    Object? api,
    required bool isStandaloneDemo,
    bool stopOnFailure = false,
    bool Function()? shouldStop,
  }) => WorkLog.track(
    WorkCategory.rating,
    WorkStage.upload,
    () => _submitWithoutWorkLog(
      appMode: appMode,
      selectedReports: selectedReports,
      score: score,
      cause: cause,
      isStandaloneDemo: isStandaloneDemo,
      stopOnFailure: stopOnFailure,
      shouldStop: shouldStop,
    ),
    personalProducer: true,
    result: (r) =>
        r.failureCount > 0 ? WorkResult.failed : WorkResult.completed,
    counts: (r) => WorkCounts(
      attempted: r.successCount + r.failureCount,
      succeeded: r.successCount,
      failed: r.failureCount,
    ),
  );

  static Future<RatingBatchResult> _submitWithoutWorkLog({
    required AppMode appMode,
    required List<Report> selectedReports,
    required int score,
    String cause = '',
    required bool isStandaloneDemo,
    bool stopOnFailure = false,
    bool Function()? shouldStop,
  }) async {
    final timestamp = _timestamp();
    cause = normalizeCause(cause);
    final causeProblem = causeError(cause);
    if (causeProblem != null) throw ArgumentError(causeProblem);
    final uniqueReports = _dedupReports(selectedReports);
    final skippedItems = <RatingBatchItem>[];
    final eligibleReports = <Report>[];

    for (final report in uniqueReports) {
      final reason = ineligibleReason(report);
      if (reason != null) {
        skippedItems.add(_skipItem(report, reason));
      } else {
        eligibleReports.add(report);
      }
    }

    if (isStandaloneDemo) {
      final failed = uniqueReports
          .map((report) => _failureItem(report, '데모 모드에서는 별점을 줄 수 없어요.'))
          .toList(growable: false);
      return _buildResult(
        timestamp: timestamp,
        appMode: appMode,
        score: score,
        requested: uniqueReports.length,
        eligible: 0,
        items: failed,
      );
    }

    if (eligibleReports.isEmpty) {
      return _buildResult(
        timestamp: timestamp,
        appMode: appMode,
        score: score,
        requested: uniqueReports.length,
        eligible: 0,
        items: skippedItems,
      );
    }

    final remoteItems = await _submitStandalone(
      eligibleReports,
      score,
      cause,
      stopOnFailure: stopOnFailure,
      shouldStop: shouldStop,
    );

    return _buildResult(
      timestamp: timestamp,
      appMode: appMode,
      score: score,
      requested: uniqueReports.length,
      eligible: eligibleReports.length,
      items: [...skippedItems, ...remoteItems],
    );
  }

  static String? ineligibleReason(Report report) {
    final pollStatus = report.pollStatus.trim();
    final status = _canonicalStatus(report.status);

    // 이 세 문장은 서버와 공유하는 contracts/rating-eligibility-vectors.json 의 reason 이라 문구를 바꾸지 않는다.
    if (pollStatus == '참여 완료') return '이미 만족도 조사에 참여한 신고입니다.';
    if (pollStatus == '참여 불가') return '만족도 조사가 불가능한 신고입니다.';
    if (_blockedStatuses.contains(status)) {
      return '$status 상태에서는 만족도 조사를 진행할 수 없습니다.';
    }
    return null;
  }

  static bool isListEligible(Report report) {
    final pollStatus = report.pollStatus.trim();
    if (pollStatus == '참여 완료' || pollStatus == '참여 불가') return false;
    final status = _canonicalStatus(report.status);
    return !_blockedStatuses.contains(status);
  }

  /// 한 신고의 제출 시도 횟수(서버 `max_retry_attemps + 1` 과 같은 역할). 제출 뒤 사이트에서 점수가 아직 안 보이면 다시 확인한다.
  static const _standaloneAttempts = 3;

  /// Standalone 제출 — 서버 `star_rating_service.run_batch_rating` 과 같은 흐름:
  /// 사이트 확인 → (점수 있으면: 이번에 제출했으면 성공, 아니면 스킵) → 제출 → 다시 확인해 점수가 보일 때만 성공.
  /// 저장은 사이트가 돌려준 점수·사유. 테스트는 [lookup]·[post] 로 사이트를 바꿔 끼운다.
  static Future<List<RatingBatchItem>> _submitStandalone(
    List<Report> reports,
    int score,
    String cause, {
    Future<({int? score, String cause, bool confirmed, bool exists})> Function(
      String spp,
    )?
    lookup,
    Future<void> Function(String spp, int score, String cause)? post,
    bool stopOnFailure = false,
    bool Function()? shouldStop,
    Duration retryDelay = const Duration(seconds: 1),
    Duration pause = const Duration(seconds: 1),
  }) async {
    final fetch = lookup ?? StandaloneApiService.fetchSatisfactionStatus;
    final send =
        post ??
        (String spp, int s, String c) =>
            StandaloneApiService.submitSatisfaction(spp, score: s, cause: c);
    final results = <RatingBatchItem>[];
    SyncEngine.beginOperation();
    await SyncEngine.acquireFgs('별점 주는 중...');
    try {
      if (shouldStop?.call() ?? false) return results;
      if (SyncEngine.stopRequested) {
        if (stopOnFailure) {
          if (reports.isNotEmpty) {
            results.add(_failureItem(reports.first, backgroundStoppedMessage));
          }
        } else {
          results.addAll(
            reports.map(
              (report) => _failureItem(report, backgroundStoppedMessage),
            ),
          );
        }
        return results;
      }
      if (lookup == null) {
        try {
          await StandaloneApiService.warmUpSatisfaction();
        } on OfficialRateLimitedException {
          // 데우기에서 429 가 나도 수동·자동 모두 429 실패 결과로 돌려준다.
          if (stopOnFailure) {
            results.add(_failureItem(reports.first, rateLimitedMessage));
          } else {
            results.addAll(
              reports.map(
                (report) =>
                    _failureItem(report, rateLimitedNotAttemptedMessage),
              ),
            );
          }
          return results;
        } catch (error) {
          if (!isOfficialIosItemFailure(error)) rethrow;
          SyncEngine.emitOfficialFailure(error);
        }
      }
      for (var index = 0; index < reports.length; index++) {
        final report = reports[index];
        if (shouldStop?.call() ?? false) break;
        if (SyncEngine.stopRequested) {
          if (stopOnFailure) {
            results.add(_failureItem(report, backgroundStoppedMessage));
          } else {
            for (final remaining in reports.skip(index)) {
              results.add(_failureItem(remaining, backgroundStoppedMessage));
            }
          }
          break;
        }
        final reportNumber = report.reportNumber;
        var posted = false;
        var rateLimited = false;
        var notFound = false;
        RatingBatchItem? outcome;
        Object? lastError;
        for (var attempt = 0; attempt < _standaloneAttempts; attempt++) {
          if (attempt > 0) await Future<void>.delayed(retryDelay);
          try {
            final site = await fetch(reportNumber);
            if (!site.confirmed) throw Exception('만족도 조사 상태를 확인하지 못했어요');
            if (!site.exists) {
              // 서버와 같음: 대상이 없으면 제출하지 않고 실패(재시도 의미 없음)
              notFound = true;
              outcome = _failureItem(report, notFoundMessage);
              break;
            }
            if (site.score != null && site.score! > 0) {
              await _saveSiteRating(report, site);
              outcome = posted
                  ? _successItem(report, site, cause)
                  : _skipItem(report, '이미 만족도 조사에 참여한 신고예요.');
              break;
            }
            if (posted) {
              // 이미 제출했는데 아직 안 보인다 — 다시 제출하지 않고 확인만 되풀이(중복 제출 방지, 서버와 같음)
              throw Exception('제출한 뒤 안전신문고에서 점수를 확인하지 못했어요');
            }
            await send(reportNumber, score, cause);
            posted = true;
            // HTTP 200 만으로는 성공으로 보지 않는다 — 사이트에서 점수를 다시 읽어 확인
            final verify = await fetch(reportNumber);
            if (verify.confirmed && verify.score != null && verify.score! > 0) {
              await _saveSiteRating(report, verify);
              outcome = _successItem(report, verify, cause);
              break;
            }
            throw Exception('제출한 뒤 안전신문고에서 점수를 확인하지 못했어요');
          } catch (e) {
            if (stopsOfficialIosRun(e)) rethrow;
            if (e is OfficialRateLimitedException) {
              // 수동·자동 모두 429 에서는 재시도도, 다음 신고도 시도하지 않는다.
              outcome = _failureItem(report, rateLimitedMessage);
              rateLimited = true;
              break;
            }
            if (isOfficialIosItemFailure(e)) {
              SyncEngine.emitOfficialFailure(e);
              outcome = _failureItem(
                report,
                officialFailureMessage(e, fallback: ''),
              );
              break;
            }
            lastError = e;
            // POST 는 이미 보냈으면 확인(fetch)만 다시 한다. 자동 별점도 이 확인 지연은
            // 중복 제출이 아니므로 재확인 횟수를 허용한다.
            if (stopOnFailure && !posted) {
              // 자동 별점은 어떤 실패에서도 재시도 없이 즉시 멈춘다.
              outcome = _failureItem(report, _easyError(e));
              break;
            }
          }
        }
        final item = outcome ?? _failureItem(report, _easyError(lastError));
        results.add(item);
        if (rateLimited) {
          if (!stopOnFailure) {
            // 수동 별점은 아직 시도하지 못한 신고도 429 실패로 채워
            // 스낵바·알림 기록에서 건수가 빠지지 않게 한다.
            for (final remaining in reports.skip(index + 1)) {
              results.add(
                _failureItem(remaining, rateLimitedNotAttemptedMessage),
              );
            }
          }
          break;
        }
        if (stopOnFailure &&
            item.status == RatingBatchItemStatus.failure &&
            !notFound) {
          break;
        }
        if (pause > Duration.zero) await Future<void>.delayed(pause);
      }
    } finally {
      await SyncEngine.releaseFgs();
    }
    return results;
  }

  static Future<void> _saveSiteRating(
    Report report,
    ({int? score, String cause, bool confirmed, bool exists}) site,
  ) async {
    final changed = await LocalDbService.updateReportRatingByNumber(
      report.reportNumber,
      pollStatus: '참여 완료',
      rating: site.score,
      ratingCause: site.cause,
    );
    // A changed rating, cause or survey state (including a null score) needs a
    // new supplement revision. The next sync retries the capture.
    if (changed) {
      await SyncEngine.queueRatingRecapture(report.id);
    }
  }

  static RatingBatchItem _successItem(
    Report report,
    ({int? score, String cause, bool confirmed, bool exists}) site,
    String cause,
  ) {
    final mismatch = cause.isNotEmpty && normalizeCause(site.cause) != cause;
    return RatingBatchItem(
      reportNumber: report.reportNumber,
      name: report.name,
      status: RatingBatchItemStatus.success,
      message:
          '${site.score}점 별점을 보냈어요.${mismatch ? ' (안전신문고에 저장된 사유가 보낸 사유와 달라요)' : ''}',
      reportData: reportToMap(report),
    );
  }

  @visibleForTesting
  static Future<List<RatingBatchItem>> submitStandaloneForTest(
    List<Report> reports,
    int score,
    String cause, {
    Future<({int? score, String cause, bool confirmed, bool exists})> Function(
      String spp,
    )?
    lookup,
    Future<void> Function(String spp, int score, String cause)? post,
    bool stopOnFailure = false,
    bool Function()? shouldStop,
  }) => _submitStandalone(
    reports,
    score,
    normalizeCause(cause),
    lookup: lookup,
    post: post,
    stopOnFailure: stopOnFailure,
    shouldStop: shouldStop,
    retryDelay: Duration.zero,
    pause: Duration.zero,
  );

  static String _easyError(Object? error) {
    if (error == null) return '알 수 없는 오류예요';
    final text = officialFailureMessage(error, fallback: '알 수 없는 오류예요').trim();
    return text.isEmpty ? '알 수 없는 오류예요' : text;
  }

  static RatingBatchResult _buildResult({
    required String timestamp,
    required AppMode appMode,
    required int score,
    required int requested,
    required int eligible,
    required List<RatingBatchItem> items,
  }) {
    return RatingBatchResult(
      id: 'rating_${DateTime.now().millisecondsSinceEpoch}',
      timestamp: timestamp,
      mode: appMode == AppMode.standalone ? 'standalone' : 'server',
      score: score,
      requestedCount: requested,
      eligibleCount: eligible,
      items: items,
    );
  }

  static RatingBatchItem _skipItem(Report report, String message) {
    return RatingBatchItem(
      reportNumber: report.reportNumber,
      name: report.name,
      status: RatingBatchItemStatus.skip,
      message: message,
      reportData: reportToMap(report),
    );
  }

  static RatingBatchItem _failureItem(Report report, String message) {
    return RatingBatchItem(
      reportNumber: report.reportNumber,
      name: report.name,
      status: RatingBatchItemStatus.failure,
      message: message,
      reportData: reportToMap(report),
    );
  }

  static List<Report> _dedupReports(List<Report> reports) {
    final seen = <String>{};
    final deduped = <Report>[];
    for (final report in reports) {
      if (!seen.add(report.reportNumber)) continue;
      deduped.add(report);
    }
    return deduped;
  }

  static String _timestamp() {
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${now.year}-${two(now.month)}-${two(now.day)} '
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
  }

  static String _canonicalStatus(String status) =>
      ReportPolicy.displayStatus(status);

  @visibleForTesting
  static String canonicalStatusForTest(String status) =>
      _canonicalStatus(status);
}
