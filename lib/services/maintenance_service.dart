// 업데이트 뒤 한 번 훑는 작업과 진행 상태 — 서버 services/maintenance_service.py 와 같은 역할(2026-09-25).
//
// Standalone: 앱을 열 때 촬영 시각을 아직 못 읽은 주정차 신고(신고일 6개월 이내)의 사진 촬영 시각을 채운다.
//   한 건씩 간격을 두고, 동기화 중이면 기다리고, 백업·복원이 DB 를 닫으려 하면 멈춘다(다음에 열 때 남은 것부터).
// Client: 서버가 같은 작업을 하므로 서버 진행 상태(/api/v1/maintenance/status)를 읽어 보여 준다.
// 화면 하단 한 줄 표시줄(widgets/maintenance_status_bar.dart)이 [jobs] 를 그린다.
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../community/capture/fine_estimate_resend.dart';
import 'db_optimize_state.dart';
import 'official_ios_failure.dart';
import 'local_db_service.dart';
import 'photo_capture_time.dart';
import 'attachment_policy.dart';
import 'standalone_auto_sync_service.dart';
import 'sync_engine.dart';

class MaintenanceJob {
  const MaintenanceJob({
    required this.key,
    required this.label,
    required this.state,
    this.total = 0,
    this.done = 0,
    this.current = '',
    this.message = '',
    this.stage = '',
    this.log = const [],
    this.finishedAt = '',
    this.officialFailure,
  });

  final String key;
  final String label;

  /// running | paused | partial(보류만 남음, 실행 중 아님) | completed | error
  final String state;
  final int total;
  final int done;
  final String current;
  final String message;

  /// DB 최적화 단계(running|waiting_crawl|waiting_rebuild|login_required|outage|partial|done|error, 서버와 같음).
  final String stage;

  /// 단계 로그(최근 최대 50줄, 시각+문구, 서버와 같음). 탭하면 로그 시트로 보인다.
  final List<String> log;
  final String finishedAt;
  final Object? officialFailure;

  bool get active => state == 'running' || state == 'paused';

  factory MaintenanceJob.fromJson(Map<String, dynamic> j) => MaintenanceJob(
    key: '${j['key'] ?? ''}',
    label: '${j['label'] ?? ''}',
    state: '${j['state'] ?? ''}',
    total: int.tryParse('${j['total'] ?? 0}') ?? 0,
    done: int.tryParse('${j['done'] ?? 0}') ?? 0,
    current: '${j['current'] ?? ''}',
    message: '${j['message'] ?? ''}',
    stage: '${j['stage'] ?? ''}',
    log: [for (final line in (j['log'] as List? ?? const [])) '$line'],
    finishedAt: '${j['finished_at'] ?? ''}',
  );

  /// 표시줄 한 줄: `주정차 사진 촬영 시각 읽기 · 132/480 · SPP-… · 메시지`
  /// DB 최적화는 `DB 최적화 중입니다… · 7/24 · 메시지` 처럼 라벨·진행·메시지를 보인다.
  String get line => [
    label,
    if (total > 0) '$done/$total',
    if (current.isNotEmpty) current,
    if (message.isNotEmpty) message,
  ].join(' · ');
}

class MaintenanceService {
  static bool _accountStopped = false;
  static int _accountGeneration = 0;
  static void stopForAccount() {
    _accountStopped = true;
    _accountGeneration++;
  }

  static void resumeForAccount() {
    _accountStopped = false;
  }

  MaintenanceService._();

  static const photoJobKey = 'photo_capture_time';
  static const photoJobLabel = '주정차 사진 촬영 시각 읽기';
  static const _interval = Duration(milliseconds: 400);
  static const _syncWait = Duration(seconds: 5);

  /// 로컬(Standalone) 사진 작업 상태. null 이면 할 일 없음.
  static final ValueNotifier<MaintenanceJob?> photoJob = ValueNotifier(null);
  static Future<void>? _running;
  static bool _starting = false;

  /// 사진 작업이 돌고 있거나 시작 중인가(원본 전송이 동시에 돌지 않게 보는 값).
  static bool get isRunning => _running != null || _starting;

  static bool get _syncing =>
      SyncEngine.isRunning || StandaloneAutoSyncService.isRunning;

  /// 대상이 있으면 백그라운드로 시작한다(이미 돌고 있으면 그대로). [wait] 은 테스트용.
  static Future<void> startPhotoBackfill({
    Future<String?> Function(String url)? fetch,
    Duration interval = _interval,
    Duration syncWait = _syncWait,
    bool Function()? syncing,
    bool wait = false,
  }) async {
    if (_accountStopped) return;
    if (_running != null) {
      if (wait) await _running;
      return;
    }
    if (_starting) return;
    _starting = true;
    final cutoff = attachmentCutoff(DateTime.now());
    final int total;
    try {
      total = await LocalDbService.pendingPhotoCount(cutoff: cutoff);
    } catch (_) {
      return; // DB 를 닫는 중(백업·복원) 등 — 다음 새로고침 때 다시
    } finally {
      _starting = false;
    }
    if (total == 0) return;
    photoJob.value = MaintenanceJob(
      key: photoJobKey,
      label: photoJobLabel,
      state: 'running',
      total: total,
    );
    final future =
        LocalDbService.runBackgroundWork(
          () => _run(
            total,
            cutoff,
            fetch,
            interval,
            syncWait,
            syncing ?? () => _syncing,
          ),
        ).catchError((Object error) {
          if (stopsOfficialIosRun(error)) {
            final job = photoJob.value!;
            photoJob.value = MaintenanceJob(
              key: job.key,
              label: job.label,
              state: 'error',
              total: job.total,
              done: job.done,
              current: job.current,
              message: officialFailureMessage(error, fallback: ''),
              officialFailure: error,
            );
            return;
          }
          photoJob.value = null; // DB 를 닫는 중이면 다음 새로고침 때 다시
        });
    _running = future;
    unawaited(future.whenComplete(() => _running = null));
    if (wait) await future;
  }

  static Future<void> _run(
    int total,
    String cutoff,
    Future<String?> Function(String url)? fetch,
    Duration interval,
    Duration syncWait,
    bool Function() syncing,
  ) async {
    final generation = _accountGeneration;
    var filled = 0;
    var failed = 0;
    var done = 0;
    String? cursor;
    while (true) {
      final rows = await LocalDbService.pendingPhotoRows(
        limit: 128,
        beforeId: cursor,
        cutoff: cutoff,
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        if (LocalDbService.closeRequested ||
            generation != _accountGeneration ||
            _accountStopped) {
          photoJob.value = null; // 백업·복원이 DB 를 닫는다 — 다음에 열 때 남은 것부터
          return;
        }
        while (syncing() && !LocalDbService.closeRequested) {
          if (generation != _accountGeneration || _accountStopped) return;
          photoJob.value = MaintenanceJob(
            key: photoJobKey,
            label: photoJobLabel,
            state: 'paused',
            total: total,
            done: done,
            message: '동기화가 끝나면 이어서 해요',
          );
          await Future<void>.delayed(syncWait);
        }
        photoJob.value = MaintenanceJob(
          key: photoJobKey,
          label: photoJobLabel,
          state: 'running',
          total: total,
          done: done,
          current: row.reportNumber.isEmpty ? row.id : row.reportNumber,
        );
        if (await _fillOne(row.id, row.photos, fetch)) {
          filled++;
        } else {
          failed++;
        }
        done++;
        if (interval > Duration.zero) await Future<void>.delayed(interval);
      }
      cursor = rows.last.id;
    }
    photoJob.value = MaintenanceJob(
      key: photoJobKey,
      label: photoJobLabel,
      state: 'completed',
      total: total,
      done: done,
      message: '$filled건 채움${failed > 0 ? ', $failed건은 다음에 다시' : ''}',
      finishedAt: DateTime.now().toUtc().toIso8601String(),
    );
  }

  /// 사진 보충 뒤 공유 캡처가 실패했을 때 남기는 재시도 의도 사유(PC `PHOTO_BACKFILL_RETRY_REASON`).
  static const photoBackfillRetryReason = 'photo_backfill_capture_failed';

  /// 테스트용: 촬영 시각 저장 뒤 공유 추정 갱신(기본 [refreshFineEstimateFor]).
  @visibleForTesting
  static Future<void> Function(String id)? refreshSharedEstimateForTest;

  /// 테스트용: 공유 갱신 실패 때 재시도 의도 기록(기본 [SyncEngine.queueCaptureRetry]).
  @visibleForTesting
  static Future<void> Function(String id, String reason)? queueRetryForTest;

  /// 한 신고의 촬영 시각을 읽어 저장한다. 네트워크 오류면 false — 다음에 다시(서버 `photo_capture_time.fill_one`).
  ///
  /// 저장한 뒤 그 신고의 공유 추정(fine_estimate)만 다시 계산한다(서버와 같은 자리, 재전송 완료 표시와 무관).
  /// 촬영 시각 저장은 공유 캡처 성공과 묶지 않는다: 캡처가 실패해도 촬영 시각은 남기고(같은 사진을 다시 받지
  /// 않음) 재시도 의도(S-03)에 넣어 다음 증분 동기화가 공식 상세를 다시 읽어 전체 캡처하게 한다.
  /// 재시도 의도까지 못 남기면 촬영 시각을 되돌리고 false — 재전송 완료 표시가 있는 종결 신고는 달리 공유 추정을
  /// 고칠 경로가 없으므로 다음 훑기에서 사진부터 다시 시도한다(PC `fill_one` 의 롤백과 같음).
  static Future<bool> _fillOne(
    String id,
    String photos,
    Future<String?> Function(String url)? fetch,
  ) async {
    final generation = _accountGeneration;
    if (_accountStopped) return false;
    final PhotoCapture capture;
    try {
      final read = await collectPhotoCapture(photos, fetch: fetch);
      if (read == null || generation != _accountGeneration || _accountStopped) {
        return false;
      }
      capture = read;
      if (!await LocalDbService.setPhotoCapture(
        id,
        capture,
        attachedPhotos: photos,
      )) {
        return false;
      }
    } catch (e) {
      if (stopsOfficialIosRun(e)) rethrow;
      if (isOfficialIosItemFailure(e)) SyncEngine.emitOfficialFailure(e);
      return false;
    }
    if (await _refreshSharedEstimate(id)) return true;
    try {
      await LocalDbService.clearPhotoCapture(
        id,
        capture,
        attachedPhotos: photos,
      );
    } catch (_) {}
    return false;
  }

  /// 공유 추정을 갱신했거나 재시도 의도를 남겼으면 true, 둘 다 실패하면 false.
  static Future<bool> _refreshSharedEstimate(String id) async {
    try {
      final refresh = refreshSharedEstimateForTest;
      if (refresh != null) {
        await refresh(id);
      } else {
        await refreshFineEstimateFor(id);
      }
      return true;
    } catch (_) {
      try {
        await (queueRetryForTest ?? SyncEngine.queueCaptureRetry)(
          id,
          photoBackfillRetryReason,
        );
        return true;
      } catch (_) {
        return false;
      }
    }
  }

  /// 상세 저장 직전(DB 트랜잭션 밖) 촬영 시각 — 서버 `reports_repo._prefetch_derived` 와 같은 규칙:
  /// 주정차 신고이고 아직 못 읽었으면(새 신고 포함) 사진 앞부분을 받아 읽는다. 오류면 null(저장은 계속, 다음에 다시).
  static Future<PhotoCapture?> prefetchForSave(
    String id,
    String category,
    String entryValue,
    String attachedPhotos, {
    Future<String?> Function(String url)? fetch,
  }) async {
    if (!isParkingReport(category, entryValue)) return null;
    try {
      if (!await LocalDbService.needsPhotoCapture(id)) return null;
      return await collectPhotoCapture(attachedPhotos, fetch: fetch);
    } catch (e) {
      if (stopsOfficialIosRun(e)) rethrow;
      if (isOfficialIosItemFailure(e)) SyncEngine.emitOfficialFailure(e);
      return null;
    }
  }

  /// 동기화가 끝날 때 재시도 — 서버 `photo_capture_time.backfill_missing(limit=30)`(S-8)과 같다.
  /// 종결돼 다시 받지 않는 신고가 한 번 실패로 영영 비지 않게. 6개월 이내·최신 ID 부터 [limit] 건. 반환: 채운 건수.
  static Future<int> backfillMissing({
    int limit = 30,
    Future<String?> Function(String url)? fetch,
  }) async {
    var filled = 0, processed = 0;
    final rows = await LocalDbService.pendingPhotoRows(limit: limit);
    for (final row in rows) {
      if (LocalDbService.closeRequested) break;
      try {
        if (await _fillOne(row.id, row.photos, fetch)) filled++;
      } catch (error) {
        if (stopsOfficialIosRun(error)) {
          photoJob.value = MaintenanceJob(
            key: photoJobKey,
            label: photoJobLabel,
            state: 'error',
            total: rows.length,
            done: processed,
            current: row.reportNumber.isEmpty ? row.id : row.reportNumber,
            message: officialFailureMessage(error, fallback: ''),
            officialFailure: error,
          );
        }
        rethrow;
      }
      processed++;
    }
    return filled;
  }

  /// Standalone 표시줄용 사진 작업 진행.
  static List<MaintenanceJob> localJobs() {
    final jobs = <MaintenanceJob>[];
    final photo = photoJob.value;
    if (photo != null) jobs.add(photo);
    final optimize = DbOptimizeState.jobForStatus();
    if (optimize != null) {
      jobs.add(
        MaintenanceJob(
          key: '${optimize['key']}',
          label: '${optimize['label']}',
          state: '${optimize['state']}',
          total: (optimize['total'] as num?)?.toInt() ?? 0,
          done: (optimize['done'] as num?)?.toInt() ?? 0,
          message: '${optimize['message'] ?? ''}',
          stage: '${optimize['stage'] ?? ''}',
          log: [
            for (final line in (optimize['log'] as List? ?? const [])) '$line',
          ],
          finishedAt: '${optimize['finished_at'] ?? ''}',
        ),
      );
    }
    return jobs;
  }

  /// 서버 응답(`{active, jobs}`)을 표시줄 작업 목록으로.
  static List<MaintenanceJob> jobsFromServer(Map<String, dynamic>? data) => [
    for (final j in (data?['jobs'] as List? ?? const []))
      if (j is Map) MaintenanceJob.fromJson(Map<String, dynamic>.from(j)),
  ];

  @visibleForTesting
  static void resetForTest() {
    refreshSharedEstimateForTest = null;
    queueRetryForTest = null;
    photoJob.value = null;
    _running = null;
    _starting = false;
  }
}
