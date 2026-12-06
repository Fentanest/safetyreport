// 업데이트 뒤 한 번 훑는 작업과 진행 상태 — 서버 services/maintenance_service.py 와 같은 역할(2026-09-25).
//
// Standalone: 앱을 열 때 촬영 시각을 아직 못 읽은 주정차 신고(신고일 6개월 이내)의 사진 촬영 시각을 채운다.
//   한 건씩 간격을 두고, 동기화 중이면 기다리고, 백업·복원이 DB 를 닫으려 하면 멈춘다(다음에 열 때 남은 것부터).
// Client: 서버가 같은 작업을 하므로 서버 진행 상태(/api/v1/maintenance/status)를 읽어 보여 준다.
// 화면 하단 한 줄 표시줄(widgets/maintenance_status_bar.dart)이 [jobs] 를 그린다.
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../community/capture/fine_estimate_resend.dart';
import '../community/capture/supplement_recapture.dart'
    show foregroundRecaptureBlocked, recaptureSupplementForId;
import '../community/sharing/sharing_assembly.dart'
    show mayQuerySharingBackground;
import '../community/sharing/sharing_status.dart';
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

/// 사진 채움 뒤 공유 쪽 갱신에 쓰는 공유 판정. 사진 채움 진입마다 필수 인자다.
///
/// 앱 화면 isolate는 community 저장소가 열리면 공유 판정 서비스(`SharingScope.service`)가
/// 늘 설치돼 있다(`main.dart`). 알림 작업 isolate는 연동을 고른 폰에만 설치한다
/// (`installSharingScopeForBackground` — 고르지 않았거나 서버 판정에 실패하면 설치 0).
/// 그래서 호출부는 [PhotoShareGate.of]에 설치된 서비스를 넘기고, 설치가 없는 isolate만
/// [PhotoShareWithoutService]가 된다. 이것은 "연동 안 함"이 아니다 — 폰의 선택 기록을
/// 직접 읽어 연동 안 한 폰이면 건너뛰고, 연동한 폰이면 재시도 의도를 남긴다.
sealed class PhotoShareGate {
  const PhotoShareGate();

  /// 이 isolate에 설치된 서비스가 있으면 그것으로, 없으면 [PhotoShareWithoutService].
  factory PhotoShareGate.of(SharingStatusService? installed) =>
      installed == null
      ? const PhotoShareWithoutService()
      : PhotoShareWithService(installed);
}

/// 설치된 공유 판정 서비스로 판정하고 갱신한다.
final class PhotoShareWithService extends PhotoShareGate {
  const PhotoShareWithService(this.sharing);
  final SharingStatusService sharing;
}

/// 이 isolate에는 공유 판정 서비스가 설치돼 있지 않다(알림 작업 isolate에서 연동을
/// 고르지 않았거나 서버 판정에 실패한 경우). 갱신(관측 발급)은 하지 않는다.
final class PhotoShareWithoutService extends PhotoShareGate {
  const PhotoShareWithoutService();
}

/// 설치된 공유 판정의 세 갈래(OPTLINK-BACKFILL-SCOPE).
enum _ShareVerdict { active, inactive, unavailable }

/// 사진 1건의 처리 결과. 개인 저장과 공유 후처리를 따로 돌려준다.
///
/// - 개인 저장이 실패하면 `personalFailed`(다음 훑기에서 다시 시도한다).
/// - 개인 저장이 끝나면 성공으로 센다. 공유 쪽은 `sharedOk`(갱신됨)/
///   `sharedPending`(재시도 의도 기록 — 다음 동기화가 실제로 다시 시도한다)/
///   `sharedPendingWithoutService`(서비스 없는 isolate에서 연동한 폰 — 의도 기록)/
///   `sharedPendingUndetermined`(서비스 없는 isolate에서 선택 기록을 읽지 못함 — 연동 여부를
///   추정하지 않고 중립 재시도 의도만 남긴다)/
///   `sharedFailed`(갱신·의도 기록 모두 실패 — 스스로 다시 시도하지 않는다)/
///   `sharedSkipped`(연동 안 함 — 시도하지 않았고 공유 쪽 흔적 0)로 구분된다.
/// 판정 읽기 실패(unavailable)는 갱신을 시도하지 않고 재시도 의도 기록만 시도한다.
/// 의도에는 grant가 없고 소비 쪽(다음 동기화 수집)이 그때 grant를 다시 확정하므로
/// 연동 안 한 폰·다른 grant에서 전송으로 이어지지 않는다.
enum _PhotoFillOutcome {
  personalFailed,
  sharedOk,
  sharedPending,
  sharedPendingWithoutService,
  sharedPendingUndetermined,
  sharedFailed,
  sharedSkipped,
}

/// 사진 채움 한 번의 결과(typed). 호출부가 기록·안내에 쓴다.
@immutable
class PhotoBackfillResult {
  const PhotoBackfillResult({
    this.filled = 0,
    this.personalFailed = 0,
    this.shareFailed = 0,
    this.sharePendingWithoutService = 0,
    this.shareUndetermined = 0,
  });

  /// 개인 DB에 촬영 시각을 저장한 신고 수.
  final int filled;

  /// 개인 저장이 실패해 다음 훑기에서 다시 시도할 수.
  final int personalFailed;

  /// 공유 갱신과 재시도 의도 기록이 모두 실패한 수('전체 재동기화'로만 다시 올라간다).
  final int shareFailed;

  /// 서비스가 없는 isolate에서 연동한 폰이라 재시도 의도만 남긴 수.
  final int sharePendingWithoutService;

  /// 서비스가 없는 isolate에서 폰의 선택 기록을 읽지 못한 수. 연동 여부를 추정하지
  /// 않고 중립 재시도 의도만 남겼다(의도 파일은 연동과 무관하게 모든 상세 저장이 쓰는
  /// 개인 재조회 기록이다 — `SyncEngine.captureAndSaveDetail`의 `recordCaptureIntent`).
  /// 다음 동기화가 그때의 공유 판정 서비스로 다시 정한다.
  final int shareUndetermined;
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
    required PhotoShareGate share,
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
            share: share,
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
          photoJob.value = null; // DB 를 닫는 중(백업·복원) 등 — 다음 새로고침 때 다시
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
    bool Function() syncing, {
    required PhotoShareGate share,
  }) async {
    final generation = _accountGeneration;
    var filled = 0;
    var personalFailed = 0;
    var shareFailed = 0;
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
        switch (await _fillOne(row.id, row.photos, fetch, share: share)) {
          case _PhotoFillOutcome.personalFailed:
            personalFailed++;
          case _PhotoFillOutcome.sharedFailed:
            // 개인 저장은 끝났다. 공유만 실패 — 스스로 다시 시도하지 않으므로
            // "다음에 다시"로 표시하지 않는다.
            filled++;
            shareFailed++;
          case _PhotoFillOutcome.sharedOk:
          case _PhotoFillOutcome.sharedPending:
          case _PhotoFillOutcome.sharedPendingWithoutService:
          case _PhotoFillOutcome.sharedPendingUndetermined:
          case _PhotoFillOutcome.sharedSkipped:
            filled++;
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
      message: photoJobMessage(
        PhotoBackfillResult(
          filled: filled,
          personalFailed: personalFailed,
          shareFailed: shareFailed,
        ),
      ),
      finishedAt: DateTime.now().toUtc().toIso8601String(),
    );
  }

  /// 사진 작업 끝 문구(표시줄). 공유 실패는 사용자가 할 일('전체 재동기화')을 앞에 둔다.
  static String photoJobMessage(PhotoBackfillResult r) =>
      '${r.filled}건 채움'
      '${r.personalFailed > 0 ? ', ${r.personalFailed}건은 다음에 다시' : ''}'
      '${r.shareFailed > 0 ? ', ${shareFailedNotice(r.shareFailed)}' : ''}';

  /// 동기화 끝 사진 재시도([backfillMissing]) 결과를 동기화 기록 줄로 바꾼다.
  static List<String> backfillLogLines(PhotoBackfillResult r) => [
    if (r.filled > 0) '사진 촬영 시각을 다시 확인해 ${r.filled}건을 채웠어요.',
    if (r.shareFailed > 0) '${shareFailedNotice(r.shareFailed)}.',
  ];

  /// 공유 갱신이 실패한 신고 안내(동기화 기록·표시줄 공용).
  static String shareFailedNotice(int count) =>
      "공유 $count건은 올리지 못했어요. '전체 재동기화'를 누르면 다시 올려요";

  /// 사진 1건의 처리 결과. 개인 저장과 공유 후처리를 따로 돌려준다.
  ///
  /// - 개인 저장이 실패하면 `personalFailed`(다음 훑기에서 다시 시도한다).
  /// - 개인 저장이 끝나면 성공으로 센다. 공유 쪽은 `sharedOk`(갱신됨)/
  ///   `sharedPending`(재시도 의도 기록 — 다음 동기화가 실제로 다시 시도한다)/
  ///   `sharedFailed`(갱신·의도 기록 모두 실패 — 스스로 다시 시도하지 않는다)/
  ///   `sharedSkipped`(비활성 — 시도하지 않았다)/`sharedUninstalled`(주입 없음 — 시도하지 않았고 배선 누락 진단용으로 센다)로 구분된다.
  /// 판정 읽기 실패(unavailable)는 갱신을 시도하지 않고 재시도 의도 기록만 시도한다.
  // (선언은 파일 최상위 `_PhotoFillOutcome` — 클래스 안에는 둘 수 없다.)

  /// 사진 보충 뒤 공유 캡처가 실패했을 때 남기는 재시도 의도 사유(PC `PHOTO_BACKFILL_RETRY_REASON`).
  static const photoBackfillRetryReason = 'photo_backfill_capture_failed';

  /// 테스트용: 촬영 시각 저장 뒤 공유 추정 갱신(기본 [refreshFineEstimateFor]).
  @visibleForTesting
  static Future<void> Function(String id)? refreshSharedEstimateForTest;

  /// 테스트용: 공유 갱신·재캡처가 쓰는 프로젝트 네임스페이스(빌드 설정 대신).
  @visibleForTesting
  static String? projectNamespaceForTest;

  /// 테스트용: 공유 갱신 실패 때 재시도 의도 기록(기본 [SyncEngine.queueCaptureRetry]).
  @visibleForTesting
  static Future<void> Function(String id, String reason)? queueRetryForTest;

  /// 한 신고의 촬영 시각을 읽어 저장한다. 네트워크 오류면 `personalFailed` — 다음에 다시(서버 `photo_capture_time.fill_one`).
  ///
  /// 저장한 뒤 그 신고의 공유 추정(fine_estimate)만 다시 계산한다(서버와 같은 자리, 재전송 완료 표시와 무관).
  /// 촬영 시각 저장은 공유 캡처 성공과 묶지 않는다: 캡처가 실패해도 촬영 시각은 남기고(같은 사진을 다시 받지
  /// 않음) 재시도 의도(S-03)에 넣어 다음 증분 동기화가 공식 상세를 다시 읽어 전체 캡처하게 한다.
  /// 연동 안 한 폰이면 `sharedSkipped`(공유 쪽 흔적 0). 서비스가 없는 isolate에서 연동한 폰이면
  /// 갱신 대신 재시도 의도만 남긴다(`sharedPendingWithoutService`).
  /// 갱신·재시도 의도 기록이 모두 실패해도 촬영 시각을 되돌리지 않는다(공유 실패로만 남긴다).
  /// 개인 저장 자체의 실패는 `personalFailed`다(삼키지 않는다).
  static Future<_PhotoFillOutcome> _fillOne(
    String id,
    String photos,
    Future<String?> Function(String url)? fetch, {
    required PhotoShareGate share,
  }) async {
    final generation = _accountGeneration;
    if (_accountStopped) return _PhotoFillOutcome.personalFailed;
    final PhotoCapture capture;
    try {
      final read = await collectPhotoCapture(photos, fetch: fetch);
      if (read == null || generation != _accountGeneration || _accountStopped) {
        return _PhotoFillOutcome.personalFailed;
      }
      capture = read;
      if (!await LocalDbService.setPhotoCapture(
        id,
        capture,
        attachedPhotos: photos,
      )) {
        return _PhotoFillOutcome.personalFailed;
      }
    } catch (e) {
      if (stopsOfficialIosRun(e)) rethrow;
      if (isOfficialIosItemFailure(e)) SyncEngine.emitOfficialFailure(e);
      return _PhotoFillOutcome.personalFailed;
    }
    // 개인 저장은 확정됐다. 이제 공유 쪽만 본다.
    switch (share) {
      case PhotoShareWithService(:final sharing):
        final verdict = await _sharingVerdict(sharing);
        if (verdict == _ShareVerdict.inactive) {
          return _PhotoFillOutcome.sharedSkipped;
        }
        if (verdict == _ShareVerdict.unavailable) {
          // 판정을 읽지 못해도 재시도 의도 기록은 공유 판정 없이 남길 수 있다.
          // 의도에는 grant가 없고, 소비 쪽(다음 동기화 수집)이 그때 grant를 다시
          // 확정하므로 연동 안 한 폰·다른 grant에서 전송으로 이어지지 않는다.
          return _queueRetry(id, _PhotoFillOutcome.sharedPending);
        }
        return _refreshSharedEstimate(id, sharing: sharing);
      case PhotoShareWithoutService():
        // 서비스가 없는 isolate: 관측을 새로 발급하지 않는다. 폰의 선택 기록을 직접
        // 읽어(로컬만, 206 요청 0) 연동 안 한 폰이면 공유 쪽 흔적을 남기지 않는다.
        // 읽지 못하면 연동한 폰으로도 안 한 폰으로도 추정하지 않는다(D225): 연동과
        // 무관한 중립 재시도 의도만 남기고 "판정 못 함"으로 따로 센다.
        final bool selected;
        try {
          selected =
              await (mayQueryWithoutServiceForTest ??
                  mayQuerySharingBackground)();
        } catch (_) {
          return _queueRetry(id, _PhotoFillOutcome.sharedPendingUndetermined);
        }
        if (!selected) return _PhotoFillOutcome.sharedSkipped;
        return _queueRetry(id, _PhotoFillOutcome.sharedPendingWithoutService);
    }
  }

  /// 재시도 의도를 남긴다. 기록마저 실패하면 `sharedFailed`.
  static Future<_PhotoFillOutcome> _queueRetry(
    String id,
    _PhotoFillOutcome queued,
  ) async {
    try {
      await (queueRetryForTest ?? SyncEngine.queueCaptureRetry)(
        id,
        photoBackfillRetryReason,
      );
      return queued;
    } catch (_) {
      return _PhotoFillOutcome.sharedFailed;
    }
  }

  /// 테스트용: 서비스 없는 isolate의 로컬 선택 판정(기본 [mayQuerySharingBackground]).
  @visibleForTesting
  static Future<bool> Function()? mayQueryWithoutServiceForTest;

  /// 주입된 공유 판정의 세 갈래. 판정 읽기 실패는 비활성으로 추정하지 않는다.
  static Future<_ShareVerdict> _sharingVerdict(
    SharingStatusService sharing,
  ) async {
    try {
      if (!await sharing.mayQueryServer()) return _ShareVerdict.inactive;
    } catch (_) {
      return _ShareVerdict.unavailable;
    }
    return _ShareVerdict.active;
  }

  /// 공유 추정 갱신 결과를 돌려준다: 갱신됨 / 재시도 의도 기록됨(다음 동기화가 다시 시도) / 둘 다 실패.
  static Future<_PhotoFillOutcome> _refreshSharedEstimate(
    String id, {
    required SharingStatusService sharing,
  }) async {
    try {
      final refresh = refreshSharedEstimateForTest;
      if (refresh != null) {
        await refresh(id);
      } else {
        final namespace = projectNamespaceForTest;
        final result = await refreshFineEstimateFor(
          id,
          sharing: sharing,
          projectNamespaceOverride: namespace,
        );
        // A photo-count/supplement change does not always change the
        // fine_estimate payload. When the resend issued no revision, capture
        // the exact current personal supplement as a new saved revision.
        if (result?.eventId == null) {
          await recaptureSupplementForId(
            id,
            sharing: sharing,
            projectNamespaceOverride: namespace,
            isRebuildBlocked: foregroundRecaptureBlocked,
          );
        }
      }
      return _PhotoFillOutcome.sharedOk;
    } catch (_) {
      try {
        await (queueRetryForTest ?? SyncEngine.queueCaptureRetry)(
          id,
          photoBackfillRetryReason,
        );
        return _PhotoFillOutcome.sharedPending;
      } catch (_) {
        return _PhotoFillOutcome.sharedFailed;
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
  static Future<PhotoBackfillResult> backfillMissing({
    int limit = 30,
    Future<String?> Function(String url)? fetch,
    required PhotoShareGate share,
  }) async {
    var filled = 0, personalFailed = 0, shareFailed = 0;
    var withoutService = 0, undetermined = 0;
    var processed = 0;
    final rows = await LocalDbService.pendingPhotoRows(limit: limit);
    for (final row in rows) {
      if (LocalDbService.closeRequested) break;
      try {
        switch (await _fillOne(row.id, row.photos, fetch, share: share)) {
          case _PhotoFillOutcome.personalFailed:
            personalFailed++;
          case _PhotoFillOutcome.sharedFailed:
            filled++;
            shareFailed++;
          case _PhotoFillOutcome.sharedPendingWithoutService:
            filled++;
            withoutService++;
          case _PhotoFillOutcome.sharedPendingUndetermined:
            filled++;
            undetermined++;
          case _PhotoFillOutcome.sharedOk:
          case _PhotoFillOutcome.sharedPending:
          case _PhotoFillOutcome.sharedSkipped:
            filled++;
        }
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
    return PhotoBackfillResult(
      filled: filled,
      personalFailed: personalFailed,
      shareFailed: shareFailed,
      sharePendingWithoutService: withoutService,
      shareUndetermined: undetermined,
    );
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
    projectNamespaceForTest = null;
    photoJob.value = null;
    _running = null;
    _starting = false;
  }
}
