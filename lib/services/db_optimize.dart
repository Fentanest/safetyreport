import 'app_platform_capabilities.dart';
import 'sync_engine.dart';
import '../community/upload_hooks.dart';
import '../community/sharing/sharing_status.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/capture/local_capture_draft.dart';
import '../community/capture/original_observation_scope.dart';
import '../community/capture/raw_capture_source.dart';
// DB 최적화 작업: 상세 원본 기반 재파싱.
//
// 파서 버전이 오르면 Standalone 앱 실행 때 한 번, 신고 ID 순으로 훑는다. 원본 표에 행이 있고
// sha 가 맞으면 네트워크 없이 저장된 원본의 `result` 로 다시 파싱하고, 없으면 상세 API 로 다시 받아
// 원본 표·파일에 저장(`source='backfill'`)한 뒤 파싱한다. 저장은 `LocalDbService.reparseReportWithCapture`
// (파서가 만드는 열만 갱신, 목록 열·사용자 override 유지, 바뀐 신고만 공유 `completed_observation` —
// 공유 캡처 입력의 목록 값·진행 상태·사진 촬영 값은 lease 안에서 읽은 기존 행 스냅샷으로 채움)이다.
//
// 실패 처리(7-1): 영구는 없음·삭제(404·410)만. 401·403·토큰 만료·로그인 화면은 auth 로 본다.
// 신고 하나가 일시 실패하면 시도 횟수를 쌓고 3번째 실패에서 보류 목록(`sync_meta` holds)에 남긴다.
// `done=true` 는 보류가 비었을 때만. 보류만 남으면 `partial`(실행 중 아님)이고 다음 기동·동기화 성공 뒤
// 보류만 다시 시도한다(회차마다 시도 초기화, 회차 사이 지수 백오프 최대 1시간).
// 연속 5건 일시 실패·로그인 문제는 신고별 횟수 없이 작업 전체를 쉰다(`outage`/`login_required`,
// 지수 백오프 밑값 60초·최대 1시간, 크롤/동기화 성공 직후 깨움).
// 새 답변이 온 신고(7-2)는 저장하지 않고 일반 크롤 대기 큐(영속)에 넣어 "새 답변 — 일반 크롤로 넘김" 을 남긴다.
// 신고번호가 없는 행의 새 활동은 대기열에도 넣지 않고 "새 답변 — 다음 일반 크롤에서 처리(신고번호 없음)" 뒤
// 처리 완료로 센다. 저장 직전 재확인에 걸리면(답변일·처리내용·상태 변경) 처리 완료로 세지 않고
// 시도 횟수 증가 없이 보류로 넘긴다. 어떤 경로로 끝나거나 쉬든(완료·partial·outage·login_required·오류)
// 보류한 수동·단건 넘김 큐 요청을 배출한다.
// 쉬는 동안(7-3)은 동기화를 막지 않는다 — 게이트(`blocksSync`)는 실제 처리 중에만 닫힌다.
// 엔진 간 배제(7-4): 처리 중 표시는 `sync_meta` 영속(갱신 시각·만료), 신고 1건 처리는 일반 동기화와
// 같은 영속 lease(`personal_sync`)를 잡고, 저장 직전 트랜잭션 안에서 답변일·처리내용·상태를 재확인한다.
//
// 취소 수단 없음. 앱 종료 뒤에는 메타 커서부터 이어서 한다. 크롤(수동 동기화·알림 동기화)과는
// `blocksSync` 로 순서를 맞춘다(실제로 처리하는 동안의 시작 요청만 대기열 뒤에 붙는다).
// 크롤링 상태 UI(크롤 창의 진행/중지 버튼, 크롤 run 상태)에는 넣지 않는다.
import 'official_ios_failure.dart';
import 'safepeople_adapter.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../community/capture/community_capture.dart';
import '../community/capture/report_adapter.dart';
import '../community/community_store.dart';
import '../models/report.dart';
import 'app_storage_paths.dart';
import 'community_auth_config.dart';
import 'db_optimize_state.dart';
import 'duplicate_projection_service.dart';
import 'local_db_service.dart';
import 'raw_detail.dart';
import 'standalone_api_service.dart';
import 'standalone_auth_service.dart';
import 'official_api_error.dart';
import 'standalone_parser.dart';
import 'standalone_pending_queue_store.dart';
import 'sync_operation_admission.dart';

part 'db_optimize_runner.dart';

/// 최적화 한 번 훑기 결과(이번 실행분).
class OptimizeRunResult {
  const OptimizeRunResult({
    required this.total,
    required this.done,
    required this.finished,
    required this.stats,
    this.rest,
  });

  final int total;
  final int done;
  final bool finished;
  final Map<String, dynamic> stats;

  /// 끝내지 못한 이유. null 이면 완료·정상 종료·외부 중지 중 하나다.
  /// 'outage'(전역 일시 장애 쉼) | 'login_required'(로그인 필요 쉼) | 'partial'(보류만 남음, 실행 중 아님).
  final String? rest;
}

/// 일시 저장 실패 — 신고별 시도 횟수를 남기고 나중에 다시 시도하라는 신호.
class SaveTransient implements Exception {
  SaveTransient(this.note, {this.personalSaved = false, this.cause});
  final String note;
  final bool personalSaved;
  final Object? cause;
  @override
  String toString() => 'SaveTransient($note)';
}

/// 사용자 화면·상태·영속 로그에는 쉬운 말만 둔다. 원 오류 종류는
/// 닫힌 runtime_diagnostics 분류(`error`)로만 기록한다(릴리스 난독화 대비).
/// 판정 로직은 건드리지 않는다 — 문구·진단만.
void _emitReparseDiag(String code, [Object? error]) {
  RuntimeDiagnostics.emit(
    RuntimeDiagEvent.backgroundCheck,
    RuntimeDiagStage.error,
    code: code,
    error: error,
  );
}

/// 화면 로그에 싣는 note의 쉬운 말. 한글이 이미 있으면 그대로 두고, 알려진
/// 닫힌 token은 뜻을 풀고, 모르는 값·원 예외 텍스트는 사실과 어긋나지 않는 중립 문구로 둔다.
/// tally 키·throw reason 등 판정·통계 값은 건드리지 않는다.
String _reparseNoteKorean(String note) {
  if (note.isEmpty) return note;
  if (note.startsWith('community_store_unavailable')) {
    return '공유 저장소를 열지 못했어요';
  }
  if (note.startsWith('row_changed')) {
    return '다른 곳에서 먼저 저장했어요';
  }
  if (_hasReparseClassName(note)) return '원인을 알 수 없어요';
  switch (note) {
    case 'local_reparse_record_failed':
      return '재파싱 기록을 못 했어요';
    case 'lease_busy':
      return '다른 작업이 처리 중이에요';
    case 'personal_saved_sharing_mark_pending':
      return '공유 확인은 다음에 다시 해요';
    case 'fetch_failed':
    case 'fetch_failed_retryable':
    case 'fetch_failed_permanent':
    case 'fetch_failed_auth':
      return '다시 받아오지 못했어요';
    case 'missing_result':
      return '받은 내용이 비어 있어요';
    case 'timeout':
      return '시간이 초과됐어요';
    default:
      break;
  }
  // 순수 한글(영문 없음)만 그대로 둔다. 한글이 섞인 영문 token·원문은 버린다.
  if (RegExp(r'[가-힣]').hasMatch(note) &&
      !RegExp(r'[A-Za-z]').hasMatch(note)) {
    return note;
  }
  return '원인을 알 수 없어요';
}

/// 원 note의 영문 클래스 이름(릴리스 난독화 대상) 판별.
bool _hasReparseClassName(String s) => RegExp(
  r'[A-Za-z_][A-Za-z0-9_]*Exception\b|[A-Za-z_][A-Za-z0-9_]*Error\b',
).hasMatch(s);

/// 위 note에 대응하는 진단 code(허용 어휘만, 없으면 null).
/// null이면 호출 쪽이 결과에 맞는 일반 code를 둔다.
String? _reparseNoteCode(String note) {
  if (note.startsWith('community_store_unavailable')) {
    return 'community_store_unavailable';
  }
  switch (note) {
    case 'local_reparse_record_failed':
    case 'personal_saved_sharing_mark_pending':
    case 'lease_busy':
    case 'fetch_failed':
    case 'fetch_failed_retryable':
    case 'missing_result':
    case 'timeout':
      return note;
    default:
      return null;
  }
}

/// 시험 전용: note 매핑의 누락을 단언한다(제품 동작 변경 없음).
@visibleForTesting
String reparseNoteKoreanForTest(String note) => _reparseNoteKorean(note);

/// 시험 전용: null이면 매핑 누락(호출 쪽이 중립 code로 둔다).
@visibleForTesting
String? reparseNoteCodeForTest(String note) => _reparseNoteCode(note);

/// lease 대기 중 중지·DB 닫기 — 라운드를 멈추라는 내부 신호(오류 아님).
class _OptimizeStop implements Exception {}

class DbOptimize {
  DbOptimize._();

  /// 크롤과 같은 요청 간격(0.3s).
  static Duration requestInterval = const Duration(milliseconds: 300);

  /// 일시 오류(envelope 단위) 재시도 횟수. 상세 API 안의 `_getWithRetry`(5회/1초)가
  /// 1차 전송 재시도를 맡고, 여기서는 envelope 단위 실패를 이 횟수만큼 다시 받는다.
  static int fetchRetryAttempts = 3;

  /// 일시 실패(네트워크·저장 실패·토큰 갱신 중 예외)를 보류 목록으로 넘기기 전 신고별 시도 횟수
  /// (회차마다 초기화). 3번째 실패에서
  /// 그 신고를 보류 목록에 남기고 이번 회차는 건너뛴다.
  static const int maxRetryAttempts = 3;

  /// 보류 사유(통계 skipped 키).
  /// 영구 건너뜀이 아니라 다음 회차 재시도 대상이다.
  static const String retryExceededReason = 'retry_exceeded';

  /// 전역 장애로 쉬기 전 연속 일시 실패 건수. 이 횟수만큼 연속으로
  /// 일시 실패하면 신고별 시도 횟수를 늘리지 않고(롤백) 작업 전체를 쉰다.
  static int outageThreshold = 5;

  /// 쉼 사이 재시도 간격 밑값(지수 백오프, 최대 [maxRestBackoff] 1시간).
  /// 로그인 쉼은 [loginRetryInterval], 전역 장애 쉼은 [outageRetryInterval],
  /// 보류 재시도 회차 사이는 [roundRetryInterval] 을 쓴다. 시험에서 좁힌다.
  static Duration outageRetryInterval = const Duration(seconds: 60);
  static Duration roundRetryInterval = const Duration(seconds: 60);
  static const Duration maxRestBackoff = Duration(hours: 1);

  /// 쉼 중 동기화 성공 wake· 중지 확인 주기.
  static Duration restPollInterval = const Duration(seconds: 1);

  /// 신고 1건 lease 대기 한계·확인 주기. 다른 엔진이 lease 를 쥐면
  /// 이 한계까지 기다렸다가 일시 실패로 넘기고 다음 신고로 간다.
  static Duration leaseWaitTimeout = const Duration(seconds: 60);
  static Duration leaseWaitPollInterval = const Duration(seconds: 1);

  /// 처리 중 영속 표시(`sync_meta`) 유효 기간. 매 신고 처리 때 갱신하므로
  /// 이 시간보다 오래된 표시는 죽은 작업으로 보고 무시한다.
  static Duration processingMarkerTtl = const Duration(seconds: 120);

  /// 처리 중 영속 표시 키(`sync_meta`). 값은
  /// `{"updated_at": <epoch ms>, "report_id": "<처리 중 ID>"}`.
  /// 별도 엔진(알림 백그라운드)도 읽는다. 실제로 처리하는 동안만 남긴다.
  static const String processingKey = 'detail_raw_optimize_processing';

  /// 동기화 성공 wake 표시 키(`sync_meta`). 값은 epoch ms 문자열.
  /// 쉼 중 확인하면 백오프를 기다리지 않고 바로 다음 회차로 간다.
  static const String wakeKey = 'detail_raw_optimize_wake';

  /// 보류한 수동 동기화 저장 키(`sync_meta`). 하나로 합쳐 실제로 시작될 때까지 남긴다
  /// (값은 합쳐진 1건의 요청 JSON).
  static const String deferredManualKey = 'detail_raw_optimize_deferred';

  /// 보류한 알림 drain 표시 키(`sync_meta`). 알림 대기열 자체는 기존 영속 큐가 맡고,
  /// 여기에는 "최적화 뒤 drain 1회" 표시만 남긴다.
  static const String deferredDrainKey = 'detail_raw_optimize_deferred_drain';

  /// 마지막 최적화 오류 스냅샷 키(`sync_meta`). 새 프로세스에서도 표시줄에 오류를
  /// 보이기 위해 `{at, message, log(최근 20줄)}` 를 남긴다. 재시도 시작·완료 때 지운다.
  static const String lastErrorKey = 'detail_raw_optimize_last_error';

  /// 테스트 주입점. null 이면 실제 `LocalDbService.deleteMeta` 를 쓴다.
  /// 보류 삭제 실패(진단 기록 분기)를 실제 경로로 재현할 때 쓴다.
  @visibleForTesting
  static Future<void> Function(String key)? deleteMetaForTest;

  /// 크롤 실행 중·초기화 대기 때 다음 확인까지 쉬는 시간.
  static Duration waitInterval = const Duration(seconds: 5);

  /// 로그인 필요 때 다음 확인까지 쉬는 시간 — 7-1 에서는 로그인 쉼(`login_required`)
  /// 재시도 간격의 밑값으로 쓴다(지수 백오프, 최대 1시간). 신고당 긴 대기는 두지 않는다.
  static Duration loginRetryInterval = const Duration(seconds: 60);

  /// 실제로 신고를 처리하는 동안만 true 인 동기화 게이트.
  /// `login_required`·`outage`·`partial`·대기 상태에서는 false — 수동·알림 동기화를
  /// 바로 실행하고, 동기화 성공 뒤 최적화를 재판단한다.
  static bool get blocksSync =>
      DbOptimizeState.state == 'running' && DbOptimizeState.stage == 'running';

  /// 별도 엔진(알림 백그라운드)이 보는 처리 중 영속 표시가 살아 있으면 true.
  static Future<bool> isProcessingPersisted() async {
    try {
      final raw = await LocalDbService.getMeta(processingKey);
      if (raw == null || raw.isEmpty) return false;
      final data = jsonDecode(raw);
      if (data is! Map) return false;
      final at = int.tryParse('${data['updated_at'] ?? ''}');
      if (at == null) return false;
      return DateTime.now().millisecondsSinceEpoch - at <
          processingMarkerTtl.inMilliseconds;
    } catch (_) {
      return false;
    }
  }

  /// 처리 중 영속 표시를 갱신한다(매 신고 처리 때). 실패하면 무시한다.
  static Future<void> touchProcessingMarker(String reportId) async {
    try {
      await LocalDbService.setMeta(
        processingKey,
        jsonEncode({
          'updated_at': DateTime.now().millisecondsSinceEpoch,
          'report_id': reportId,
        }),
      );
    } catch (_) {}
  }

  /// 처리 중 영속 표시를 지운다(쉼·완료·중지 때). 실패하면 무시한다(만료로 사라짐).
  static Future<void> clearProcessingMarker() async {
    try {
      await LocalDbService.deleteMeta(processingKey);
    } catch (_) {}
  }

  static bool get isRunning => DbOptimizeState.isRunning;

  static Future<void>? _running;
  static bool _stopRequested = false;

  /// 동기화 종료 훅 재진입 방지. 보류 재시도 starter 가 다시 동기화를 일으키고 그
  /// 종료 훅이 또 보류를 보려 하면(무한 재귀) 그냥 둔다 — 바깥 훅이 이미 처리 중이다.
  static bool _notifyingSyncFinished = false;

  /// 보류 실행 재진입 방지. `_afterFinish`·`_afterError`·종료 훅이 직접 부른 바깥 실행이
  /// 끝나기 전, starter 가 일으킨 동기화·drain 의 종료 훅이 또 실행을 부르면(보류가 아직
  /// 지워지지 않아 중복 시작됨) 그냥 둔다 — 바깥 실행이 지우기까지 맡는다.

  static bool _dispatchingDeferred = false;

  /// 끝나면 자동 시작할 대기 작업(수동 동기화·알림 동기화가 등록).
  /// import 순환을 피하려고 콜백으로 받는다(SyncEngine·StandaloneAutoSyncService 가 등록).
  static final List<Future<void> Function()> _afterFinishHooks = [];

  static void addAfterFinishHook(Future<void> Function() hook) {
    if (!_afterFinishHooks.contains(hook)) _afterFinishHooks.add(hook);
  }

  @visibleForTesting
  static void clearAfterFinishHooksForTest() => _afterFinishHooks.clear();

  /// 테스트 주입점. null 이면 실제 저장소·API·파일을 쓴다.
  @visibleForTesting
  static Future<CommunityStore?> Function()? openStoreForTest;

  @visibleForTesting
  static Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
  Function(String id)?
  fetchDetailForTest;

  @visibleForTesting
  static Future<CaptureResult?> Function(
    Map<String, Object?> adapterInput,
    String id,
  )?
  captureForTest;

  @visibleForTesting
  static Directory? rawFileDirForTest;

  @visibleForTesting
  static DateTime Function()? nowForTest;

  @visibleForTesting
  static Timer Function(Duration, void Function())? timerFactoryForTest;

  @visibleForTesting
  static void resetForTest() {
    DbOptimizeState.resetForTest();
    _running = null;
    _stopRequested = false;
    _notifyingSyncFinished = false;
    _dispatchingDeferred = false;
    _syncSuccessWake = false;
    _restArmed = false;
    _retryTimer?.cancel();
    _retryTimer = null;
    nowForTest = null;
    timerFactoryForTest = null;
    startAllowed = null;
    _lastIsSyncing = null;
    _lastRebuildPending = null;
    openStoreForTest = null;
    fetchDetailForTest = null;
    captureForTest = null;
    deleteMetaForTest = null;
    rawFileDirForTest = null;
    namespaceForTest = null;
    datasetIdForTest = null;
    dbPathForTest = null;
    manualStarter = null;
    drainStarter = null;
    requestInterval = const Duration(milliseconds: 300);
    fetchRetryAttempts = 3;
    waitInterval = const Duration(seconds: 5);
    loginRetryInterval = const Duration(seconds: 60);
    outageThreshold = 5;
    outageRetryInterval = const Duration(seconds: 60);
    roundRetryInterval = const Duration(seconds: 60);
    restPollInterval = const Duration(seconds: 1);
    leaseWaitTimeout = const Duration(seconds: 60);
    leaseWaitPollInterval = const Duration(seconds: 1);
    processingMarkerTtl = const Duration(seconds: 120);
    _afterFinishHooks.clear();
    LocalDbService.upgradeLog.clear();
    LocalDbService.upgradeRunning = false;
  }

  // ── DB 정체 확인(복원·모드 전환·교체 감지) ──

  /// 시험 주입점. null 이면 실제 저장소·DB 경로를 읽는다.
  @visibleForTesting
  static Future<String> Function()? datasetIdForTest;

  @visibleForTesting
  static Future<String> Function()? dbPathForTest;

  /// 시작 때 잡은 DB 정체(개인 DB 경로·커뮤니티 데이터셋). 매 신고 처리 때 비교해 다르면
  /// 복원·교체로 보고 현재 신고를 끝내고 멈춘다.
  static Future<(String, String)> _captureIdentity() async {
    var path = '';
    var dataset = '';
    try {
      path = dbPathForTest != null
          ? await dbPathForTest!()
          : await LocalDbService.getDbPath();
    } catch (_) {}
    try {
      if (datasetIdForTest != null) {
        dataset = await datasetIdForTest!();
      } else {
        final store = openStoreForTest != null
            ? await openStoreForTest!()
            : await CommunityStore.open();
        // The work generation is part of the identity: a withdrawal/reset bumps it and stops the run.
        dataset =
            '${await store?.localDatasetId() ?? ''}|${await store?.meta('work_generation') ?? '0'}';
      }
    } catch (_) {
      // An unreadable identity is isolated here (an empty part); it never aborts the start of a run.
    }
    return (path, dataset);
  }

  static Future<bool> _identityChanged((String, String) start) async {
    try {
      return await _captureIdentity() != start;
    } catch (_) {
      return false; // 확인 실패하면 막지 않는다
    }
  }

  // ── 보류 요청 영속(수동 1건 합침 + drain 표시) ──

  /// 끝나면 보류 요청을 실제로 시작하는 함수. import 순환을 피하려고 SyncEngine·
  /// StandaloneAutoSyncService 가 등록한다(지연 등록 + 게이트 통과 때 eager 등록).
  /// 반환: 실제로 시작했으면 true — false 면 보류를 유지한다(유실 금지).
  static Future<bool> Function()? manualStarter;
  static Future<bool> Function()? drainStarter;

  /// 보류한 수동 동기화를 하나로 합쳐 영속한다. 여러 건은 조건을 합쳐 1건으로 남긴다
  /// (전체동기화·데이터유지 OR, catchupKey 는 먼저 온 것, background 는 모두 background 일 때만).
  /// 실제로 시작될 때까지 DB 에 남는다.
  static Future<int> deferManualSync({
    required bool fullSync,
    required bool preserveDataset,
    bool readAllFinished = false,
    String? catchupKey,
    required bool backgroundWorker,
  }) async {
    var entry = <String, dynamic>{
      'fullSync': fullSync,
      'preserveDataset': preserveDataset,
      'readAllFinished': readAllFinished,
      'catchupKey': catchupKey,
      'backgroundWorker': backgroundWorker,
    };
    try {
      final raw = await LocalDbService.getMeta(deferredManualKey);
      if (raw != null && raw.isNotEmpty) {
        final old = jsonDecode(raw);
        if (old is Map) {
          entry = {
            'fullSync': (old['fullSync'] == true) || fullSync,
            'preserveDataset':
                (old['preserveDataset'] == true) || preserveDataset,
            'readAllFinished':
                (old['readAllFinished'] == true) || readAllFinished,
            'catchupKey': old['catchupKey'] ?? catchupKey,
            'backgroundWorker':
                (old['backgroundWorker'] != false) && backgroundWorker,
          };
        }
      }
    } catch (_) {
      // 합치기 실패하면 새 요청으로 덮는다.
    }
    try {
      await LocalDbService.setMeta(deferredManualKey, jsonEncode(entry));
    } catch (_) {}
    return 1;
  }

  static Future<Map<String, dynamic>?> peekManualSync() async {
    try {
      final raw = await LocalDbService.getMeta(deferredManualKey);
      if (raw == null || raw.isEmpty) return null;
      final data = jsonDecode(raw);
      return data is Map<String, dynamic> ? data : null;
    } catch (_) {
      return null;
    }
  }

  /// 지우지 않고 읽는다(시작 성공 뒤에 지움).
  static Future<bool> hasDeferredManual() async =>
      await peekManualSync() != null;

  static Future<void> clearDeferredManual() async {
    try {
      await LocalDbService.deleteMeta(deferredManualKey);
    } catch (_) {}
  }

  static Future<void> markDrainDeferred() async {
    try {
      await LocalDbService.setMeta(deferredDrainKey, '1');
    } catch (_) {}
  }

  static Future<bool> isDrainDeferred() async {
    try {
      return await LocalDbService.getMeta(deferredDrainKey) == '1';
    } catch (_) {
      return false;
    }
  }

  static Future<void> clearDrainDeferred() async {
    try {
      await LocalDbService.deleteMeta(deferredDrainKey);
    } catch (_) {}
  }

  // ── 메타 ───────────────────────────────────────────────────────────────────

  static Future<Map<String, dynamic>?> readMeta() async {
    final raw = await LocalDbService.getMeta(DbOptimizeState.metaKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final data = jsonDecode(raw);
      return data is Map<String, dynamic> ? data : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> writeMeta(Map<String, dynamic> payload) =>
      LocalDbService.setMeta(DbOptimizeState.metaKey, jsonEncode(payload));

  /// `target != 현재 파서 버전` 이거나 `done` 이 아니면 시작/이어서 한다.
  /// target 비교는 [sameTarget] 세대 비교다 — 예전 메타를 가져와도
  /// 같은 세대면 처음부터 훑지 않고 보류만 이어서 처리한다.
  static Future<bool> needsRun() async {
    final meta = await readMeta();
    if (meta == null) return true;
    if (!sameTarget(meta['target'], mobileParserVersion)) return true;
    return meta['done'] != true;
  }

  /// 보류(`holds`)만 남아 다음 재시도 시각을 기다리는 상태인가(현재 파서 세대, 순회는 끝남).
  /// 이 상태는 "준비 완료"로 본다 — 보류가 풀리기를 기다리며 원본 전송을 영원히 막지 않는다.
  static bool holdsOnly(Map<String, dynamic>? meta) {
    if (meta == null || meta['done'] == true) return false;
    if (!sameTarget(meta['target'], mobileParserVersion)) return false;
    final cursor = meta['cursor'];
    if (cursor is String && cursor.isNotEmpty) return false;
    final holds = meta['holds'] ?? meta['pending'];
    return holds is List && holds.isNotEmpty;
  }

  /// target 세대 정규화. 서버·모바일 접두사(`pc-`·`mobile-`)만 떼고 비교한다 —
  /// 한쪽에서 만든 partial 메타를 다른 쪽이 가져오면 holds 만 이어서 처리한다
  /// (같은 target 세대일 때).
  static String canonicalTarget(Object? target) =>
      '$target'.replaceFirst(RegExp(r'^(pc|mobile)-'), '');

  /// 같은 target 세대면 true.
  static bool sameTarget(Object? a, Object? b) =>
      canonicalTarget(a) == canonicalTarget(b);

  /// `next_retry_at` 읽기 — UTC ISO8601 문자열(정본).
  /// 예전에 쓰던 epoch 초 숫자(문자열 숫자 포함)도 다음 재시도 시각으로
  /// 받아 하위호환한다. 없거나 0 이하면 null.
  static DateTime? parseNextRetryAt(Object? value) {
    if (value == null) return null;
    if (value is num) {
      final seconds = value.toDouble();
      if (seconds <= 0) return null;
      final ms = seconds < 1e12 ? (seconds * 1000).round() : seconds.round();
      return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    }
    final text = '$value'.trim();
    if (text.isEmpty) return null;
    final asNumber = double.tryParse(text);
    if (asNumber != null) return parseNextRetryAt(asNumber);
    try {
      return DateTime.parse(text).toUtc();
    } catch (_) {
      return null;
    }
  }

  /// `next_retry_at` 쓰기 — UTC ISO8601 문자열. 없으면 키를 생략한다.
  static String formatNextRetryAt(DateTime moment) =>
      moment.toUtc().toIso8601String();

  // ── 대기 사유 확인 ─────────────────────────────────────────────────────────

  /// 크롤이 끝날 때까지·초기화가 끝날 때까지 기다린다. 중단되면 false.
  static Future<bool> waitForTurn({
    bool Function()? isSyncing,
    Future<bool> Function()? rebuildPending,
    Duration? wait,
    bool Function()? isStopped,
  }) async {
    final pause = wait ?? waitInterval;
    var first = true;
    while (true) {
      if ((isStopped ?? () => _stopRequested)()) return false;
      if (LocalDbService.closeRequested) return false;
      var pending = false;
      try {
        pending = await rebuildPending?.call() ?? false;
      } catch (_) {
        pending = true; // 확인 실패하면 막는다(fail-closed)
      }
      if (pending) {
        DbOptimizeState.update(
          state: 'paused',
          stage: 'waiting_rebuild',
          message: '초기화가 끝나면 이어서 해요',
        );
        if (first) {
          DbOptimizeState.appendLog('초기화가 끝나면 시작해요');
          first = false;
        }
      } else if ((isSyncing?.call() ?? false)) {
        DbOptimizeState.update(
          state: 'paused',
          stage: 'waiting_crawl',
          message: '동기화가 끝나면 이어서 해요',
        );
        if (first) {
          DbOptimizeState.appendLog('동기화가 끝나면 시작해요');
          first = false;
        }
      } else {
        return true;
      }
      await Future<void>.delayed(pause);
    }
  }

  // ── 신고 처리 ──────────────────────────────────────────────────────────────

  static Future<(Map<String, dynamic>?, String)> storedResult(
    String reportId,
  ) async {
    final row = await LocalDbService.getDetailRaw(reportId);
    if (row == null) return (null, 'missing');
    final blob = row['raw_zlib'];
    final sha = row['raw_sha256']?.toString() ?? '';
    if (blob is! Uint8List && blob is! List<int>) return (null, 'corrupt');
    try {
      final payload = decompressAndVerifyRawDetail(
        blob is Uint8List
            ? blob
            : Uint8List.fromList(List<int>.from(blob as List)),
        sha,
      );
      final envelope = jsonDecode(utf8.decode(payload));
      if (envelope is! Map<String, dynamic>) return (null, 'corrupt');
      return (envelope, 'ok');
    } catch (_) {
      return (null, 'corrupt');
    }
  }

  /// HTTP 상태와 신고 소멸 증거를 따로 판정한다. 신고 ID나 예외 전문의
  /// 숫자·로그인 문구로 실패 유형을 정하지 않는다. 구 어댑터는 HTTP 위치만 해석한다.
  static String classifyFetchError(Object error) {
    if (error is TokenExpiredException) return 'auth';
    if (error is OfficialApiException) {
      if (error.requiresLogin) return 'auth';
      return error.reportUnavailable &&
              const [404, 410].contains(error.httpStatus)
          ? 'permanent'
          : 'retryable';
    }
    if (error is OfficialNetworkException ||
        error is OfficialRateLimitedException) {
      return 'retryable';
    }
    if (error is AuthTemporarilyUnavailableException ||
        error is LoginRejectedException) {
      return 'auth';
    }
    final status = legacyOfficialHttpStatus(error);
    if (const [401, 403, 419].contains(status)) return 'auth';
    if (const [404, 410].contains(status)) return 'permanent';
    return 'retryable';
  }

  // 새 진단만 코드로 만든다. 저장된 로그·note와 원래 오류 분류는 건드리지 않는다.
  static String _fetchFailureNote(Object error, String outcome) {
    final raw = error.toString();
    // 닫힌 코드는 그대로 둔다.
    if (RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(raw)) return raw;
    // 한글 안내는 영문 token·예외 원문이 섞여 있지 않을 때만 그대로 둔다.
    if (RegExp(r'[가-힣]').hasMatch(raw) &&
        !RegExp(r'[A-Za-z]').hasMatch(raw)) {
      return raw;
    }
    return 'fetch_failed_$outcome';
  }

  static Future<({Map<String, dynamic>? envelope, String outcome, String note})>
  fetchEnvelope(
    String reportId, {
    Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
    Function(String id)?
    fetchFn,
    int? attempts,
    Duration? interval,
  }) async {
    final fetch =
        fetchFn ?? fetchDetailForTest ?? StandaloneApiService.fetchReportDetail;
    var lastNote = '';
    for (var i = 0; i < (attempts ?? fetchRetryAttempts); i++) {
      try {
        final fetched = await fetch(reportId);
        final envelope = fetched.envelope;
        if (envelope.containsKey('result') && !envelope.containsKey('error')) {
          return (envelope: envelope, outcome: 'ok', note: '');
        }
        final error = '${envelope['error'] ?? 'No result key'}';
        final outcome = classifyFetchError(error);
        lastNote = envelope['error'] == null
            ? 'missing_result'
            : _fetchFailureNote(error, outcome);
        if (outcome == 'retryable') {
          final gap = interval ?? requestInterval;
          if (gap > Duration.zero) {
            await Future<void>.delayed(gap);
          }
          continue;
        }
        return (envelope: null, outcome: outcome, note: lastNote);
      } catch (e) {
        if (stopsOfficialIosRun(e)) rethrow;
        if (isOfficialIosItemFailure(e)) {
          SyncEngine.emitOfficialFailure(e);
          return (
            envelope: null,
            outcome: 'official_item:${officialIosFailureKind(e)}',
            note: officialFailureMessage(e, fallback: ''),
          );
        }
        final outcome = classifyFetchError(e);
        lastNote = _fetchFailureNote(e, outcome);
        if (outcome == 'auth') {
          return (envelope: null, outcome: 'auth', note: lastNote);
        }
        if (outcome == 'permanent') {
          return (envelope: null, outcome: 'permanent', note: lastNote);
        }
        if (i + 1 < (attempts ?? fetchRetryAttempts)) {
          final gap = interval ?? requestInterval;
          if (gap > Duration.zero) await Future<void>.delayed(gap);
          continue;
        }
        return (envelope: null, outcome: 'retryable', note: lastNote);
      }
    }
    return (envelope: null, outcome: 'retryable', note: lastNote);
  }

  static Report? parseStoredResult(
    String reportId,
    Map<String, dynamic> result, {
    Map<String, dynamic>? envelope,
  }) {
    try {
      // 파서 입력은 지금처럼 `result` 이다. 목록 값은 상세에서 읽는다(재파싱은 목록 열을 쓰지 않음).
      return parseJsonToReport(
        const {},
        result,
        nativeSupplementCompletion: nativeSupplementCompletionFromEnvelope(
          envelope,
        ),
        supplementFiles: supplementAttachmentFiles(envelope),
      );
    } catch (e) {
      DbOptimizeState.appendLog('$reportId 내용을 읽지 못해 건너뛰었어요.');
      _emitReparseDiag('parse_failed', e);
      return null;
    }
  }

  /// 재파싱 1건 저장. [ReparseSkipped] 는 로그 뒤 그대로 던진다(영구 건너뜀 확정 —
  /// 호출자가 사유를 집계한다). [ReparseConflict] 는 그대로 던진다(다른 엔진이 그사이
  /// 저장함 — 덮지 않고 다음 회차로 넘기며 시도 횟수는 늘리지 않는다).
  /// 일시 실패(저장소 없음·캡처·저장 예외·lease 대기 초과)는 [SaveTransient] 로
  /// 던진다(시도 횟수 누적·재시도). [CaptureStoreUnavailable] 은 그대로 던진다
  /// (작업 전체를 멈춘다). 반환: 바뀐 신고면 true.
  ///
  /// 신고 1건 처리는 일반 동기화와 같은 영속 lease(`personal_sync`)를 잡고 한다
  /// 다른 엔진이 lease 를 쥐면 [leaseWaitTimeout] 까지 기다렸다가
  /// 일시 실패로 넘긴다. 캡처(커뮤니티 쓰기)는 개인 DB 트랜잭션 밖에서 먼저 하고
  /// 개인 DB 쓰기는 뒤 트랜잭션에서 한다 — 일반 저장과 같은 잠금 순서다.
  /// [preRead] 는 lease 전에 읽은 기준 행(없으면 여기서 읽는다). lease 안에서 다시
  /// 읽은 행의 답변일·처리내용·상태가 기준과 다르면 저장하지 않는다.
  ///
  /// 공유 캡처 입력의 목록 값(상태·신고번호·신고명·신고일·만족도조사여부·별점·별점사유 —
  /// 일반 동기화가 목록·만족도에서 채우는 열 전부)과 진행 상태·사진 촬영 값은
  /// lease 안에서 읽은 기존 행 스냅샷으로 채운다(일반 동기화와 같은 규칙).
  /// DB 목록 열은 갱신하지 않는다.
  static Future<bool> saveReparsed(
    Report report,
    String entryValue,
    String category, {
    RawDetailUpsert? rawDetail,
    String rawContent = '',
    Map<String, int>? tallyChanged,
    Map<String, int>? tallyEvents,
    Future<CaptureResult?> Function(
      Map<String, Object?> adapterInput,
      String id,
    )?
    captureFn,
    Future<CommunityStore?> Function()? openStore,
    String? projectNamespace,
    File? retryFile,
    Map<String, Object?>? preRead,
    required LocalCaptureJudge sharing,
  }) async {
    final capture = captureFn ?? captureForTest;
    CommunityStore? store;
    try {
      store = openStore != null
          ? await openStore()
          : (openStoreForTest != null
                ? await openStoreForTest!()
                : await CommunityStore.open());
    } catch (e) {
      DbOptimizeState.appendLog('${report.id} 공유 저장소를 열지 못했어요.');
      throw SaveTransient('community_store_unavailable', cause: e);
    }
    if (store == null) {
      DbOptimizeState.appendLog('${report.id} 공유 저장소를 열지 못했어요.');
      throw SaveTransient('community_store_unavailable');
    }
    final leaseStore = store;
    final base = preRead != null
        ? Map<String, Object?>.from(preRead)
        : await LocalDbService.readReparseBase(report.id);
    if (base == null) {
      DbOptimizeState.appendLog('${report.id} 휴대폰에 내용이 없어 건너뛰었어요.');
      throw ReparseSkipped('no_report');
    }
    CaptureResult? cap;
    var changed = false;
    // 공유는 확정됐는데 개인 DB 쓰기가 아직인 이벤트. 뒤 UPDATE·원본 저장이 실패해
    // 롤백되면 이 이벤트의 personal_save_state 를 failed 로 표시한다(일반 동기화와 같음).
    CaptureResult? capturedBeforePersonalSave;
    try {
      final leaseDeadline = DateTime.now().add(leaseWaitTimeout);
      while (true) {
        if (_stopRequested || LocalDbService.closeRequested) {
          throw _OptimizeStop();
        }
        final outcome = await SyncOperationAdmission.runPersonal(
          () async {
            // lease 안에서: 재확인 → 캡처(커뮤니티 쓰기) → 개인 DB 저장(트랜잭션).
            final now = await LocalDbService.readReparseBase(report.id);
            if (now == null) throw ReparseSkipped('no_report');
            for (final key in const ['답변일', '처리내용', '상태']) {
              if ('${now[key] ?? ''}' != '${base[key] ?? ''}') {
                throw ReparseConflict('row_changed:$key');
              }
            }
            final saved = await LocalDbService.reparseReportWithCapture(
              report,
              category,
              entryValue,
              rawContent: rawContent,
              ssnpcCd: report.ssnpcCd,
              ssnpcType: report.ssnpcType,
              rawDetail: rawDetail,
              baseRow: now,
              capture: (captureReport, photoFirst, photoLast) async {
                final adapterInput = buildReportAdapterInput(
                  captureReport,
                  entryValue,
                  category: category,
                  photoFirstCapture: photoFirst,
                  photoLastCapture: photoLast,
                );
                CaptureResult? inner;
                if (capture != null) {
                  inner = await capture(adapterInput, report.id);
                } else {
                  final ns =
                      projectNamespace ??
                      namespaceForTest ??
                      _projectNamespace();
                  inner = await captureReal(
                    adapterInput,
                    report.id,
                    store: leaseStore,
                    projectNamespace: ns,
                    rawDetail: rawDetail,
                    rawFields: now,
                    sharing: sharing,
                  );
                }
                capturedBeforePersonalSave = inner;
                return inner;
              },
            );
            changed = saved.changed;
            cap = saved.cap;
            return (ran: true, changed: changed);
          },
          (ran: false, changed: false),
          openStore: () async => leaseStore,
          stopRequested: () => _stopRequested || LocalDbService.closeRequested,
        );
        if (outcome.ran) break;
        if (!DateTime.now().isBefore(leaseDeadline)) {
          DbOptimizeState.appendLog(
            '${report.id} 저장 대기(다른 작업이 처리 중이라 다음에 다시 시도해요)',
          );
          throw SaveTransient('lease_busy');
        }
        final poll = leaseWaitPollInterval;
        if (poll > Duration.zero) {
          await Future<void>.delayed(poll);
        }
      }
    } on ReparseSkipped catch (e) {
      DbOptimizeState.appendLog('${report.id} 건너뛰었어요.');
      _emitReparseDiag(
        e.reason == 'no_report' ? 'no_report' : 'skipped',
        e,
      );
      rethrow;
    } on ReparseConflict {
      rethrow;
    } on CaptureStoreUnavailable {
      rethrow;
    } on _OptimizeStop {
      rethrow;
    } catch (e) {
      DbOptimizeState.appendLog('${report.id} 저장을 못 했어요. 다음에 다시 시도해요.');
      _emitReparseDiag('local_reparse_record_failed', e);
      try {
        await markPersonalSave(
          capturedBeforePersonalSave?.eventId,
          false,
          store: store,
        );
      } catch (_) {}
      throw SaveTransient('local_reparse_record_failed', cause: e);
    }
    try {
      await markPersonalSave(cap?.eventId, true, store: store);
    } catch (error) {
      DbOptimizeState.appendLog(
        '${report.id} 개인 내용은 저장했어요. 공유 확인은 다음에 다시 해요.',
      );
      _emitReparseDiag('personal_saved_sharing_mark_pending', error);
      if (cap?.eventId != null) {
        CommunityUploadHooks.wakeCollectionUpload(trigger: 'realtime');
      }
      throw SaveTransient(
        'personal_saved_sharing_mark_pending',
        personalSaved: true,
        cause: error,
      );
    }
    if (cap?.eventId != null) {
      CommunityUploadHooks.wakeCollectionUpload(trigger: 'realtime');
    }
    if (changed && tallyChanged != null) {
      tallyChanged['changed'] = (tallyChanged['changed'] ?? 0) + 1;
    }
    // 바뀐 신고 중 실제로 새 journal 행이 생긴 것만 공유 재전송으로 센다.
    if (cap?.eventId != null && tallyEvents != null) {
      tallyEvents['events'] = (tallyEvents['events'] ?? 0) + 1;
    }
    return changed;
  }

  static Future<CaptureResult?> captureReal(
    Map<String, Object?> adapterInput,
    String id, {
    required CommunityStore? store,
    required String projectNamespace,
    required LocalCaptureJudge sharing,
    RawDetailUpsert? rawDetail,
    Map<String, Object?> rawFields = const {},
  }) async {
    void pending(String reason) {
      DbOptimizeState.appendLog('$id 공유 준비가 필요해 개인 재파싱만 진행해요.');
      debugPrint('reparse_pending:$reason id=$id');
    }
    try {
      final draft = await LocalCaptureDraft.beforeFetch(
        sharing: sharing,
        store: store,
        projectNamespace: projectNamespace,
      );
      final scope = draft.scope;
      if (scope == null) {
        // 연동 안 함이 정해진 경우와 판정을 읽지 못한 경우를 나눠 남긴다.
        pending(
          draft.sharingStopReason ??
              (draft.sharingSettled
                  ? 'not_selected_or_revoked'
                  : 'sharing_undetermined'),
        );
        return null;
      }
      final prior = await store!.db.rawQuery(
        'SELECT * FROM source_journal WHERE local_dataset_id=? AND source_report_id=? ORDER BY source_revision DESC LIMIT 1',
        [scope.localDatasetId, id],
      );
      if (prior.isEmpty ||
          !sameGrantObservationScope(
            observation: prior.single,
            localDatasetId: scope.localDatasetId,
            context: scope.context,
            projectNamespace: projectNamespace,
          ) ||
          prior.single['personal_save_state'] != 'saved' ||
          prior.single['blocked_reason'] != null ||
          prior.single['raw_event_json'] == null) {
        pending('original_observation_unavailable');
        return null;
      }
      final original =
          jsonDecode(prior.single['raw_event_json'] as String) as Map;
      final effectiveFields = <String, Object?>{
        ...rawFields,
        ...?((adapterInput['_raw_fields'] as Map?)?.cast<String, Object?>()),
      };
      final snapshot = rawDetail == null
          ? (await loadStoredRawSnapshot(id, fields: effectiveFields)).snapshot
          : await rawSnapshotIfReady(store, rawDetail, effectiveFields);
      if (snapshot == null ||
          (original['raw'] as Map?)?['sha256'] !=
              (snapshot['raw'] as Map)['sha256']) {
        pending('original_raw_changed');
        return null;
      }
      return await capture(
        adapterInput,
        scope: scope,
        sourceReportId: id,
        trigger: DbOptimizeState.reparseTrigger,
        rawDetailSnapshot: snapshot,
        store: store,
        beforeWrite: (tx) =>
            SyncOperationAdmission.checkOwnership(executor: tx),
      );
    } catch (error) {
      // This path does LOCAL recording only, never shared HTTP. A real local
      // record failure remains an error/retry, not an unavailable-server skip.
      // No-selection/revocation/hold above are ordinary private-only saves.
      DbOptimizeState.appendLog(
        '$id 공유 관측을 휴대폰에 기록하지 못해 이 신고의 재파싱을 다시 시도해야 해요.',
      );
      rethrow;
    }
  }

  static String _projectNamespace() {
    try {
      return projectNamespace(CommunityAuthConfig.fromEnvironment.supabaseUrl);
    } catch (_) {
      return 'unconfigured';
    }
  }

  static String? namespaceForTest;

  static Future<void> ensureRawFile(
    String reportId,
    Map<String, dynamic> sanitized, {
    Directory? dir,
  }) async {
    try {
      final targetDir =
          dir ??
          rawFileDirForTest ??
          await AppStoragePaths.rawDetailsDirectory();
      final targetPath = rawFilePath(reportId, targetDir);
      if (targetPath == null || await File(targetPath).exists()) return;
      await writeRawDetailFile(reportId, sanitized, dir: targetDir);
    } catch (e) {
      debugPrint('원본 파일 쓰기 실패 — DB 저장은 유지합니다: ${e.runtimeType}');
    }
  }

  /// 신고 ID 순으로 전부 처리한다(동기 — 시험·백그라운드 작업이 함께 쓴다).
  ///
  /// target 세대가 바뀌면 커서·통계·시도 횟수를 버리고 처음부터,
  /// 영구 실패(없음·삭제)·파싱 불가만 건너뛰고 일시 실패는 신고별 attempts 에 누적해 3번째 실패에서
  /// 보류(`holds`)로 넘기며, done=true 는 보류가 비었을 때만 기록한다. 보류만 남고 한 바퀴를
  /// 끝내면 `partial`(실행 중 아님, round+1·다음 재시도 시각 기록)로 쉬고, 다음 실행에는
  /// 보류만 다시 시도한다(같은 키·같은 모양).
  /// 매 신고 처리 때 DB 정체를 확인해 복원·교체가 끼면 현재 신고를 끝내고 멈춘다
  /// (옛 ID 목록·커서·done 을 새 DB 에 쓰지 않음). closeDb 로 멈춰도 상태를 정리한다.
  static Future<OptimizeRunResult> processAll({
    required LocalCaptureJudge sharing,
    Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
    Function(String id)?
    fetchFn,
    bool Function()? isSyncing,
    Future<bool> Function()? rebuildPending,
    Duration? interval,
    Duration? wait,
    bool Function()? isStopped,
  }) async {
    final runner = await _DbOptimizeRunner.prepare(
      sharing: sharing,
      fetchFn: fetchFn,
      isSyncing: isSyncing,
      rebuildPending: rebuildPending,
      gap: interval ?? requestInterval,
      wait: wait,
      isStopped: isStopped,
    );
    return runner.run();
  }

  /// 끝나면 대기 작업·보류 요청을 이어서 시작한다(메모리 훅은 순서대로, 보류는 영속분).
  static Future<void> _afterFinish() async {
    for (final hook in List.of(_afterFinishHooks)) {
      try {
        await hook();
      } catch (_) {}
    }
    await _runDeferredStartersFromExit();
  }

  /// 보류 요청 시작(수동 1건 합침 + drain 1회). 실제로 시작된 뒤에만 보류를 지운다
  /// (유실 금지 — started 표시는 쓰지 않는다).
  /// 지우기 실패는 진단 기록만 남긴다. 드물게 다음 훅·실행에서 한 번 더 시작될 수 있으나
  /// 요청 유실보다 낫다. 시작 실패·busy·거절·취소면 보류는 그대로 남아 다음에 시작한다.
  static Future<void> runDeferredStarters() async {
    // 재진입이면 그냥 둔다. 바깥 실행이 starter 완료 뒤 보류 지우기까지 맡는다.
    // (_afterFinish·_afterError 직접 호출 + starter 가 일으킨 동기화·drain 종료 훅의
    // 중첩 호출이 같은 보류를 두 번 시작하지 않게 — 유실이 아닌 중복 방지가 목적.)
    if (_dispatchingDeferred) return;
    _dispatchingDeferred = true;
    final failed = <String>[];
    Object? firstError;
    StackTrace? firstStack;
    // 한 시작점이 실패해도 다른 시작점은 시도한다. 실패는 삼키지 않는다: 원래 오류 종류를
    // 진단에, 쉬운 말 한 줄을 작업 기록에 남기고 끝에 호출자에게 알린다. 보류 요청은 지우지
    // 않으므로 다음 기회에 다시 시작한다.
    Future<void> attempt(
      String which,
      Future<bool> Function()? starter,
      Future<bool> Function() deferred,
      String key,
    ) async {
      try {
        if (starter != null && await deferred()) {
          if (await starter()) await _clearDeferredLogged(key);
        }
      } catch (error, stack) {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.channel,
          RuntimeDiagStage.error,
          code: 'deferred_start_failed',
          error: error,
        );
        DbOptimizeState.appendLog('미뤄 둔 동기화를 시작하지 못했어요. 다음 기회에 다시 시작해요.');
        failed.add(which);
        firstError ??= error;
        firstStack ??= stack;
      }
    }

    try {
      await attempt(
        'manual',
        manualStarter,
        hasDeferredManual,
        deferredManualKey,
      );
      await attempt('drain', drainStarter, isDrainDeferred, deferredDrainKey);
    } finally {
      _dispatchingDeferred = false;
    }
    if (failed.isNotEmpty) {
      Error.throwWithStackTrace(
        DeferredStartFailed(failed, firstError!),
        firstStack!,
      );
    }
  }

  /// 내부 종료 경로(최적화 끝·오류·쉼, 동기화 끝 알림)에서 보류 시작점을 부른다. 시작점
  /// 실패는 [runDeferredStarters]가 이미 기록했고 보류 요청은 남아 있으므로, 그 typed 실패만
  /// 받아 종료 흐름을 이어 간다(다른 예외는 그대로 올라간다).
  static Future<void> _runDeferredStartersFromExit() async {
    try {
      await runDeferredStarters();
    } on DeferredStartFailed {
      // 기록됨(진단·작업 기록). 보류는 다음 기회에 다시 시작한다.
    }
  }

  /// 시작 성공 뒤 보류 기록을 지운다. 실패하면 진단 기록만 남긴다(다음에 한 번 더
  /// 시작될 수 있음 — 요청 유실보다 낫다).
  static Future<void> _clearDeferredLogged(String key) async {
    try {
      final deleter = deleteMetaForTest;
      if (deleter != null) {
        await deleter(key);
      } else {
        await LocalDbService.deleteMeta(key);
      }
    } catch (e) {
      DbOptimizeState.appendLog('보류 기록을 지우지 못했어요. 다음에 다시 시작할 수 있어요.');
      _emitReparseDiag('deferred', e);
    }
  }

  /// 쉼 사이 재시도 간격: 밑값의 2의 거듭제곱, 최대 1시간.
  /// [restRounds] 는 이번 구동에서 쉼으로 끝난 회차 수(1부터).
  static Duration restBackoff(String rest, int restRounds) {
    final base = switch (rest) {
      'login_required' => loginRetryInterval,
      'outage' => outageRetryInterval,
      _ => roundRetryInterval,
    };
    var delay = base;
    for (var i = 1; i < restRounds; i++) {
      if (delay >= maxRestBackoff) break;
      delay *= 2;
      if (delay > maxRestBackoff) {
        delay = maxRestBackoff;
        break;
      }
    }
    return delay;
  }

  /// 동기화 성공 wake(메모리 + 영속). 쉬는 최적화는 백오프를 기다리지 않고
  /// 바로 다음 회차로 간다. 직접 라운드를 돌린 뒤 쉼으로 끝난
  /// 상태(`_restArmed`)에서 구동 중인 작업이 없으면 재판단을 시작한다.
  static bool _syncSuccessWake = false;

  /// processAll 이 쉼(`outage`·`login_required`·`partial`)으로 끝난 상태.
  /// 다음 동기화 성공 때 구동 중인 작업이 없으면 재판단을 시작한다.
  static bool _restArmed = false;

  /// 재판단 시작 때 같이 쓸 최근 확인 함수(킥 경로용).
  static bool Function()? _lastIsSyncing;
  static Future<bool> Function()? _lastRebuildPending;

  static Future<void> notifySyncSucceeded({
    required LocalCaptureJudge sharing,
  }) async {
    _syncSuccessWake = true;
    try {
      await LocalDbService.setMeta(
        wakeKey,
        '${DateTime.now().millisecondsSinceEpoch}',
      );
    } catch (_) {}
    await _runDeferredStartersFromExit();
    if (_running == null && _restArmed && _startAllowedNow) {
      _restArmed = false;
      var need = false;
      try {
        need = await needsRun();
      } catch (_) {}
      if (need) {
        unawaited(
          maybeStart(
                sharing: sharing,
                isSyncing: _lastIsSyncing,
                rebuildPending: _lastRebuildPending,
                ignoreBackoff: true,
              ) ??
              Future<void>.value(),
        );
      }
    }
  }

  /// 쉼: [delay] 가 끝나거나 동기화 성공 wake 때 'wake'·'timeout' 으로 깬다.
  /// 중지·DB 닫기·DB 교체면 'stop' 으로 멈춘다.
  static Future<String> _sleepRest(
    Duration delay,
    (String, String) startIdentity,
  ) async {
    final sleepStart = DateTime.now().millisecondsSinceEpoch;
    final deadline = DateTime.now().add(delay);
    while (DateTime.now().isBefore(deadline)) {
      if (_stopRequested || LocalDbService.closeRequested) return 'stop';
      try {
        if (await _identityChanged(startIdentity)) return 'stop';
      } catch (_) {}
      if (_syncSuccessWake) {
        _syncSuccessWake = false;
        return 'wake';
      }
      try {
        final raw = await LocalDbService.getMeta(wakeKey);
        final at = int.tryParse(raw ?? '');
        if (at != null && at > sleepStart) return 'wake';
      } catch (_) {}
      final step = restPollInterval;
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) break;
      await Future<void>.delayed(remaining < step ? remaining : step);
    }
    return 'timeout';
  }

  static String _restLogLabel(String rest) => switch (rest) {
    'login_required' => '로그인이 필요해서 쉬어요',
    'outage' => '일시 장애가 계속돼 쉬어요',
    _ => '보류된 건만 남아 쉬어요',
  };

  /// 모든 동기화 종료 경로(SyncEngine.start·drain 끝)에서 부른다. 영속 보류 요청이
  /// 남아 있으면 시작한다. 최적화가 실제로 처리 중이면 계속 보류한다(쉬는 동안은
  /// 보류를 풀어 동기화를 바로 실행한다 — starter 가 다시 defer 하므로 여기서 그냥
  /// 두는 것과 같지만 로그·메타를 다시 쓰지 않게 먼저 둔다).
  static Future<void> notifySyncFinished() async {
    if (_notifyingSyncFinished) return;
    if (blocksSync) return;
    _notifyingSyncFinished = true;
    try {
      await _runDeferredStartersFromExit();
    } finally {
      _notifyingSyncFinished = false;
    }
  }

  /// 마지막 최적화 오류를 영속한다(새 프로세스의 표시줄 복원용).
  static Future<void> persistLastError(String message) async {
    List<String> logs = const [];
    try {
      final job = DbOptimizeState.jobForStatus();
      final raw = job?['log'] as List? ?? const [];
      logs = [for (final line in raw) '$line'];
    } catch (_) {}
    try {
      await LocalDbService.setMeta(
        lastErrorKey,
        jsonEncode({
          'at': DateTime.now().toUtc().toIso8601String(),
          'message': message,
          'log': logs.length > 20 ? logs.sublist(logs.length - 20) : logs,
        }),
      );
    } catch (_) {}
  }

  static Future<void> clearLastError() async {
    try {
      await LocalDbService.deleteMeta(lastErrorKey);
    } catch (_) {}
  }

  /// DB 교체(백업 복원·서버 DB 가져오기) 완료 뒤 표시 재동기화 — 새 DB 기준.
  /// 메모리의 오류·로그를 지우고, 새 DB 가 done 이면 오류 없음, done 이 아니고
  /// 오류 기록([lastErrorKey])이 있으면 그것만 복원한다. 다른 DB 의 오류가
  /// 남지 않게. 새 DB 를 읽지 못하면 메모리를 유지한다.
  static Future<void> resyncDisplayAfterDatabaseReplaced() async {
    Map<String, dynamic>? meta;
    try {
      meta = await readMeta();
      // 오류 기록까지 읽혀야 새 DB 기준이 확정된다 — 하나라도 실패하면 유지.
      await LocalDbService.getMeta(lastErrorKey);
    } catch (_) {
      return;
    }
    DbOptimizeState.clearDisplay();
    try {
      final done =
          meta != null &&
          sameTarget(meta['target'], mobileParserVersion) &&
          meta['done'] == true;
      if (done) {
        // done DB 에 낡은 오류 기록이 남아 있으면 지운다 — 다음 시작 때
        // 복원되지 않게(완료 때 [clearLastError] 와 같은 정리).
        await clearLastError();
        return;
      }
      await restorePersistedError();
    } catch (_) {}
  }

  /// 영속된 마지막 최적화 오류를 메모리 상태로 복원한다. 복원했으면 true.
  /// 이미 error 상태거나 남긴 오류가 없으면 아무 것도 하지 않고 false.
  static Future<bool> restorePersistedError() async {
    try {
      if (DbOptimizeState.state == 'error') return false;
      final raw = await LocalDbService.getMeta(lastErrorKey);
      if (raw == null || raw.isEmpty) return false;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return false;
      final message = '${decoded['message'] ?? ''}';
      final logs = [
        for (final line in (decoded['log'] as List? ?? const [])) '$line',
      ];
      if (message.isEmpty && logs.isEmpty) return false;
      DbOptimizeState.restoreErrorSnapshot(message: message, logs: logs);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 작업 예외(error) 뒤: 동기화 보류를 풀어 대기 요청을 실행한다.
  /// 최적화는 다음 기회에 다시 시도한다(메타는 done=false 그대로).
  static Future<void> _afterError() async {
    await _runDeferredStartersFromExit();
  }

  // ── 시작/종료 ──────────────────────────────────────────────────────────────

  /// 스키마 업그레이드 뒤 Standalone 앱 실행 때 한 번. 할 일 없으면 null.
  /// Client 모드는 부르지 않는다(서버가 한다).
  /// 보류 재시도 시각(`next_retry_at`) 전이면 시작하지 않고 그 시각에 다시 판단한다 —
  /// 동기화 성공 뒤(`notifySyncSucceeded`)는 [ignoreBackoff] 로 바로 시작한다.
  static Future<void>? maybeStart({
    required LocalCaptureJudge sharing,
    bool Function()? isSyncing,
    Future<bool> Function()? rebuildPending,
    Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
    Function(String id)?
    fetchFn,
    bool wait = false,
    bool ignoreBackoff = false,
  }) {
    if (_running != null) return _running;
    _stopRequested = false;
    return _maybeStartAsync(
      sharing: sharing,
      isSyncing: isSyncing,
      rebuildPending: rebuildPending,
      fetchFn: fetchFn,
      wait: wait,
      ignoreBackoff: ignoreBackoff,
    );
  }

  /// 보류가 남았고 저장된 다음 재시도 시각이 아직이면 그 시각, 아니면 null
  /// (다른 세대 메타는 보지 않는다).
  static DateTime? pendingRetryAt(Map<String, dynamic>? meta, {DateTime? now}) {
    if (meta == null || meta['done'] == true) return null;
    if (!sameTarget(meta['target'], mobileParserVersion)) return null;
    final holds = meta['holds'] ?? meta['pending'];
    if (holds is! List || holds.isEmpty) return null;
    final due = parseNextRetryAt(meta['next_retry_at']);
    if (due == null) return null;
    final checkedAt = now ?? nowForTest?.call() ?? DateTime.now();
    return due.isAfter(checkedAt.toUtc()) ? due : null;
  }

  static Timer? _retryTimer;

  /// 앱 모드가 최적화를 허용하는지(Standalone·데모 아님). 재시도 타이머·동기화 성공
  /// 재판단처럼 화면 밖에서 시작하는 경로가 확인한다 — Client 전환 뒤 로컬 최적화가
  /// 다시 돌지 않게. ReportProvider 가 등록한다. null 이면 허용.
  static bool Function()? startAllowed;

  static bool get _startAllowedNow {
    try {
      return startAllowed?.call() ?? true;
    } catch (_) {
      return false;
    }
  }

  /// 예약한 재시도와 쉼 재판단을 버린다(모드 전환 — Client·초기화).
  static void cancelScheduledRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _restArmed = false;
  }

  /// 재시도 시각에 한 번 다시 판단하는 타이머(하나만 유지). 앱이 그때까지 살아 있을 때만
  /// 돈다 — 종료됐다면 다음 실행·동기화 성공이 다시 판단한다.
  static void _scheduleRetry(
    DateTime due, {
    required LocalCaptureJudge sharing,
    bool Function()? isSyncing,
    Future<bool> Function()? rebuildPending,
    Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
    Function(String id)?
    fetchFn,
  }) {
    _retryTimer?.cancel();
    final delay =
        due.difference((nowForTest?.call() ?? DateTime.now()).toUtc()) +
        const Duration(milliseconds: 500);
    void fire() {
      if (_stopRequested || !_startAllowedNow) return;
      // 다른 판단(보류 배출 등)이 아직 돌면 끝난 뒤 다시 본다 — 돌려받은 future 에
      // 묻혀 재시도가 사라지지 않게.
      final busy = _running;
      if (busy != null) {
        busy.whenComplete(fire).ignore();
        return;
      }
      unawaited(
        maybeStart(
              sharing: sharing,
              isSyncing: isSyncing,
              rebuildPending: rebuildPending,
              fetchFn: fetchFn,
            ) ??
            Future<void>.value(),
      );
    }

    final createTimer = timerFactoryForTest ?? Timer.new;
    _retryTimer = createTimer(delay.isNegative ? Duration.zero : delay, () {
      _retryTimer = null;
      fire();
    });
  }

  static Future<void>? _maybeStartAsync({
    required LocalCaptureJudge sharing,
    bool Function()? isSyncing,
    Future<bool> Function()? rebuildPending,
    Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
    Function(String id)?
    fetchFn,
    bool wait = false,
    bool ignoreBackoff = false,
  }) {
    final future = () async {
      final bool need;
      try {
        need = await needsRun();
      } catch (_) {
        // DB 를 열지 못하는 환경에서는 조용히 건너뛴다(다음 실행에 다시 시도).
        // 게이트 통과 흐름을 깨지 않는다.
        return;
      }
      // DB 교체 뒤 표시 재동기화(새 DB 기준). needsRun 이 DB 를 방금
      // 읽었으므로 여기서 읽는다: 교체 훅에서 닫힌 DB 를 바로 열면 되돌리기
      // 위젯 시험이 끝나지 않는 것을 확인했다. done 이면 오류 없음, 오류
      // 기록이 있으면 그것만 복원한다(다른 DB 의 오류가 남지 않게).
      try {
        await resyncDisplayAfterDatabaseReplaced();
      } catch (_) {}
      if (_stopRequested) return;
      if (!need) {
        _restArmed = false;
        // 최적화는 done 이어도 미뤄 둔 보류 요청이 있으면 기동 경로에서 시작한다
        // (done=true 기록 직후 끝났어도 유실 없음).
        await _runDeferredStartersFromExit();
        return;
      }
      _lastIsSyncing = isSyncing;
      _lastRebuildPending = rebuildPending;
      // 저장된 다음 재시도 시각 전이면 바로 돌리지 않는다 — 재실행·DB 가져오기로 백오프를
      // 우회하지 않게. 동기화 성공 wake 는 _restArmed 로 바로 깨운다.
      if (!ignoreBackoff) {
        DateTime? due;
        try {
          due = pendingRetryAt(await readMeta());
        } catch (_) {}
        if (_stopRequested) return;
        if (due != null) {
          _restArmed = true;
          _scheduleRetry(
            due,
            sharing: sharing,
            isSyncing: isSyncing,
            rebuildPending: rebuildPending,
            fetchFn: fetchFn,
          );
          // 보류 요청 배출은 기다리지 않는다 — 배출한 동기화의 성공 wake 가 바로
          // 재판단할 수 있게(_running 이 그동안 남아 있으면 wake 가 사라진다).
          unawaited(_runDeferredStartersFromExit());
          return;
        }
      }
      _retryTimer?.cancel();
      _retryTimer = null;
      // 준비(needsRun 등)를 기다리는 사이 Client 전환됐으면 시작하지 않는다.
      if (_stopRequested || !_startAllowedNow) return;
      _restArmed = false;
      // 시작 때 DB 정체를 잡는다(쉼 중 교체 감지용).
      final driverIdentity = await _captureIdentity();
      try {
        var restRounds = 0;
        while (true) {
          // 회차마다 모드를 다시 본다 — 시작 준비·쉼 사이 Client 전환이면 로컬 최적화를 돌리지 않는다.
          if (_stopRequested || !_startAllowedNow) {
            DbOptimizeState.update(state: 'idle', stage: '', message: '');
            break;
          }
          OptimizeRunResult result;
          try {
            result = await LocalDbService.runBackgroundWork(() async {
              // 파일 작업 잠금을 기다린 뒤에도 모드를 다시 본다 — 그사이 Client 로 바뀌었으면
              // 로컬 최적화를 시작하지 않고 끝낸다.
              if (_stopRequested || !_startAllowedNow) {
                DbOptimizeState.update(state: 'idle', stage: '', message: '');
                return const OptimizeRunResult(
                  total: 0,
                  done: 0,
                  finished: false,
                  stats: <String, dynamic>{},
                );
              }
              return processAll(
                sharing: sharing,
                fetchFn: fetchFn,
                isSyncing: isSyncing,
                rebuildPending: rebuildPending,
              );
            });
          } catch (e) {
            if (isOfficialIosFailure(e)) SyncEngine.emitOfficialFailure(e);
            // 로그를 먼저 남기고 상태를 바꾼다 — 표시줄이 error 스냅샷에 로그를 함께 싣게.
            // 화면·영속 글은 쉬운 말로, 원 종류는 진단으로만 남긴다.
            final stopped = isOfficialIosFailure(e)
          ? officialFailureMessage(e, fallback: '')
          : '오류로 멈췄어요. 다음에 다시 시도해요.';
            DbOptimizeState.appendLog(stopped);
            _emitReparseDiag('failed', e);
            DbOptimizeState.update(
              state: 'error',
              stage: 'error',
              message: stopped,
            );
            // 새 프로세스에서도 표시줄에 보이도록 마지막 오류를 영속한다.
            await persistLastError(stopped);
            // 작업 예외(error) 뒤 동기화 보류를 풀어 대기 요청을 실행한다.
            // 최적화는 다음 기회에 다시 시도한다. 표시줄은 error 를 '작업 완료'가 아닌 '오류'로 보인다.
            try {
              await _afterError();
            } catch (_) {}
            break;
          }
          // 완료·외부 중지는 processAll 이 상태·메타를 정리했다.
          if (result.finished || result.rest == null) break;
          // 쉼: 지수 백오프 뒤 다음 회차로 가고, 동기화 성공 wake 면 바로 간다.
          restRounds++;
          var backoff = restBackoff(result.rest!, restRounds);
          if (result.rest == 'partial') {
            // partial 은 메타에 남긴 회차 기준 재시도 시각을 따른다(재실행·교환 뒤에도 같은 값).
            try {
              final due = parseNextRetryAt(
                (await readMeta())?['next_retry_at'],
              );
              if (due != null) {
                final left = due.difference(DateTime.now().toUtc());
                backoff = left.isNegative ? Duration.zero : left;
              }
            } catch (_) {}
          }
          final backoffText = backoff.inSeconds >= 60
              ? '${backoff.inMinutes}분'
              : '${backoff.inSeconds}초';
          DbOptimizeState.appendLog(
            '${_restLogLabel(result.rest!)} — $backoffText 뒤 다시 시도해요'
            '(동기화가 성공하면 바로)',
          );
          final reason = await _sleepRest(backoff, driverIdentity);
          if (reason == 'stop') {
            DbOptimizeState.appendLog('중단됐어요. 다음 실행 때 이어서 해요.');
            DbOptimizeState.update(state: 'idle', stage: '', message: '중단됐어요');
            break;
          }
        }
      } finally {
        _running = null;
      }
    }();
    _running = future;
    // 일찍 끝나는 경로(할 일 없음·재시도 시각 전)도 기다린 호출에서 _running 을 비운다 —
    // 남으면 다음 maybeStart 가 끝난 future 를 돌려받아 시작하지 못한다.
    // 오류는 기다린 호출자가 받는다 — 이 정리용 사슬에서는 삼켜 미처리 오류로 만들지 않는다.
    future.whenComplete(() {
      if (identical(_running, future)) _running = null;
    }).ignore();
    return future;
  }

  /// 다음 신고 경계에서 멈춘다. 다시 시작할 호출자는 이전 실행 종료를 기다릴 수 있다.
  static Future<void>? requestStop() {
    _stopRequested = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    return _running;
  }
}

/// 보류 시작점(수동 동기화·대기 목록 확인)을 시작하지 못했다. [failed]는 실패한 시작점
/// (`manual`·`drain`), [cause]는 첫 원래 오류. 보류 요청은 남아 있다.
class DeferredStartFailed implements Exception {
  DeferredStartFailed(this.failed, this.cause);
  final List<String> failed;
  final Object cause;

  @override
  String toString() => 'DeferredStartFailed(${failed.join(',')})';
}
