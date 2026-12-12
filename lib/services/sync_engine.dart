import 'official_ios_failure.dart';
import 'official_ios_transport.dart' show OfficialIosTransportException;
import 'network_request_exception.dart';
import '../community/sharing/sharing_assembly.dart'
    show CaptureDatasetMoveResult, SharingScope, moveLocalCaptureDataset;
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/capture/local_capture_draft.dart';
import '../community/sharing/sharing_status.dart';
import 'safepeople_adapter.dart';
import 'server_error_message.dart';
import 'official_api_error.dart';
import 'work_log.dart';
import '../community/capture/raw_capture_source.dart' show rawSnapshotIfReady;
import '../models/rating_lookup.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../community/capture/capture_retry_store.dart';
import '../community/capture/community_capture.dart';
import '../community/upload_hooks.dart';
import '../community/capture/list_refetch.dart';
import '../community/capture/rebuild_helpers.dart';
import '../community/capture/report_adapter.dart';
import '../community/community_store.dart';
import '../community/rebuild/personal_rebuild_state.dart';
import '../community/gate/gate_state.dart' show datasetKeyForOfficialId;
import '../community/rebuild/community_rebuild.dart';
import '../models/report.dart';
import 'app_prefs_keys.dart';
import 'auto_rating_service.dart';
import 'db_optimize.dart';
import 'db_optimize_state.dart';
import 'performance_trace.dart';
import 'community_auth_config.dart';
import 'duplicate_projection_service.dart';
import 'local_db_service.dart';
import 'maintenance_service.dart';
import 'raw_detail.dart';
import 'pending_changes_store.dart';
import 'standalone_api_service.dart';
import 'review_prompt_service.dart';
import 'standalone_auth_service.dart';
import 'standalone_parser.dart';
import 'sync_inventory.dart';
import 'sync_run_stage.dart';
import 'sync_operation_admission.dart';

/// 동기화 이벤트 타입
enum SyncEventType { log, progress, done, error }

/// A foreground sync whose admission needs the sharing store must wait for F6.
enum SyncSharingStartupBlock {
  waiting(
    PersonalOnlyReason.sharingStartupWaiting,
    '공유 준비를 확인하는 중이라 동기화를 잠시 미뤘어요. 확인이 끝나면 다시 눌러 주세요.',
  ),
  retryOnResume(
    PersonalOnlyReason.sharingStartupUnavailable,
    '공유 준비를 마치지 못해 동기화를 시작하지 못했어요. 다른 앱으로 갔다가 이 앱으로 돌아오면 공유 준비를 다시 확인해요. 그 뒤에 다시 눌러 주세요.',
  ),
  unavailable(
    PersonalOnlyReason.sharingStartupUnavailable,
    "공유 준비를 마치지 못해 동기화를 시작할 수 없어요. 설정의 '버그 제보하기'로 알려 주세요.",
  );

  const SyncSharingStartupBlock(this.captureReason, this.message);
  final PersonalOnlyReason captureReason;
  final String message;
}

/// 신고 변경 종류 — pending_crawl_changes / 알림 / 카드 시트 공통 식별자.
/// 모든 곳에서 magic string 대신 이 상수 참조 (오타 방지 + 일관성).
class ChangeType {
  /// 신규 신고 (DB 에 없던 ID)
  static const newReport = '신규';

  /// 처리상태 변경 (DB 에 있던 ID + 처리상태가 바뀜)
  static const statusChanged = '처리변경';

  /// 구버전 단건 조회의 완료 피드백. 기존 이력·payload 표시 호환용으로 유지한다.
  /// 현재 단건 동기화는 실제 저장 변경만 statusChanged/contentChanged 로 알린다.
  static const individualConfirm = '개별확인';

  /// 처리상태는 그대로이고 다른 내용(과태료·답변·보완 등)이 바뀜 — 서버 crawl_changes 의 '변경' 과 같은 값.
  static const contentChanged = '변경';
}

class SyncEvent {
  final SyncEventType type;
  final String message;
  final int current;
  final int total;
  final Object? officialFailure;
  SyncEvent({
    required this.type,
    this.message = '',
    this.officialFailure,
    this.current = 0,
    this.total = 0,
  });
}

/// 수집에 진입하지 못한 요청의 사용자 안내. 내부 오류 코드는 화면에 넘기지 않는다.
class SyncStartNotice {
  const SyncStartNotice(this.message, {this.refreshAccount = false});

  final String message;
  final bool refreshAccount;

  static const account = SyncStartNotice(
    '카카오 로그인과 공유 동의를 다시 확인해야 해요. '
    '계정 확인 화면이 나오면 안내에 따라 확인한 뒤 동기화를 다시 눌러 주세요. '
    '화면이 나오지 않으면 인터넷 연결을 확인한 뒤 다시 눌러 주세요.',
    refreshAccount: true,
  );
  static const unexpected = SyncStartNotice(
    '동기화를 시작하지 못했어요. 잠시 뒤 다시 눌러 주세요. '
    '계속 안 되면 설정의 도움·문의로 알려 주세요.',
  );
}

/// 동기화가 멈춘 이유의 종류. 예외의 **타입**으로만 정한다(글자 메시지를 읽지 않는다).
enum SyncFailureKind {
  /// 연결 실패·시간 초과·TLS.
  network,

  /// 공식 로그인 만료·거부(재로그인 필요).
  authentication,
}

/// 실패 예외 → 종류. 종류를 가리킬 타입이 아니면 null(원인 미확정).
SyncFailureKind? classifySyncFailure(Object error) {
  if (error is TokenExpiredException ||
      error is LoginRejectedException ||
      (error is OfficialApiException && error.requiresImmediateLogin)) {
    return SyncFailureKind.authentication;
  }
  if (error is NetworkRequestException ||
      error is OfficialNetworkException ||
      error is SocketException ||
      error is TimeoutException ||
      error is TlsException ||
      (error is OfficialIosTransportException &&
          const {'network', 'timeout', 'tls'}.contains(error.code))) {
    return SyncFailureKind.network;
  }
  return null;
}

/// 한 번의 동기화 실행 결과. T5 의 오케스트레이터가 rebuild 진행에 쓴다.
class SyncRunResult {
  const SyncRunResult({
    required this.done,
    required this.errors,
    this.started = false,
    this.orphans = 0,
    this.rebuildRunId,
    this.failed = false,
    this.errorMessage,
    this.officialFailure,
    this.listComplete = false,
    this.cancelled = false,
    this.busy = false,
    this.admissionReason,
    this.sharingStartupBlock,
    this.httpStatuses = const {},
    this.failureKind,
  });

  final int done;
  final int errors;

  /// 실제 수집(_run)에 진입했는가. 거절은 기본 false라 새 조기 반환도 안내에서 빠지지 않는다.
  final bool started;

  /// 시작 거절의 의미와 안내를 한 곳에서 정한다. 실행 후 결과는 기존 이벤트가 알린다.
  Future<SyncStartNotice?> startNotice() async {
    if (started) return null;
    if (sharingStartupBlock case final block?) {
      return SyncStartNotice(block.message);
    }
    if (admissionReason == SyncAdmissionReason.ownershipBlocked) {
      return const SyncStartNotice(SyncAdmissionDenied.ownershipMessage);
    }
    if (admissionReason == SyncAdmissionReason.communityBlocked ||
        errorMessage == 'local_account_unverified') {
      return SyncStartNotice.account;
    }
    if (errorMessage?.startsWith('community_store_unavailable') == true) {
      return const SyncStartNotice(
        '휴대폰 저장소를 확인하지 못해 동기화를 시작하지 못했어요. '
        '휴대폰의 여유 공간을 확인한 뒤 다시 눌러 주세요.',
      );
    }
    if (errorMessage == 'db_optimize_running') {
      return const SyncStartNotice('저장된 신고를 정리하고 있어요. 정리가 끝나면 동기화를 자동으로 시작해요.');
    }
    if (busy) {
      return SyncStartNotice(
        SyncOperationAdmission.busyMessage(
          await SyncOperationAdmission.busyRemaining(
            openStore: SyncEngine.openCommunityStoreForTest,
          ),
        ),
      );
    }
    if (errorMessage == SyncEngine.rebuildBlockedMessage) {
      return const SyncStartNotice(SyncEngine.rebuildBlockedMessage);
    }
    if (cancelled) {
      return const SyncStartNotice(
        '중지 요청으로 동기화를 시작하지 않았어요. 다시 하려면 동기화를 눌러 주세요.',
      );
    }
    return SyncStartNotice.unexpected;
  }

  /// rebuild 모드에서 목록에 없어 삭제하지 않고 남긴 행 수.
  final int orphans;
  final String? rebuildRunId;
  final SyncSharingStartupBlock? sharingStartupBlock;
  final bool failed;
  final bool listComplete;
  final bool cancelled;
  final bool busy;
  final SyncAdmissionReason? admissionReason;
  final String? errorMessage;
  final Object? officialFailure;

  /// 표시용 실제 응답 코드. 동기화 판정에는 사용하지 않는다.
  final Set<int> httpStatuses;

  /// 실패한 요청의 예외 타입이 가리킨 이유. 로그인 만료가 하나라도 있으면
  /// authentication, 아니면 network. 타입이 가리키지 못하면 null.
  final SyncFailureKind? failureKind;
}

SyncFailureKind? _failureKindOf(Set<SyncFailureKind> kinds) =>
    kinds.contains(SyncFailureKind.authentication)
    ? SyncFailureKind.authentication
    : kinds.contains(SyncFailureKind.network)
    ? SyncFailureKind.network
    : null;

/// 동기화 엔진
/// 안전신문고 목록 API → 상세 API → 파싱 → 로컬 DB 저장
class SyncEngine {
  static bool _running = false;
  static final ValueNotifier<bool> _runningNotifier = ValueNotifier(false);
  static final ValueNotifier<int> _runStateChanges = ValueNotifier(0);
  static void _refreshRunningNotifier() {
    _runningNotifier.value = _running || _fgsRefCount > 0;
    _runStateChanges.value++;
  }

  static ValueListenable<bool> get runningListenable => _runningNotifier;

  /// [isRunning]·FGS 보유가 바뀔 때마다 울린다. [runningListenable] 은 합친 값이 같으면 울리지 않아
  /// (예: 별점 주기가 FGS 를 잡은 채 동기화가 시작·종료) 수집 여부만 따로 보려면 이것을 듣는다.
  static Listenable get runStateChanges => _runStateChanges;

  /// 끝날 때까지 true — [stop] 은 멈춤을 요청할 뿐이라 루프가 실제로 빠져나가야 false 가 된다.
  static bool get isRunning => _running;

  /// 시험용: 실제 수집 없이 실행 상태와 [runningListenable] 알림을 바꾼다.
  @visibleForTesting
  static void setRunningForTest(bool running) {
    _running = running;
    _refreshRunningNotifier();
  }

  static bool _stopRequested = false;
  static final _collectionStopKey = Object();

  /// 사용자 중지 또는 DB 연결 닫기 요청(백업·복원·로그아웃).
  static bool get _stopping =>
      _stopRequested ||
      LocalDbService.closeRequested ||
      SyncOperationAdmission.cancelled ||
      ((Zone.current[_collectionStopKey] as bool Function()?)?.call() ?? false);
  static bool get stopRequested => _stopping;
  static void beginOperation() {
    if (!_running && _fgsRefCount == 0) _stopRequested = false;
  }

  static final _controller = StreamController<SyncEvent>.broadcast();
  static Stream<SyncEvent> get events => _controller.stream;

  /// 마지막 sync 에서 발생한 신규/처리변경 신고 목록.
  /// 형식: {change_type, 신고번호, 신고명, 처리상태, 처리기관, 범칙금_과태료, ID, ...}
  /// fullSync 시에는 비움 (전체 재동기화는 변경 알림 의미 없음).
  static List<Map<String, dynamic>> _lastChanges = [];
  static List<Map<String, dynamic>> get lastChanges =>
      List.unmodifiable(_lastChanges);

  /// emitChanges 호출 시마다 신호 — ReportProvider 가 구독해서 카드 시트 트리거.
  static final _changesEmittedController = StreamController<void>.broadcast();
  static Stream<void> get changesEmitted => _changesEmittedController.stream;

  static const _methodChannel = MethodChannel(
    'com.fentanest.mysafetyreport/permissions',
  );

  /// FGS ref counting — SyncEngine.start 와 drainIfPending 가 중첩 호출될 때
  /// (drain → SyncEngine.start) 한 번만 startSyncFgs / stopSyncFgs 호출되도록 관리.
  static int _fgsRefCount = 0;
  static String? _fgsOwner;
  static Future<void>? _fgsStartFuture;
  static final fgsActive = ValueNotifier<bool>(false);

  static void onNativeFgsStopped(String? owner) {
    if (owner == null || owner != _fgsOwner) return;
    // Consume the signal once (onTimeout can be followed by onDestroy).
    _fgsOwner = null;
    fgsActive.value = false;
    _stopRequested = true;
    _log('앱이 백그라운드에서 계속 실행되지 못해 동기화를 멈췄어요. 대기 중인 신고는 그대로 남아 있어요.');
  }

  /// 동기화 작업 시작 시 호출 — 첫 호출 시 Foreground Service 가동 → 프로세스 보호.
  static Future<void> acquireFgs(String message) async {
    _fgsRefCount++;
    _refreshRunningNotifier();
    if (_fgsRefCount == 1) {
      final owner = newUuidV4();
      _fgsOwner = owner;
      final start = _startFgs(owner, message);
      _fgsStartFuture = start;
      try {
        await start;
      } finally {
        if (identical(_fgsStartFuture, start)) _fgsStartFuture = null;
      }
      return;
    }
    // A nested caller must not run before the first start has answered.
    final pending = _fgsStartFuture;
    if (pending != null) await pending;
  }

  static Future<void> _startFgs(String owner, String message) async {
    try {
      final started = await _methodChannel
          .invokeMethod<bool>('startSyncFgs', {
            'message': message,
            'owner': owner,
          })
          .timeout(const Duration(seconds: 6));
      if (_fgsOwner != owner) return;
      if (started != true) {
        // No service was started, so releaseFgs must not stop this owner.
        _fgsOwner = null;
        fgsActive.value = false;
        if (Platform.isAndroid) {
          _log('백그라운드 실행을 시작하지 못해 동기화를 시작하지 않았어요.');
          _stopRequested = true;
        }
        return;
      }
      fgsActive.value = true;
    } catch (_) {
      if (_fgsOwner != owner) return;
      _fgsOwner = null;
      fgsActive.value = false;
      if (Platform.isAndroid) {
        _log('백그라운드 실행을 시작하지 못해 동기화를 시작하지 않았어요.');
        _stopRequested = true;
      }
    }
  }

  /// 진행 중인 동기화 보호 알림(FGS)의 제목·문구·진행률을 바꾼다(신고 내역 다시 불러오기 진행 표시).
  /// 이 앱이 연 FGS 가 없으면 아무것도 하지 않는다. 알림을 새로 띄우거나 서비스를 시작하지 않는다.
  static Future<void> updateFgsNotification({
    required String title,
    required String message,
    int? current,
    int? total,
  }) async {
    final owner = _fgsOwner;
    if (owner == null || _fgsRefCount == 0 || !fgsActive.value) return;
    try {
      await _methodChannel.invokeMethod('updateSyncFgs', {
        'owner': owner,
        'title': title,
        'message': message,
        'current': ?current,
        'total': ?total,
      });
    } catch (_) {}
  }

  /// 동기화 작업 종료 시 호출 — 마지막 호출 시 FGS 정지.
  static Future<void> releaseFgs() async {
    if (_fgsRefCount == 0) return;
    _fgsRefCount--;
    if (_fgsRefCount == 0) {
      final owner = _fgsOwner;
      // Invalidate before notifying listeners or crossing the platform channel:
      // requested onDestroy (including a delayed callback) is not a failure.
      _fgsOwner = null;
      fgsActive.value = false;
      _refreshRunningNotifier();
      if (owner == null) return;
      try {
        await _methodChannel.invokeMethod('stopSyncFgs', {'owner': owner});
      } catch (_) {}
    } else {
      _refreshRunningNotifier();
    }
  }

  static void _emit(SyncEvent e) {
    SyncOperationAdmission.reportProgress();
    if (!_controller.isClosed) _controller.add(e);
  }

  static void _log(String msg) =>
      _emit(SyncEvent(type: SyncEventType.log, message: msg));

  /// 외부에서 sync 로그 emit (StandaloneAutoSyncService 개별 fetch 등).
  /// CrawlScreen 이 SyncEngine.events 를 구독하므로 동일 채널로 표시됨.
  static void emitLog(String msg) => _log(msg);

  /// 로컬 로그의 안내와 오류 종류를 함께 보존한다. 서버 payload에는 싣지 않는다.
  static void emitOfficialFailure(Object error) => _emit(
    SyncEvent(
      type: SyncEventType.log,
      message: officialFailureMessage(error, fallback: ''),
      officialFailure: error,
    ),
  );

  static DateTime? _workerDeadline;

  /// 공식 사이트 429 기다림을 동기화 중지·로그에 잇는다(목록·상세·큐 처리 공통).
  static void wireOfficialApiHooks() {
    StandaloneApiService.abortWait = () =>
        _stopping ||
        (_workerDeadline != null && DateTime.now().isAfter(_workerDeadline!));
    StandaloneApiService.rateLimitNotice = _log;
  }

  /// 외부에서 sync 종료 신호 emit. CrawlScreen 이 받으면 _setRunning(false) 실행.
  /// drainIfPending 처럼 SyncEngine.start() 를 직접 호출하지 않는 흐름에서 사용.
  static void emitDone(String msg) {
    _emit(SyncEvent(type: SyncEventType.done, message: msg));
  }

  /// 테스트·T5 주입점. null 이면 실제 community.db·앱 폴더를 쓴다.
  static Future<CommunityStore> Function()? openCommunityStoreForTest;
  static File? retryFileForTest;
  @visibleForTesting
  static String? projectNamespaceForTest;
  @visibleForTesting
  static Future<PhotoBackfillResult> Function()? backfillForTest;

  /// 목록 동기화와 대기 목록 확인이 같은 촬영 시각 보충 경계를 사용한다.
  static Future<PhotoBackfillResult> backfillMissingPhotos() =>
      (backfillForTest ??
      () => MaintenanceService.backfillMissing(
        share: PhotoShareGate.of(SharingScope.service),
      ))();

  /// 중앙 manifest 신선도 확보 (T5 가 refreshServerCompleted 로 연결).
  /// null 이면 scope 검사를 건너뛴다(연결 전 — REQUESTS.md).
  static Future<bool> Function()? ensureManifestFresh;

  /// 초기화 크롤링이 필요하거나 진행 중이면 true — 그때는 일반(증분·전체) 동기화를 시작하지 않는다
  /// (PC community_gate.crawl_block 의 409 COMMUNITY_REBUILD_REQUIRED 와 같음). main 이 standalone 판정으로 설치한다.
  /// 확인이 실패하면 막는다(fail-closed). 초기화 run 자신(rebuildRunId)은 막지 않는다.
  static Future<bool> Function()? rebuildBlocks;
  static Future<bool> Function()? localAccessAllowed;
  static SyncSharingStartupBlock? Function()? readSharingStartupBlock;
  static SyncSharingStartupBlock? get sharingStartupBlock =>
      readSharingStartupBlock?.call();

  /// 정해진 승인 문구(글자 그대로). 앱이 그 신고의 응답을 읽지 못한 실패의 신고별 로그.
  static const unreadableDetailMessage =
      "앱이 이 신고의 내용을 읽지 못했어요. 설정의 '버그 제보하기'로 알려 주세요.";

  static const rebuildBlockedMessage =
      '신고 내역 다시 불러오기가 아직 끝나지 않아 동기화를 시작하지 않았어요. '
      '대시보드의 다시 불러오기 카드에서 진행 상황을 확인해 주세요.';

  /// [listYears] 를 주면 그 연도 목록만 받아 증분한다(큐의 신고가 DB 에 없을 때). 목록 전체를 본 것이 아니므로
  /// 마지막 동기화 시각은 남기지 않는다. 증분은 목록에 없는 기존 신고를 지우지 않으므로 다른 연도 신고는 그대로다.
  static Future<SyncRunResult> start({
    bool fullSync = false,
    bool preserveDataset = false,
    bool readAllFinished = false,
    Set<String> listTargets = const {},
    String? catchupKey,
    bool backgroundWorker = false,
    String? rebuildRunId,
    Set<int>? listYears,
    required LocalCaptureJudge sharing,
    Future<bool> Function()? continueCollection,
    Future<void> Function(String sourceId, SavedDetail detail)? collectionSaved,
    bool Function()? stopCollection,
    bool runAutoRating = false,
    bool isStandaloneDemo = false,
  }) => WorkLog.track(
    WorkCategory.sync,
    WorkStage.prepareRaw,
    () => _startWithoutWorkLog(
      fullSync: fullSync,
      preserveDataset: preserveDataset,
      readAllFinished: readAllFinished,
      listTargets: listTargets,
      catchupKey: catchupKey,
      backgroundWorker: backgroundWorker,
      rebuildRunId: rebuildRunId,
      listYears: listYears,
      sharing: sharing,
      continueCollection: continueCollection,
      collectionSaved: collectionSaved,
      stopCollection: stopCollection,
      runAutoRating: runAutoRating,
      isStandaloneDemo: isStandaloneDemo,
    ),
    personalProducer: true,
    result: (r) => r.cancelled
        ? WorkResult.interrupted
        : r.busy
        ? WorkResult.deferred
        : r.failed
        ? WorkResult.failed
        : WorkResult.completed,
    counts: (r) => WorkCounts(
      attempted: r.done + r.errors,
      succeeded: r.done,
      failed: r.errors,
    ),
  );

  static Future<SyncRunResult> _startWithoutWorkLog({
    bool fullSync = false,
    bool preserveDataset = false,
    bool readAllFinished = false,
    Set<String> listTargets = const {},
    String? catchupKey,
    bool backgroundWorker = false,
    String? rebuildRunId,
    Set<int>? listYears,
    required LocalCaptureJudge sharing,
    Future<bool> Function()? continueCollection,
    Future<void> Function(String sourceId, SavedDetail detail)? collectionSaved,
    bool Function()? stopCollection,
    bool runAutoRating = false,
    bool isStandaloneDemo = false,
  }) async {
    final startupBlock = sharingStartupBlock;
    if (startupBlock != null) {
      return SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        errorMessage: startupBlock.message,
        sharingStartupBlock: startupBlock,
      );
    }
    // DB 최적화가 실제로 신고를 처리하는 동안만 수동 동기화를 하나로 합쳐 영속한다(명세 7-3).
    // 쉬는 동안(login_required·outage·partial·대기)에는 바로 실행한다.
    // 초기화 run 은 막지 않는다(초기화 우선). 소유권을 잡기 전에 판단해 큐를 막지 않는다.
    // 실제로 시작될 때까지 sync_meta 에 남기므로(시작 성공 뒤에 지움) 앱 종료 뒤에도 남는다.
    if (rebuildRunId == null && DbOptimize.blocksSync) {
      _log(DbOptimizeState.deferLogLine);
      if (collectionSaved != null) {
        return const SyncRunResult(
          done: 0,
          errors: 0,
          failed: true,
          busy: true,
          errorMessage: 'db_optimize_running',
        );
      }
      DbOptimize.manualStarter = () =>
          SyncEngine.runDeferredManual(sharing: sharing);
      await DbOptimize.deferManualSync(
        fullSync: fullSync,
        preserveDataset: preserveDataset,
        readAllFinished: readAllFinished,
        catchupKey: catchupKey,
        backgroundWorker: backgroundWorker,
      );
      return const SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        busy: true,
        errorMessage: 'db_optimize_running',
      );
    }
    late SyncRunResult result;
    try {
      result = await SyncOperationAdmission.runPersonal(
        () => withCollectionUploadPump(
          () => _startOwned(
            fullSync: fullSync,
            preserveDataset: preserveDataset,
            readAllFinished: readAllFinished,
            listTargets: listTargets,
            catchupKey: catchupKey,
            backgroundWorker: backgroundWorker,
            rebuildRunId: rebuildRunId,
            listYears: fullSync || rebuildRunId != null ? null : listYears,
            sharing: sharing,
            continueCollection: continueCollection,
            collectionSaved: collectionSaved,
            stopCollection: stopCollection,
            runAutoRating: runAutoRating,
            isStandaloneDemo: isStandaloneDemo,
          ),
          sharing: sharing,
        ),
        const SyncRunResult(
          done: 0,
          errors: 0,
          failed: true,
          busy: true,
          errorMessage: 'sync_busy',
        ),
        openStore: openCommunityStoreForTest,
      );
    } on SyncAdmissionDenied catch (e) {
      return SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        admissionReason: e.reason,
        errorMessage: e.toString(),
      );
    } catch (_) {
      result = SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        rebuildRunId: rebuildRunId,
        errorMessage:
            'community_store_unavailable: 휴대폰 저장소를 확인하지 못해 동기화를 시작하지 못했어요.',
      );
    }
    // 동기화 종료 경로(성공·실패·거절·취소 공통): 영속 보류 요청이 남아 있으면 시작한다.
    // 최적화가 실제로 처리 중이면 계속 보류한다. 성공으로 끝나면 쉬는 최적화를 깨워
    // 재판단한다(명세 7-1·7-3). 재시도 starter 가 다시 이 함수를 부르고
    // 그 종료 훅은 재진입 방지로 그냥 둔다(무한 재귀 없음).
    // The final HTTP drain belongs to the uploader, after personal admission.
    // Collection completion never joins its remote wait. A surrounding caller
    // (notification drain) still owning admission only receives a durable wake.
    if (rebuildRunId == null &&
        !result.busy &&
        await _hasSharingDraft(sharing)) {
      unawaited(finishCollectionUpload(isRebuild: false));
    }
    final succeeded = !result.failed && !result.busy && !result.cancelled;
    try {
      if (succeeded) {
        await DbOptimize.notifySyncSucceeded(sharing: sharing);
      } else {
        await DbOptimize.notifySyncFinished();
      }
    } catch (_) {}
    return result;
  }

  /// 최적화가 끝난·오류 난 뒤 보류한 수동 동기화를 정확히 한 번 시작한다(서버 _after_finish 와 같은 자리).
  /// 반환: 실제로 시작했으면 true. 소유권을 얻지 못해 시작하지 못했으면 false — 보류를 유지한다(유실 금지).
  /// 거절(게이트·초기화 대기)·취소도 시작하지 못한 것이므로 false — 보류를 유지한다.
  /// DbOptimize 가 true 일 때만 보류를 지운다.
  static Future<bool> runDeferredManual({
    required LocalCaptureJudge sharing,
  }) async {
    final params = await DbOptimize.peekManualSync();
    if (params == null) return true;
    final result = await SyncEngine.start(
      fullSync: params['fullSync'] == true,
      preserveDataset: params['preserveDataset'] == true,
      readAllFinished: params['readAllFinished'] == true,
      catchupKey: params['catchupKey']?.toString(),
      backgroundWorker: params['backgroundWorker'] != false,
      sharing: sharing,
    );
    // 소유권 경쟁으로 시작하지 못했으면(sync_busy) 보류를 유지하고 다음 기회에 다시.
    if (result.busy ||
        result.admissionReason != null ||
        result.sharingStartupBlock != null) {
      return false;
    }
    // 중지·소유권 상실로 시작하지 못했으면 보류를 유지한다.
    if (result.cancelled) return false;
    // 게이트·초기화 대기·저장소 확인 실패로 실행하지 못했으면 보류를 유지한다.
    final message = result.errorMessage ?? '';
    if (message == 'local_account_unverified' ||
        message == rebuildBlockedMessage ||
        message.startsWith('community_store_unavailable')) {
      return false;
    }
    return true;
  }

  static Future<bool> _hasSharingDraft(LocalCaptureJudge sharing) async {
    // 이유를 가진 개인 전용 실행에는 공유 초안이 없다(세션도 열지 않는다).
    if (sharing is PersonalOnlyCapture) return false;
    final session = await openCommunitySession();
    return (await LocalCaptureDraft.beforeFetch(
      sharing: sharing,
      store: session.store,
      projectNamespace: session.projectNamespace,
    )).hasKnownGrant;
  }

  static final _collectionUploadKey = Object();

  /// Used by normal and headless collectors inside THEIR real admission.
  /// Only FLOW can mint the permit. Keep it process-local and explicit; the
  /// pump removes only FLOW's private owner zone before starting HTTP.
  static Future<T> withCollectionUploadPump<T>(
    Future<T> Function() body, {
    required LocalCaptureJudge sharing,
  }) async {
    final participation = SyncOperationAdmission.issueSqlParticipation();
    RuntimeDiagnostics.participation(
      ParticipationStage.issued,
      permit: participation?.diagnosticSequence,
      granted: participation != null,
      refusal: participation == null
          ? SyncOperationAdmission.participationIssueRefusal()
          : null,
    );
    if (await _hasSharingDraft(sharing)) {
      await CommunityUploadHooks.prepareCollectionUploadPump?.call();
    }
    return runZoned(body, zoneValues: {_collectionUploadKey: participation});
  }

  static void _wakeCollectionUpload([String trigger = 'realtime']) =>
      CommunityUploadHooks.wakeCollectionUpload(
        trigger: trigger,
        participation:
            Zone.current[_collectionUploadKey] as SyncSqlParticipation?,
      );

  static Future<SyncRunResult> _startOwned({
    bool fullSync = false,
    bool preserveDataset = false,
    bool readAllFinished = false,
    Set<String> listTargets = const {},
    String? catchupKey,
    bool backgroundWorker = false,
    String? rebuildRunId,
    Set<int>? listYears,
    required LocalCaptureJudge sharing,
    Future<bool> Function()? continueCollection,
    Future<void> Function(String sourceId, SavedDetail detail)? collectionSaved,
    bool Function()? stopCollection,
    bool runAutoRating = false,
    bool isStandaloneDemo = false,
  }) async {
    if (localAccessAllowed != null && !await localAccessAllowed!()) {
      return const SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        errorMessage: 'local_account_unverified',
      );
    }
    if (_running) {
      return const SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        busy: true,
        errorMessage: 'sync_busy',
      );
    }
    // DB 최적화가 실제로 신고를 처리하는 동안만 수동 동기화를 하나로 합쳐 영속한다(명세 7-3, 서버와 같음).
    // 초기화 run 은 막지 않는다(초기화 우선 — 최적화가 끝나길 기다리는 쪽이다).
    // (소유권을 잡기 전 start() 에서 이미 판단했다. 여기서 한 번 더 막아 경합에 대비한다.)
    if (rebuildRunId == null && DbOptimize.blocksSync) {
      _log(DbOptimizeState.deferLogLine);
      if (collectionSaved != null) {
        return const SyncRunResult(
          done: 0,
          errors: 0,
          failed: true,
          busy: true,
          errorMessage: 'db_optimize_running',
        );
      }
      DbOptimize.manualStarter = () =>
          SyncEngine.runDeferredManual(sharing: sharing);
      await DbOptimize.deferManualSync(
        fullSync: fullSync,
        preserveDataset: preserveDataset,
        readAllFinished: readAllFinished,
        catchupKey: catchupKey,
        backgroundWorker: backgroundWorker,
      );
      return const SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        busy: true,
        errorMessage: 'db_optimize_running',
      );
    }
    beginOperation();
    _running = true;
    _refreshRunningNotifier();
    final blocks = rebuildBlocks;
    if (rebuildRunId == null && blocks != null) {
      bool blocked;
      try {
        blocked = await blocks();
      } catch (_) {
        blocked = true;
      }
      if (blocked) {
        _running = false;
        _refreshRunningNotifier();
        _log(rebuildBlockedMessage);
        _emit(
          SyncEvent(type: SyncEventType.error, message: rebuildBlockedMessage),
        );
        return const SyncRunResult(
          done: 0,
          errors: 0,
          failed: true,
          errorMessage: rebuildBlockedMessage,
        );
      }
    }
    if (_stopping) {
      _running = false;
      _refreshRunningNotifier();
      return const SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        cancelled: true,
      );
    }
    _lastChanges = [];
    if (!backgroundWorker) {
      await acquireFgs(
        rebuildRunId != null
            ? '신고 내역을 다시 불러오는 중...'
            : fullSync
            ? '전체 동기화 중...'
            : '새 신고와 변경된 신고를 확인하는 중...',
      );
    }
    final errorStatuses = <int>{};
    final failureKinds = <SyncFailureKind>{};
    try {
      final result = await LocalDbService.runBackgroundWork(
        () => runZoned(
          () => _run(
            fullSync: fullSync,
            preserveDataset: preserveDataset,
            readAllFinished: readAllFinished,
            listTargets: listTargets,
            catchupKey: catchupKey,
            backgroundWorker: backgroundWorker,
            rebuildRunId: rebuildRunId,
            listYears: listYears,
            sharing: sharing,
            continueCollection: continueCollection,
            collectionSaved: collectionSaved,
            stopCollection: stopCollection,
            runAutoRating: runAutoRating,
            isStandaloneDemo: isStandaloneDemo,
            errorStatuses: errorStatuses,
            failureKinds: failureKinds,
          ),
          zoneValues: {_collectionStopKey: stopCollection},
        ),
      );
      // 끝내지 못한 실행 뒤에는 다음 기본 동기화가 목록을 끝까지 읽게 한다.
      // 빠르게 멈춘 성공 실행(멈춤 기준)은 failed·cancelled 가 아니라 그대로 둔다.
      if (result.started && (result.cancelled || result.failed)) {
        await _clearFullListCompleted();
      }
      return result;
    } catch (e) {
      final status = errorHttpStatus(e);
      if (status != null) errorStatuses.add(status);
      final kind = classifySyncFailure(e);
      if (kind != null) failureKinds.add(kind);
      final message = httpStatusMessage(
        userErrorMessage(e, fallback: '동기화를 끝내지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
        null,
        statuses: errorStatuses,
      );
      ReviewPromptService.markSessionError();
      final officialFailure = isOfficialIosFailure(e) ? e : null;
      // 예외로 끝난 실행도 다음 기본 동기화가 목록을 끝까지 읽게 한다.
      // 여기서 지우지 못해도 원래 실패 결과는 그대로 알린다(다음 실행이 다시 시도한다).
      try {
        await _clearFullListCompleted();
      } catch (_) {}
      _emit(
        SyncEvent(
          type: SyncEventType.error,
          message: message,
          officialFailure: officialFailure,
        ),
      );
      return SyncRunResult(
        done: 0,
        errors: 0,
        rebuildRunId: rebuildRunId,
        started: true,
        failed: true,
        errorMessage: message,
        officialFailure: officialFailure,
        httpStatuses: Set.unmodifiable(errorStatuses),
        failureKind: _failureKindOf(failureKinds),
        cancelled: _stopping,
      );
    } finally {
      _running = false;
      _workerDeadline = null;
      _refreshRunningNotifier();
      if (!backgroundWorker) await releaseFgs();
    }
  }

  static Future<SyncRunResult> _run({
    bool fullSync = false,
    bool preserveDataset = false,
    bool readAllFinished = false,
    Set<String> listTargets = const {},
    String? catchupKey,
    bool backgroundWorker = false,
    String? rebuildRunId,
    Set<int>? listYears,
    required LocalCaptureJudge sharing,
    Future<bool> Function()? continueCollection,
    Future<void> Function(String sourceId, SavedDetail detail)? collectionSaved,
    bool Function()? stopCollection,
    bool runAutoRating = false,
    bool isStandaloneDemo = false,
    required Set<int> errorStatuses,
    required Set<SyncFailureKind> failureKinds,
  }) async {
    LocalCaptureJudge collectionSharing = sharing;
    var collectionStopped = false;
    Future<bool> proceed() async {
      if (_stopping) return false;
      if (continueCollection != null && !await continueCollection()) {
        collectionStopped = true;
        return false;
      }
      return true;
    }

    if (!await proceed()) {
      return const SyncRunResult(
        done: 0,
        errors: 0,
        started: true,
        failed: true,
        cancelled: true,
      );
    }
    final workerDeadline = backgroundWorker
        ? DateTime.now().add(const Duration(minutes: 5))
        : null;
    // 429 기다림도 백그라운드 마감(WorkManager 시간 한도)을 넘기지 않는다.
    _workerDeadline = workerDeadline;
    await LocalDbService.requireAccountChangeComplete();
    wireOfficialApiHooks();
    _log('동기화를 시작해요.');

    // 전체 건수 파악
    final yearLabel = listYears == null
        ? ''
        : ' (${(listYears.toList()..sort()).join('·')}년)';
    _log('신고 건수를 확인하는 중...$yearLabel');
    int totalCount;
    try {
      totalCount = await StandaloneApiService.fetchTotalCount(years: listYears);
    } on TokenExpiredException {
      rethrow; // 메시지가 그대로 사용자에게 가야 한다(재로그인 안내)
    } on AuthTemporarilyUnavailableException {
      rethrow; // 네트워크·점검 — '토큰 만료'로 보이지 않게 그대로 전달
    } catch (e) {
      if (isOfficialIosFailure(e)) rethrow;
      final status = errorHttpStatus(e);
      if (status != null) errorStatuses.add(status);
      final kind = classifySyncFailure(e);
      if (kind != null) failureKinds.add(kind);
      throw Exception(
        userErrorMessage(e, fallback: '목록을 불러오지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
      );
    }
    if (_stopping) {
      return const SyncRunResult(
        done: 0,
        errors: 0,
        started: true,
        failed: true,
        cancelled: true,
      );
    }
    await SyncOperationAdmission.checkOwnership();
    _log('신고 $totalCount건을 찾았어요.');
    final inventory = ListInventory(totalCount, retainIds: false);
    final isRebuild = rebuildRunId != null;
    final trigger = isRebuild ? 'rebuild' : 'realtime';

    // 이 실행이 개인 목록 전체에 대해 「끝까지 읽음」 표시를 관리하는가.
    // 연도 한정(알림) 읽기와 다시 불러오기는 자기 상태를 따로 쓴다.
    final touchesFullListState = listYears == null && !isRebuild;
    final fullListWasComplete = !isRebuild
        ? await _isFullListCompleted()
        : false;
    if (touchesFullListState && fullListWasComplete) {
      // 앞으로 끝까지 읽기 전에 먼저 지운다(write-ahead). 도중에 죽거나 실패해도
      // 다음 기본 동기화가 멈추지 않고 끝까지 읽는다. 성공로 끝나면 끝에서 다시 표시한다.
      await _clearFullListCompleted();
    }
    final listTargetsNormalized = {
      for (final target in listTargets)
        if (target.trim().isNotEmpty) target.trim(),
    };

    // This common local store also owns personal admission/staging. Shared
    // server/manifest readiness is not a precondition for private saves.
    final community = await openCommunitySession();
    final captureTracker = CaptureTracker();
    if (community.store == null) {
      throw CaptureStoreUnavailable('local_control_store_unavailable');
    }
    if ((await LocalCaptureDraft.beforeFetch(
      sharing: collectionSharing,
      store: community.store,
      projectNamespace: community.projectNamespace,
    )).hasKnownGrant) {
      await flushPendingUploadBeforeSync();
    }
    if (_stopping) {
      return const SyncRunResult(
        done: 0,
        errors: 0,
        started: true,
        failed: true,
        cancelled: true,
      );
    }

    if (totalCount == 0) {
      collectionSharing = await _maybeRotateFullResyncDataset(
        fullSync: fullSync,
        isRebuild: isRebuild,
        preserveDataset: preserveDataset,
        collectionSharing: collectionSharing,
        store: community.store!,
        projectNamespace: community.projectNamespace,
      );

      _log('신고 내역이 없어요.$yearLabel');
      if (isRebuild) {
        // 정상 인증의 빈 목록(총 0건)도 목록 탐색 완료 → completed.
        await markRebuildListComplete(rebuildRunId);
      }
      if (listYears == null) await _saveSyncTime();
      if (touchesFullListState) await _markFullListCompleted();
      if ((await LocalCaptureDraft.beforeFetch(
        sharing: collectionSharing,
        store: community.store,
        projectNamespace: community.projectNamespace,
      )).hasKnownGrant) {
        await finishCollectionUpload(isRebuild: isRebuild);
      }
      _emit(SyncEvent(type: SyncEventType.done, total: 0));
      return SyncRunResult(
        done: 0,
        errors: 0,
        rebuildRunId: rebuildRunId,
        started: true,
        listComplete: true,
      );
    }

    await SyncOperationAdmission.checkOwnership();
    final stage = await SyncRunStage.create(
      await LocalDbService.db,
      community.store!,
    );
    try {
      _log(fullSync ? '전체 동기화 (내가 고친 내용은 그대로 둬요)' : '새 신고와 변경된 신고를 확인해요.');
      // 재캡처 의도는 목록을 읽기 전에 한 번 읽어, 아직 목록에서 만나지 못한 의도가 있으면
      // 멈추지 않는 데 쓴다. 상세 선택도 같은 스냅숏을 쓴다.
      final retrySnapshot = await CaptureRetryStore.readRetrySnapshot(
        community.retryFile,
      );
      final retryIds = retrySnapshot.keys.toSet();
      final remainingRetryIds = listYears == null
          ? Set<String>.of(retryIds)
          : await _retryIdsForListYears(retryIds, listYears);
      // 기본(체크 안 함)은 처리 중인 신고가 더 없으면 여기서 멈춘다. 전체 재동기화·다시 불러오기·
      // 사용자가 「끝난 신고까지 모두 확인」을 고른 경우는 지금처럼 끝까지 읽는다.
      // 개인 목록은 「끝까지 읽음」 표시가 있을 때만 멈추고, 연도 한정(알림) 읽기는
      // 찾을 신고 번호가 있을 때만 멈춘다(찾기 전에는 멈추지 않는다).
      final stopAtFinished =
          !fullSync &&
          !isRebuild &&
          !readAllFinished &&
          (listYears != null
              ? listTargetsNormalized.isNotEmpty
              : fullListWasComplete);
      final openDates = stopAtFinished
          ? await _oldestInProgressReportDate()
          : (hasUnreadableDate: false, oldest: null);

      final listResult = await _fetchStagedListPages(
        stage: stage,
        inventory: inventory,
        store: community.store!,
        totalCount: totalCount,
        isRebuild: isRebuild,
        rebuildRunId: rebuildRunId,
        listYears: listYears,
        listTargetsNormalized: listTargetsNormalized,
        retryIds: retryIds,
        remainingRetryIds: remainingRetryIds,
        stopAtFinished: stopAtFinished,
        openDates: openDates,
        workerDeadline: workerDeadline,
        proceed: proceed,
        errorStatuses: errorStatuses,
        failureKinds: failureKinds,
      );
      final listPageErrors = listResult.listPageErrors;
      final reachedFinishedPages = listResult.reachedFinishedPages;

      if (_stopping) {
        return SyncRunResult(
          done: 0,
          errors: 0,
          rebuildRunId: rebuildRunId,
          started: true,
          failed: true,
          cancelled: true,
        );
      }
      if (listPageErrors > 0 || !inventory.listComplete) {
        throw const FormatException('목록을 끝까지 확인하지 못해 상세 저장을 시작하지 않았어요.');
      }
      collectionSharing = await _maybeRotateFullResyncDataset(
        fullSync: fullSync,
        isRebuild: isRebuild,
        preserveDataset: preserveDataset,
        collectionSharing: collectionSharing,
        store: community.store!,
        projectNamespace: community.projectNamespace,
      );

      final selection = await _selectStagedDetails(
        stage: stage,
        store: community.store!,
        fullSync: fullSync,
        isRebuild: isRebuild,
        rebuildRunId: rebuildRunId,
        catchupKey: catchupKey,
        retryIds: retryIds,
        proceed: proceed,
      );
      final changedIds = selection.changedIds;
      final selectedIds = selection.selectedIds;
      if (isRebuild && !_stopping) {
        await markRebuildListComplete(rebuildRunId);
      }
      final todoCount = await stage.todoCount;
      _log('상세 내용을 받을 신고: $todoCount건');
      if (todoCount > 30) {
        _log('안전신문고 요청 제한 때문에 상세 내용은 천천히 받아요. 중간에 멈춰도 다음 동기화 때 이어서 받아요.');
      }
      if (!touchesFullListState &&
          !isRebuild &&
          todoCount > 0 &&
          fullListWasComplete) {
        // 연도 한정 읽기가 상세를 일부만 저장한 채 강제 종료되면 다음 기본 동기화가
        // 위쪽 완료 페이지만 보고 일찍 멈출 수 있다. 상세 받기 직전 먼저 지우고(write-ahead),
        // 빠짐없이 마쳤을 때만 끝에서 다시 표시한다.
        await _clearFullListCompleted();
      }

      // 이번 실행에서 캡처한 공유 이벤트 — 10건 단위 '전송' 진행 표시용.
      Future<void> reportProgress() async {
        try {
          final progress = await stage.progress();
          if (progress.queued > 0) {
            _log('${progress.acked}/${progress.queued}건 전송');
          }
        } catch (_) {
          _log('전송 진행 상황을 확인하지 못했어요. 완료 표시는 바꾸지 않았어요.');
        }
      }

      final details = await _fetchAndSaveDetails(
        stage: stage,
        communityStore: community.store,
        retryFile: community.retryFile,
        projectNamespace: community.projectNamespace,
        collectionSharing: collectionSharing,
        captureTracker: captureTracker,
        todoCount: todoCount,
        fullSync: fullSync,
        isRebuild: isRebuild,
        trigger: trigger,
        rebuildRunId: rebuildRunId,
        catchupKey: catchupKey,
        workerDeadline: workerDeadline,
        proceed: proceed,
        reportProgress: reportProgress,
        collectionSaved: collectionSaved,
        errorStatuses: errorStatuses,
        failureKinds: failureKinds,
      );

      return await _finalizeSyncRun(
        stage: stage,
        inventory: inventory,
        store: community.store!,
        retryFile: community.retryFile,
        projectNamespace: community.projectNamespace,
        collectionSharing: collectionSharing,
        fullSync: fullSync,
        isRebuild: isRebuild,
        rebuildRunId: rebuildRunId,
        listYears: listYears,
        touchesFullListState: touchesFullListState,
        fullListWasComplete: fullListWasComplete,
        backgroundWorker: backgroundWorker,
        runAutoRating: runAutoRating,
        isStandaloneDemo: isStandaloneDemo,
        collectionStopped: collectionStopped,
        reachedFinishedPages: reachedFinishedPages,
        rebuildDetailRetriesPaused: details.rebuildDetailRetriesPaused,
        listPageErrors: listPageErrors,
        todoCount: todoCount,
        done: details.done,
        errors: details.errors,
        changedIds: changedIds,
        selectedIds: selectedIds,
        savedDetailIds: details.savedDetailIds,
        retrySnapshot: retrySnapshot,
        remainingRetryIds: remainingRetryIds,
        reportProgress: reportProgress,
        errorStatuses: errorStatuses,
        failureKinds: failureKinds,
      );
    } finally {
      await stage.close();
    }
  }

  /// 1단계 — 목록 페이지를 받아 stage 에 쌓고, 기본 멈춤 기준에 닿으면 멈춘다.
  static Future<({int listPageErrors, bool reachedFinishedPages})>
  _fetchStagedListPages({
    required SyncRunStage stage,
    required ListInventory inventory,
    required CommunityStore store,
    required int totalCount,
    required bool isRebuild,
    required String? rebuildRunId,
    required Set<int>? listYears,
    required Set<String> listTargetsNormalized,
    required Set<String> retryIds,
    required Set<String> remainingRetryIds,
    required bool stopAtFinished,
    required ({bool hasUnreadableDate, String? oldest}) openDates,
    required DateTime? workerDeadline,
    required Future<bool> Function() proceed,
    required Set<int> errorStatuses,
    required Set<SyncFailureKind> failureKinds,
  }) async {
    var listPageErrors = 0;
    var reachedFinishedPages = false;
    final foundTargets = <String>{};
    int start = 1;
    // 공식 목록의 한 번 최대치(50건)와 같게 받는다 — 로그의 'N~M건 조회 중' 이 실제 요청 단위다.
    const pageSize = StandaloneApiService.officialListPageLimit;

    while (start <= totalCount) {
      if (!await proceed()) break;
      if (workerDeadline != null && DateTime.now().isAfter(workerDeadline)) {
        _stopRequested = true;
      }
      if (_stopping) break;
      final end = (start + pageSize - 1).clamp(1, totalCount);
      _log('목록 $start~$end건을 불러오는 중...');
      List<Map<String, dynamic>>? fetchedPage;
      try {
        final data = await StandaloneApiService.fetchReportList(
          startRow: start,
          endRow: end,
          years: listYears,
        );
        await SyncOperationAdmission.checkOwnership();
        final list = inventory.addPage(data, start, end);
        if (_stopping) break;
        try {
          await stage.addPage(list);
          if (isRebuild) {
            await _touchRebuildProgress(rebuildRunId!);
          }
        } catch (_) {
          inventory.invalidReasons.add('목록 staging ID 또는 저장 검증 실패');
          rethrow;
        }
        fetchedPage = list;
      } on TokenExpiredException {
        rethrow;
      } on AuthTemporarilyUnavailableException {
        rethrow;
      } catch (e) {
        if (stopsOfficialIosRun(e)) rethrow;
        if (isOfficialIosItemFailure(e)) emitOfficialFailure(e);
        listPageErrors++;
        _log(
          '[오류] ${userErrorMessage(e, fallback: '목록을 불러오지 못했어요. 잠시 뒤 다시 시도해 주세요.')}',
        );
        final status = errorHttpStatus(e);
        if (status != null) errorStatuses.add(status);
        final kind = classifySyncFailure(e);
        if (kind != null) failureKinds.add(kind);
      }
      if (fetchedPage != null) {
        for (final item in fetchedPage) {
          final id = item['C_NO']?.toString() ?? '';
          if (id.isNotEmpty) remainingRetryIds.remove(id);
          final number = (item['STTEMNT_NO'] ?? '').toString().trim();
          if (number.isNotEmpty && listTargetsNormalized.contains(number)) {
            foundTargets.add(number);
          }
        }
      }
      final targetsPending =
          listTargetsNormalized.isNotEmpty &&
          foundTargets.length < listTargetsNormalized.length;
      if (fetchedPage != null &&
          stopAtFinished &&
          !targetsPending &&
          remainingRetryIds.isEmpty &&
          await _shouldStopAfterFinishedPage(
            store: store,
            items: fetchedPage,
            captureRetryIds: retryIds,
            hasUnreadableInProgressDate: openDates.hasUnreadableDate,
            oldestInProgressDate: openDates.oldest,
          )) {
        inventory.markStoppedAtFinished();
        reachedFinishedPages = true;
      }
      start += pageSize;
      if (reachedFinishedPages) {
        _log(
          '처리 중인 신고를 모두 확인해서 여기서 멈췄어요. '
          '끝난 신고까지 보려면 ‘끝난 신고까지 모두 확인’을 켜 주세요.',
        );
        break;
      }
    }

    return (
      listPageErrors: listPageErrors,
      reachedFinishedPages: reachedFinishedPages,
    );
  }

  /// 2단계 — 쌓은 목록에서 상세를 다시 받을 신고를 고르고 제목을 갱신한다.
  static Future<({List<String> changedIds, List<String> selectedIds})>
  _selectStagedDetails({
    required SyncRunStage stage,
    required CommunityStore store,
    required bool fullSync,
    required bool isRebuild,
    required String? rebuildRunId,
    required String? catchupKey,
    required Set<String> retryIds,
    required Future<bool> Function() proceed,
  }) async {
    final changedIds = <String>[];
    final selectedIds = <String>[];
    await for (final page in stage.pages()) {
      if (_stopping || !await proceed()) break;
      await SyncOperationAdmission.checkOwnership();
      final items = page.map((r) => r.item).toList();
      final ids = items.map((i) => i['C_NO'].toString()).toSet();
      if (isRebuild) {
        await registerRebuildItems(rebuildRunId!, ids);
      }
      final rebuildItems = isRebuild
          ? await PersonalRebuildState.readItems(
              await LocalDbService.db,
              rebuildRunId!,
              ids,
            )
          : <String, Map<String, Object?>>{};
      final states = {
        for (final e in rebuildItems.entries)
          e.key: {
            'state': e.value['state']?.toString() ?? 'pending',
            'last_list_label': e.value['last_list_label']?.toString() ?? '',
          },
      };
      final detailLabels = !fullSync && !isRebuild
          ? await _detailStatusLabels(store, ids: ids)
          : <String, String>{};
      final permanentFails = !fullSync && !isRebuild
          ? await _permanentFailLabels(ids: ids)
          : <String, String>{};
      final catchupDone = catchupKey == null
          ? <String>{}
          : {
              for (final row in await store.db.rawQuery(
                "SELECT key FROM meta WHERE key IN (${List.filled(ids.length, '?').join(',')}) AND CASE WHEN json_valid(value) THEN COALESCE(json_extract(value,'\$.raw_ready'),1) ELSE 1 END<>0",
                [for (final id in ids) '$catchupKey:collected:$id'],
              ))
                (row['key'] as String).substring(
                  '$catchupKey:collected:'.length,
                ),
            };
      final selected = isRebuild
          ? filterRebuildTodo(items, states).map((i) => i['C_NO'].toString())
          : page
                .where((r) {
                  if (catchupDone.contains(r.item['C_NO'].toString())) {
                    return false;
                  }
                  if (fullSync || r.previous == null) return true;
                  final id = r.item['C_NO'].toString();
                  return shouldRefetchListItem(
                    inPersonalDetail: true,
                    listLabel: _listLabel(r.item),
                    detailStatusLabel: detailLabels[id],
                    closed: r.previous!['종결여부'],
                    supplementOpen: r.previous!['보완_미응답'],
                    hasPersonalDetailRaw: r.previous!['_detail_raw'] == 'Y',
                    personalStatusLabel: r.previous!['상태'],
                    rebuildFailedPermanent: permanentFails.containsKey(id),
                    failedListLabel: permanentFails[id],
                    inCaptureRetry: retryIds.contains(id),
                  );
                })
                .map((r) => r.item['C_NO'].toString());
      await stage.select(selected);
      selectedIds.addAll(selected);
      // Eligibility used the original personal snapshot, before title updates.
      final changed = await SyncOperationAdmission.protectWrite(
        () => LocalDbService.updateTitlesFromListChanged(items),
      );
      changedIds.addAll(changed);
      // A changed report that this run will not fetch needs its supplement
      // recaptured later. Avoid reading the whole stored body here.
      final selectedSet = selected.toSet();
      for (final id in changed) {
        if (!selectedSet.contains(id)) await _queueSupplementUpdated(id);
      }
    }
    return (changedIds: changedIds, selectedIds: selectedIds);
  }

  /// 3단계 — 고른 신고의 상세를 받아 저장한다(재시도·오류 집계 포함).
  static Future<({
    int done,
    int errors,
    Set<String> savedDetailIds,
    bool rebuildDetailRetriesPaused,
  })>
  _fetchAndSaveDetails({
    required SyncRunStage stage,
    required CommunityStore? communityStore,
    required File retryFile,
    required String projectNamespace,
    required LocalCaptureJudge collectionSharing,
    required CaptureTracker captureTracker,
    required int todoCount,
    required bool fullSync,
    required bool isRebuild,
    required String trigger,
    required String? rebuildRunId,
    required String? catchupKey,
    required DateTime? workerDeadline,
    required Future<bool> Function() proceed,
    required Future<void> Function() reportProgress,
    required Future<void> Function(String sourceId, SavedDetail detail)?
    collectionSaved,
    required Set<int> errorStatuses,
    required Set<SyncFailureKind> failureKinds,
  }) async {
    int done = 0;
    int errors = 0;
    var consecutivePortalForbidden = 0;
    var consecutiveRebuildDetailFailures = 0;
    var rebuildDetailRetriesPaused = false;
    final cStore = communityStore;
    final savedDetailIds = <String>{};
    // 포털로 보강한 사유별 건수(앱용 조회로 못 받은 이유를 사용자와 개발자가 알 수 있게, 2026-10-25 사용자 지시).
    final portalReasons = <String, int>{};
    await for (final page in stage.pages(todoOnly: true)) {
      for (final staged in page) {
        final item = staged.item;
        if (workerDeadline != null &&
            DateTime.now().isAfter(workerDeadline)) {
          _stopRequested = true;
        }
        if (_stopping) {
          _log('멈춤 요청을 받아 상세 내용 받기를 멈췄어요. ($done/$todoCount건 저장됨)');
          break;
        }
        final cNo = item['C_NO']?.toString() ?? '';
        if (cNo.isEmpty) continue;

        _emit(
          SyncEvent(
            type: SyncEventType.progress,
            message: '상세 내용을 받는 중... ($cNo)',
            current: done,
            total: todoCount,
          ),
        );

        try {
          await SyncOperationAdmission.checkOwnership();
          if (!await proceed()) break;
          final localDraft = await LocalCaptureDraft.beforeFetch(
            sharing: collectionSharing,
            store: communityStore,
            projectNamespace: projectNamespace,
          );
          final fetched = await StandaloneApiService.fetchReportDetail(cNo);
          final portalReason = StandaloneApiService.lastPortalReason;
          if (portalReason != null) {
            portalReasons[portalReason] =
                (portalReasons[portalReason] ?? 0) + 1;
            _log(
              '[포털 보강] $cNo: ${StandaloneApiService.portalReasonLabel(portalReason)}',
            );
          }
          await SyncOperationAdmission.checkOwnership();
          final saved = await captureAndSaveDetail(
            cNo: cNo,
            item: item,
            detail: fetched.result,
            envelope: fetched.envelope,
            // 증분·전체 루프는 'crawl', rebuild 루프는 'rebuild' 로 원본 출처를 남긴다(명세 1-2 source·서버와 같음).
            rawSource: isRebuild ? 'rebuild' : 'crawl',
            trigger: trigger,
            rebuildRunId: rebuildRunId,
            tracker: captureTracker,
            communityStore: communityStore,
            retryFile: retryFile,
            projectNamespace: projectNamespace,
            localDraft: localDraft,
            isCancelled: () => _stopping,
          );
          if (isRebuild && cStore != null) {
            await _markRebuildItem(rebuildRunId!, cNo, 'fetched', null);
          }
          if (!fullSync && !isRebuild) {
            _trackChange(staged.previous, saved.report, saved.saved);
          }
          done++;
          savedDetailIds.add(cNo);
          if (collectionSaved != null) {
            await collectionSaved(cNo, saved);
          } else if (catchupKey != null) {
            await communityStore!.setMeta(
              '$catchupKey:collected:$cNo',
              isoUtc(DateTime.now()),
            );
          }
          final eventId = saved.capture?.eventId;
          if (eventId != null) await stage.recordEvent(eventId);
          consecutivePortalForbidden = 0;
          consecutiveRebuildDetailFailures = 0;

          if (done % 10 == 0) {
            _log('$done/$todoCount건 받았어요.');
            await reportProgress();
          }
        } on TokenExpiredException {
          // API 계층이 이미 자동 재로그인을 해 봤고 실패했다(비밀번호 거부·로그인 정보 없음) — 동기화를 멈추고 안내.
          rethrow;
        } on AuthTemporarilyUnavailableException {
          // 중지 요청·백그라운드 마감이면 공식 요청 관문이 요청 제한 예외로 끊는다 — 오류가 아니라 중지다(2026-10-25 검토).
          if (StandaloneApiService.abortWait?.call() == true) {
            _stopRequested = true;
            _log('멈춤 요청을 받아 상세 내용 받기를 멈췄어요. ($done/$todoCount건 저장됨)');
            break;
          }
          // 네트워크·점검 — 남은 건도 같은 이유로 실패하므로 멈춘다. '토큰 만료'로 안내하지 않는다.
          rethrow;
        } on CaptureStoreUnavailable catch (e) {
          // 한 실행에서 연속 3회 capture 실패 → 공식 사이트 반복 호출 방지, 수집 중단.
          _log('휴대폰 저장소에 계속 저장하지 못해 동기화를 멈췄어요: $e');
          rethrow;
        } catch (e) {
          if (stopsOfficialIosRun(e)) rethrow;
          if (isOfficialIosItemFailure(e)) emitOfficialFailure(e);
          if (_stopping) {
            rethrow; // Cancellation is not a failed detail attempt.
          }
          if (e is OfficialApiException && e.requiresImmediateLogin) {
            // 저장·진행 표시와 마무리는 기존 토큰 만료 중단 경로를 그대로 따른다.
            throw TokenExpiredException(
              '로그인 상태를 확인하지 못했어요. 설정 > 재로그인에서 다시 로그인해 주세요.',
              e.httpStatus,
            );
          }
          consecutivePortalForbidden =
              e is OfficialApiException && e.httpStatus == 403
              ? consecutivePortalForbidden + 1
              : 0;
          errors++;
          // 앱이 이 신고의 응답을 읽지 못한 실패(앱용 응답 계약 불일치, 응답 해석 단계의
          // 형식·형 변환 오류)는 다시 받아도 같으므로 '잠시 뒤 다시 시도' 대신 제보를 안내한다.
          // 예외 종류로만 가른다. 실패 처리(건수·저장 안 함·다음 선정)는 같다.
          final unreadable =
              e is NativeCompatibilityException ||
              e is OfficialResponseUnreadable;
          _log(
            '[오류] $cNo: ${unreadable ? unreadableDetailMessage : userErrorMessage(e, fallback: '신고 상세를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.')}',
          );
          final status = errorHttpStatus(e);
          if (status != null) errorStatuses.add(status);
          final kind = classifySyncFailure(e);
          if (kind != null) failureKinds.add(kind);
          if (isRebuild && cStore != null) {
            final failure = await _markRebuildItemFailed(
              rebuildRunId!,
              cNo,
              _listLabel(item),
              e,
              previousConsecutiveFailures: consecutiveRebuildDetailFailures,
              loginRequired: consecutivePortalForbidden >= 3,
            );
            consecutiveRebuildDetailFailures = failure.consecutiveFailures;
            rebuildDetailRetriesPaused = failure.pause;
          }
          // 세 번째 403도 rebuild 항목 실패를 기록한 뒤 로그인 중단으로 넘긴다.
          if (consecutivePortalForbidden >= 3 && !_stopping) {
            throw const TokenExpiredException(
              '신고 조회가 연달아 거부됐어요. 설정 > 재로그인에서 다시 로그인해 주세요.',
              403,
            );
          }
          if (rebuildDetailRetriesPaused) {
            RuntimeDiagnostics.emit(
              RuntimeDiagEvent.rebuildDetail,
              RuntimeDiagStage.result,
              code: rebuildDetailRetryLimitReason,
            );
            break;
          }
        }

        // 요청 간격은 StandaloneApiService 의 공식 요청 관문이 지킨다(429 실측 기반 자동 조절).
      }
      if (_stopping || rebuildDetailRetriesPaused) break;
    }

    if (portalReasons.isNotEmpty) {
      final total = portalReasons.values.fold<int>(0, (a, b) => a + b);
      _log(
        '[포털 보강] 이번 동기화 $total건 — ${portalReasons.entries.map((e) => '${StandaloneApiService.portalReasonLabel(e.key)} ${e.value}건').join(', ')}',
      );
    }

    return (
      done: done,
      errors: errors,
      savedDetailIds: savedDetailIds,
      rebuildDetailRetriesPaused: rebuildDetailRetriesPaused,
    );
  }

  /// 4단계 — 보완 재큐·사진 보충·중복군·완료 표시·시각·알림·자동 별점을 마치고 결과를 만든다.
  static Future<SyncRunResult> _finalizeSyncRun({
    required SyncRunStage stage,
    required ListInventory inventory,
    required CommunityStore store,
    required File retryFile,
    required String projectNamespace,
    required LocalCaptureJudge collectionSharing,
    required bool fullSync,
    required bool isRebuild,
    required String? rebuildRunId,
    required Set<int>? listYears,
    required bool touchesFullListState,
    required bool fullListWasComplete,
    required bool backgroundWorker,
    required bool runAutoRating,
    required bool isStandaloneDemo,
    required bool collectionStopped,
    required bool reachedFinishedPages,
    required bool rebuildDetailRetriesPaused,
    required int listPageErrors,
    required int todoCount,
    required int done,
    required int errors,
    required List<String> changedIds,
    required List<String> selectedIds,
    required Set<String> savedDetailIds,
    required Map<String, List<String>> retrySnapshot,
    required Set<String> remainingRetryIds,
    required Future<void> Function() reportProgress,
    required Set<int> errorStatuses,
    required Set<SyncFailureKind> failureKinds,
  }) async {
    // Selected reports whose detail save was interrupted or failed still owe
    // the changed supplement. Queue the intent now instead of leaving the
    // catch-up selection to guess.
    if (changedIds.isNotEmpty) {
      final selectedSet = selectedIds.toSet();
      for (final id in changedIds) {
        if (selectedSet.contains(id) && !savedDetailIds.contains(id)) {
          await _queueSupplementUpdated(id);
        }
      }
    }

    if (!_stopping && !rebuildDetailRetriesPaused) {
      // 종결돼 다시 받지 않는 주정차 신고의 촬영 시각 재시도(서버 크롤링 끝 backfill_missing 과 같음).
      // 공유 쪽 갱신은 이 isolate에 설치된 공유 판정으로 한다(이번 실행이 개인만 돌아도
      // 사진 갱신의 공유 여부는 서비스 판정이 정한다).
      final photo = await backfillMissingPhotos();
      MaintenanceService.backfillLogLines(photo).forEach(_log);
    }

    // 사이트 목록에서 사라진 신고 정리는 중복군 재계산보다 먼저(지운 신고를 가리키는 중복 멤버가 남지 않게).
    // 정리 조건은 전체 재동기화이고 목록을 빠짐없이 받았을 때만.
    // rebuild 모드에서는 목록 부재 행을 삭제하지 않는다(orphan 수만 결과에).
    var orphans = 0;
    if (isRebuild) {
      orphans = await stage.orphanCount;
      if (orphans > 0) _log('목록에 없는 기존 신고 $orphans건은 지우지 않고 그대로 두었어요.');
    } else if (fullSync) {
      // Offset pages have no stable snapshot authority, even with matching totals.
      // Keep absent reports, raw and user overrides until that contract exists.
      _log('목록에 없는 기존 신고는 지우지 않고 그대로 둬요.');
    }

    final duplicateRefresh =
        await DuplicateProjectionService.refreshDuplicateGroups(
          await LocalDbService.db,
          trackChanges: !fullSync,
        );
    if (!fullSync) {
      final duplicateChanges =
          (duplicateRefresh['changes'] as List? ?? const [])
              .whereType<Map<String, dynamic>>()
              .toList();
      if (duplicateChanges.isNotEmpty) {
        _lastChanges = [..._lastChanges, ...duplicateChanges];
      }
    }

    // 목록을 끝까지(또는 멈춤 기준 페이지까지) 읽고 받을 것을 모두 받았을 때만
    // 「끝까지 읽음」 표시를 남긴다. 하나라도 못 받았으면 지워 다음 실행이 끝까지 읽는다.
    final noMissed =
        !_stopping &&
        !rebuildDetailRetriesPaused &&
        !collectionStopped &&
        errors == 0 &&
        done == todoCount;
    final fullTraversal =
        !reachedFinishedPages && inventory.listComplete && listPageErrors == 0;
    if (listYears == null &&
        fullTraversal &&
        !_stopping &&
        remainingRetryIds.isNotEmpty) {
      final missingRetryIds = remainingRetryIds.toList();
      for (final id in missingRetryIds) {
        final observed = retrySnapshot[id];
        if (observed != null && observed.isNotEmpty) {
          await CaptureRetryStore.resolveAbsentFromList(
            retryFile,
            id,
            observed: observed,
          );
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.channel,
            RuntimeDiagStage.result,
            phase: 'capture_retry_resolution',
            code: 'absent_from_official_list',
          );
        }
      }
    }
    if (touchesFullListState) {
      if (noMissed && (fullTraversal || reachedFinishedPages)) {
        await _markFullListCompleted();
      }
    } else if (!isRebuild) {
      if (fullListWasComplete &&
          noMissed &&
          listPageErrors == 0 &&
          (inventory.listComplete || reachedFinishedPages)) {
        await _markFullListCompleted();
      } else {
        // 연도 한정(알림) 읽기가 받지 못한 것을 남겼으면 다음 기본 동기화가 끝까지 읽는다.
        await _clearFullListCompleted();
      }
    }

    // 목록 페이지가 하나라도 실패하면 마지막 동기화 시각을 성공으로 남기지 않는다.
    // 갈래는 실제 이유로 나눈다: 목록 실패일 때만 목록 실패 글을 쓴다.
    if (_stopping) {
      _log('[주의] 중간에 멈춰서 마지막 동기화 시각은 바꾸지 않았어요.');
    } else if (rebuildDetailRetriesPaused) {
      _log(rebuildDetailRetryLimitNotice);
    } else if (listYears != null) {
      // 연도 한정 확인 — 다른 연도는 보지 않았으므로 마지막 동기화 시각으로 남기지 않는다.
    } else if (listPageErrors > 0 || !inventory.listComplete) {
      _log('[주의] 목록 $listPageErrors페이지를 불러오지 못해 마지막 동기화 시각은 바꾸지 않았어요.');
    } else if (errors == 0) {
      await _saveSyncTime();
    } else if (isRebuild) {
      // 다시 불러오기는 시각을 남기지 않는다(규칙 그대로). 못 받은 신고는
      // 다시 불러오기를 이어서 진행하면 pending·failed_retryable만 다시 받는다
      // (filterRebuildTodo). 그동안 일반 동기화는 rebuildBlocks로 시작하지 않는다.
      _log('[주의] 신고 $errors건의 내용을 받지 못했어요. 다시 불러오기를 이어서 진행하면 다시 받아요.');
    } else {
      // 목록을 빠짐없이 받았으면 상세 일부를 못 받아도 시각을 남긴다. 못 받은 신고는
      // 다음 동기화가 다시 받는다 — 받을 대상은 이 시각이 아니라 저장된 행(previous)·
      // detail_status 와 목록을 비교해 고르고(위 상세 선택, shouldRefetchListItem), 실패는
      // 그 입력을 바꾸지 않는다. 시각은 화면 표시만 읽는다(sync_status_card·crawl_screen).
      await _saveSyncTime();
      _log('[주의] 신고 $errors건의 내용을 받지 못했어요. 다음 동기화 때 다시 받아요.');
    }

    if (_lastChanges.isNotEmpty && !isRebuild) {
      // 신고 변경은 서버와 같은 순서로, 중복군 변경은 그 뒤에
      final reportChanges = _lastChanges
          .where((c) => c['notification_kind'] == 'report')
          .toList();
      final others = _lastChanges
          .where((c) => c['notification_kind'] != 'report')
          .toList();
      _sortReportChanges(reportChanges);
      _lastChanges = [...reportChanges, ...others];
      await emitChanges(_lastChanges);
    }

    if ((await LocalCaptureDraft.beforeFetch(
      sharing: collectionSharing,
      store: store,
      projectNamespace: projectNamespace,
    )).hasKnownGrant) {
      await finishCollectionUpload(isRebuild: isRebuild);
    }
    await reportProgress();
    // 자동 별점은 사용자가 직접 누른 동기화가 오류 없이 끝까지 읽었을 때만 실행한다.
    // 백그라운드·다시 불러오기·중단·미완료 실행에서는 절대 제출하지 않는다.
    if (runAutoRating &&
        !backgroundWorker &&
        !isRebuild &&
        !_stopping &&
        !rebuildDetailRetriesPaused &&
        errors == 0 &&
        listPageErrors == 0 &&
        inventory.listComplete) {
      try {
        await AutoRatingService.runAfterSync(
          isStandaloneDemo: isStandaloneDemo,
          onLog: _log,
          shouldStop: () => _stopping,
        );
      } catch (error) {
        // 공식 연결 실패는 실행 중단 신호다. 자동 별점 로그로 덮지 않는다.
        if (stopsOfficialIosRun(error)) rethrow;
        _log(
          '자동 별점을 실행하지 못했어요: '
          '${officialFailureMessage(error, fallback: '알 수 없는 오류예요')}',
        );
      }
    }
    // 자동 별점 도중 사용자가 멈췄을 수 있으므로 완료 문구는 그 뒤에 만든다.
    final msg = httpStatusMessage(
      '${_stopping || rebuildDetailRetriesPaused ? '동기화를 멈췄어요' : '동기화를 마쳤어요'}: $done건 저장${errors > 0 ? ', $errors건 오류' : ''}',
      null,
      statuses: errorStatuses,
    );
    _log(msg);
    _emit(
      SyncEvent(
        type: SyncEventType.done,
        message: msg,
        current: done,
        total: todoCount,
      ),
    );
    return SyncRunResult(
      done: done,
      errors: errors,
      orphans: orphans,
      rebuildRunId: rebuildRunId,
      started: true,
      listComplete: inventory.listComplete && listPageErrors == 0,
      cancelled: _stopping || collectionStopped,
      failed:
          _stopping ||
          collectionStopped ||
          errors > 0 ||
          !inventory.listComplete ||
          listPageErrors > 0,
      httpStatuses: Set.unmodifiable(errorStatuses),
      failureKind: _failureKindOf(failureKinds),
      errorMessage: _stopping
          ? 'sync_cancelled'
          : rebuildDetailRetriesPaused
          ? rebuildDetailRetryLimitReason
          : (errors > 0 || !inventory.listComplete || listPageErrors > 0
                ? 'sync_incomplete'
                : null),
    );
  }

  /// 전체 재동기화에서 공유할 로컬 사본을 새로 만들지 판단하고 회전한다.
  /// 회전하지 못하면 이번 실행만 개인 저장으로 낮춘다(공유 재시도 의도는 남긴다).
  static Future<LocalCaptureJudge> _maybeRotateFullResyncDataset({
    required bool fullSync,
    required bool isRebuild,
    required bool preserveDataset,
    required LocalCaptureJudge collectionSharing,
    required CommunityStore store,
    required String projectNamespace,
  }) async {
    if (!fullSync || isRebuild || preserveDataset) return collectionSharing;
    if (!(await LocalCaptureDraft.beforeFetch(
      sharing: collectionSharing,
      store: store,
      projectNamespace: projectNamespace,
    )).hasKnownGrant) {
      return collectionSharing;
    }
    if (await store.meta('offline_capture') != null) return collectionSharing;
    // 새 로컬 사본에서 전 건을 다시 capture 한다. 이전 journal/outbox 는 이미 보낸 사실과
    // 미전송 수정 기록을 잃지 않도록 보존하고, 중앙 manifest 도 그대로 둔다.
    if (await _rotateFullResyncDataset(store)) {
      _log('공유할 사본을 새로 만들어요. 이전에 보낸 기록과 서버에 공유한 자료는 그대로 남아 있어요.');
      return collectionSharing;
    }
    // 사본을 새로 만들지 못했다: 이번 실행은 개인만 저장하고 공유 재시도 의도를 남긴다.
    _log('공유할 사본을 새로 만들지 못했어요. 이번에는 내 신고만 저장하고, 공유는 다음에 다시 해요.');
    return const PersonalOnlyCapture(
      PersonalOnlyReason.datasetRotationFailed,
    );
  }

  @visibleForTesting
  static Future<LocalCaptureJudge> maybeRotateFullResyncDatasetForTest({
    required bool fullSync,
    required bool isRebuild,
    required bool preserveDataset,
    required LocalCaptureJudge collectionSharing,
    required CommunityStore store,
    required String projectNamespace,
  }) => _maybeRotateFullResyncDataset(
    fullSync: fullSync,
    isRebuild: isRebuild,
    preserveDataset: preserveDataset,
    collectionSharing: collectionSharing,
    store: store,
    projectNamespace: projectNamespace,
  );

  /// Inside collection this only wakes durable delivery. The final drain is
  /// started outside the personal admission and never extends its lease.
  @visibleForTesting
  static Future<void> finishCollectionUpload({required bool isRebuild}) async {
    if (isRebuild) {
      _wakeCollectionUpload('recovery');
    } else {
      await _uploadCaptured();
    }
  }

  static Future<void> flushPendingUploadBeforeSync() async {
    // Collection must not wait for cloud delivery. Durable outbox owns retries.
    _wakeCollectionUpload('recovery');
  }

  static Future<void> _uploadCaptured() async {
    if (SyncOperationAdmission.ownsCurrentSync) {
      _wakeCollectionUpload('recovery');
      return;
    }
    final upload = CommunityUploadHooks.uploadBeforeSync;
    if (upload == null) {
      _wakeCollectionUpload('recovery');
      return;
    }
    _log('받아 둔 공유 자료를 서버에 올리는 중...');
    final leaseDeadline = DateTime.now().add(const Duration(seconds: 125));
    var waitingForLease = false;
    try {
      while (true) {
        final outcome = await upload();
        if (outcome.remaining == 0) {
          _log('올릴 공유 자료가 없어요.');
          return;
        }
        if (outcome.run.result == 'busy_other_run' &&
            DateTime.now().isBefore(leaseDeadline) &&
            !_stopping) {
          if (!waitingForLease) {
            _log('다른 업로드가 끝나기를 기다리고 있어요.');
            waitingForLease = true;
          }
          await Future<void>.delayed(const Duration(seconds: 2));
          continue;
        }
        if (outcome.run.result == 'more_pending' && _stopping) {
          _log('${outcome.remaining}건은 다음에 이어서 올려요.');
          _wakeCollectionUpload('recovery');
          return;
        }
        if (outcome.run.result != 'more_pending') {
          _log(
            '${outcome.remaining}건은 아직 올리지 못했어요. (${outcome.run.errorCode ?? outcome.run.result})',
          );
          return;
        }
      }
    } catch (e) {
      _log('공유 자료를 올렸는지 확인하지 못했어요: $e');
      _wakeCollectionUpload('recovery');
    }
  }

  /// 'N/M건 전송' 한 줄: 이번 실행 이벤트 중 서버가 확인(ACK)한 수 / 업로드 대상(outbox 에 들어간) 수.
  /// 업로드 대상이 없으면 출력하지 않는다. 집계 실패가 동기화를 막지 않게 한다.
  @visibleForTesting
  static Future<void> logUploadProgress(
    CommunityStore? store,
    List<String> eventIds,
  ) async {
    if (store == null || eventIds.isEmpty) return;
    try {
      var acked = 0;
      var queued = 0;
      for (var i = 0; i < eventIds.length; i += 500) {
        final end = i + 500 > eventIds.length ? eventIds.length : i + 500;
        final chunk = eventIds.sublist(i, end);
        final marks = List.filled(chunk.length, '?').join(',');
        final row = (await store.db.rawQuery(
          'SELECT COALESCE(SUM(j.acked_at IS NOT NULL), 0) AS acked,'
          ' COALESCE(SUM(j.acked_at IS NOT NULL OR o.event_id IS NOT NULL), 0) AS queued'
          ' FROM source_journal j LEFT JOIN outbox o ON o.event_id = j.event_id'
          ' WHERE j.event_id IN ($marks)',
          chunk,
        )).first;
        acked += (row['acked'] as num?)?.toInt() ?? 0;
        queued += (row['queued'] as num?)?.toInt() ?? 0;
      }
      if (queued > 0) _log('$acked/$queued건 전송');
    } catch (_) {}
  }

  /// 알림 큐의 개별 동기화도 일반 동기화와 같은 완료 업로드를 사용한다.
  static Future<void> uploadCapturedAfterSync() => _uploadCaptured();

  /// rebuild item 등록 (목록 전 페이지 성공일 때만 호출한다). 개인 DB 에 쓴다 — 배타권 아래에서만.
  static Future<void> registerRebuildItems(String runId, Set<String> ids) =>
      SyncOperationAdmission.protectWrite(() async {
        final personal = await LocalDbService.db;
        await personal.transaction(
          (tx) => PersonalRebuildState.registerItems(tx, runId, ids),
        );
      });

  /// 목록 전 페이지 성공(빈 목록 0건 포함) 표시 — 이것이 있어야 초기화가 validating 으로 넘어간다.
  static Future<void> markRebuildListComplete(String runId) =>
      SyncOperationAdmission.protectWrite(() async {
        final personal = await LocalDbService.db;
        await personal.transaction(
          (tx) => PersonalRebuildState.updateJob(tx, runId, {
            'list_complete': 1,
            'updated_at': isoUtc(DateTime.now()),
          }),
        );
      });

  /// rebuild 수집 대상: fetched 는 건너뛴다(재개).
  static List<Map<String, dynamic>> filterRebuildTodo(
    List<Map<String, dynamic>> allItems,
    Map<String, Map<String, String>> states,
  ) => allItems.where((item) {
    final cNo = item['C_NO']?.toString() ?? '';
    final state = states[cNo]?['state'];
    return state == null || state == 'pending' || state == 'failed_retryable';
  }).toList();

  /// rebuild orphan 수 (목록 부재 행 — 삭제하지 않는다).
  static int countRebuildOrphans(
    Set<String> personalIds,
    Set<String> listIds,
  ) => personalIds.where((id) => !listIds.contains(id)).length;

  /// 커뮤니티 저장소·재시도 파일·네임스페이스를 연다. 실패해도 throw 하지 않는다.
  static Future<
    ({CommunityStore? store, File retryFile, String projectNamespace})
  >
  openCommunitySession() async {
    final File retryFile;
    if (retryFileForTest != null) {
      retryFile = retryFileForTest!;
    } else {
      final dir = await getApplicationDocumentsDirectory();
      retryFile = File(p.join(dir.path, 'community_capture_retry.json'));
    }
    var ns = 'unconfigured';
    try {
      ns = projectNamespace(CommunityAuthConfig.fromEnvironment.supabaseUrl);
    } catch (_) {}
    CommunityStore? store;
    try {
      store = openCommunityStoreForTest != null
          ? await openCommunityStoreForTest!()
          : await CommunityStore.open();
    } catch (e) {
      _log('휴대폰 저장소를 열지 못했어요: $e');
    }
    return (
      store: store,
      retryFile: retryFile,
      projectNamespace: projectNamespaceForTest ?? ns,
    );
  }

  /// 사이트가 숫자 별점을 확인한 신고는 다음 증분 동기화에서 공식 상세를 다시 읽는다.
  /// 개인 DB의 별점사유를 공유하지 않고 상세 파서의 숫자만 캡처한다.
  static Future<void> queueRatingRecapture(String sourceReportId) =>
      queueCaptureRetry(sourceReportId, 'rating_confirmed_refetch');

  /// 다음 증분 동기화에서 공식 상세를 다시 읽어 전체 캡처하도록 재시도 의도(S-03)를 남긴다.
  static Future<void> queueCaptureRetry(
    String sourceReportId,
    String reason,
  ) async {
    final file =
        retryFileForTest ??
        File(
          p.join(
            (await getApplicationDocumentsDirectory()).path,
            'community_capture_retry.json',
          ),
        );
    await CaptureRetryStore.addIntent(file, sourceReportId, reason);
  }

  /// 목록에서 실제로 바뀐 신고의 보충 재캡처 의도. 기록 실패는 동기화를
  /// 멈추지 않는다(다음 목록 비교가 같은 변경을 다시 찾는다).
  static Future<void> _queueSupplementUpdated(String sourceReportId) async {
    try {
      await queueCaptureRetry(sourceReportId, 'supplement_updated');
    } catch (_) {
      // The next list comparison still sees the same changed values.
    }
  }

  /// manifest scope 검사. context 가 없으면(journal-only) true.
  /// scope 가 다르면 [ensureManifestFresh](T5 연결)로 새로 받는다.
  static Future<bool> communityCaptureReady(
    CommunityStore store, {
    required LocalCaptureJudge sharing,
  }) async => (await LocalCaptureDraft.beforeFetch(
    sharing: sharing,
    store: store,
    projectNamespace:
        projectNamespaceForTest ??
        projectNamespace(CommunityAuthConfig.fromEnvironment.supabaseUrl),
  )).hasKnownGrant;

  static Future<bool> _rotateFullResyncDataset(CommunityStore store) async {
    final prefs = await SharedPreferences.getInstance();
    final id = prefs.getString(AppPrefsKeys.standaloneUsername) ?? '';
    try {
      await CommunityRebuild.rotateForFullResync(
        store,
        sourceNamespace: id.isEmpty ? '' : datasetKeyForOfficialId(id),
        onRotate: (tx, from, to) async {
          final result = await moveLocalCaptureDataset(
            db: tx,
            from: from ?? '',
            to: to,
          );
          if (result != CaptureDatasetMoveResult.moved) {
            throw _CaptureRotationStopped(result);
          }
        },
      );
      return true;
    } on _CaptureRotationStopped catch (error) {
      // Roll back only the sharing rotation. Personal full collection stays
      // in its original local dataset, with an explicit sharing-pending fact.
      await store.setMeta(
        'capture_preparation_failure_v1',
        jsonEncode({
          'code': 'capture_dataset_move_${error.result.name}',
          'at': isoUtc(DateTime.now()),
        }),
      );
      _log('개인 전체 동기화는 계속해요. 공유 준비를 다시 확인해야 해요.');
      return false;
    }
  }

  static Future<Map<String, String>> _detailStatusLabels(
    CommunityStore store, {
    Set<String>? ids,
  }) async {
    try {
      final ds = await store.localDatasetId();
      final rows = await store.db.rawQuery(
        'SELECT source_report_id, c_now_label FROM detail_status WHERE local_dataset_id=? ${ids == null ? '' : "AND source_report_id IN (${List.filled(ids.length, '?').join(',')})"}',
        [ds, ...?ids],
      );
      return {
        for (final r in rows)
          (r['source_report_id'] as String):
              (r['c_now_label'] as String? ?? ''),
      };
    } catch (_) {
      return {};
    }
  }

  /// 마지막 rebuild run 의 영구 실패 item → 실패 당시 목록 라벨. 개인 DB 의 run 상태에서 읽는다.
  /// 읽지 못하면 오류를 그대로 올린다(빈 값으로 덮지 않는다).
  static Future<Map<String, String>> _permanentFailLabels({
    Set<String>? ids,
  }) async {
    final personal = await LocalDbService.db;
    final generation = await PersonalRebuildState.generation(personal);
    if (generation == null) return {};
    final job = await PersonalRebuildState.readLatestJobInGeneration(
      personal,
      generation,
    );
    if (job == null) return {};
    final run = job['run_id']! as String;
    final failed = ids == null
        ? await PersonalRebuildState.failedPermanentIds(personal, run)
        : [
            for (final e in (await PersonalRebuildState.readItems(
              personal,
              run,
              ids,
            )).entries)
              if (e.value['state'] == 'failed_permanent') e.key,
          ];
    final items = await PersonalRebuildState.readItems(personal, run, failed);
    return {
      for (final e in items.entries)
        e.key: e.value['last_list_label'] as String? ?? '',
    };
  }

  /// 목록 item 의 C_NOW 라벨 (detail_status 비교용).
  static String listLabelForTest(Map<String, dynamic> item) => _listLabel(item);

  static String _listLabel(Map<String, dynamic> item) {
    try {
      return titleFieldsFromListItem(item)['상태'] ?? '';
    } catch (_) {
      return '';
    }
  }

  // ── 「끝난 신고까지 모두 확인」과 기본 멈춤 기준 ──────────
  //
  // 목록은 최신순이다(standalone_api_service.fetchReportList — 연도 구간도 최신 연도 먼저).
  // 기본값(체크 안 함)은 한 페이지가 모두 「폰에 있고 폰 상태와 같은 끝난 신고」이고,
  // 그 페이지가 폰에 처리 중으로 남은 가장 오래된 신고의 신고일보다 더 오래된 구간이면
  // 그 페이지를 마치고 멈춘다. 알림으로 도는 목록 읽기도 같은 기준을 쓴다.
  // 폰에 신고가 하나도 없는 처음 동기화는 아래 첫 조건(폰에 있음)이 늘 거짓이라 끝까지 읽는다.

  static const _isoDateAtStart = r'^(\d{4})[-./](\d{2})[-./](\d{2})';
  static const _compactDateAtStart = r'^(\d{4})(\d{2})(\d{2})';
  static final _isoDatePattern = RegExp(_isoDateAtStart);
  static final _compactDatePattern = RegExp(_compactDateAtStart);

  /// 폰·목록의 신고일을 같은 `YYYY-MM-DD`로 맞춘다.
  ///
  /// 실제 저장 경로는 둘 다 `C_DATE`의 첫 토큰이다(목록: standalone_parser.dart:158·165,
  /// 상세: :575-576). 앱용 상세의 `cDate`는 safepeople_adapter.dart:35-65가
  /// `YYYY-MM-DD`(시각이 있으면 `YYYY-MM-DD HH:mm`)로 바꾸고, 포털 `C_DATE`는
  /// `yyyy-MM-dd HH:mm`이다(official-app-read-api.md:53). 그래도 옛 행·가져오기 자료가
  /// 점·슬래시·8자리 형식을 쓸 수 있으므로 같은 함수로 맞춰 비교한다.
  /// 읽을 수 없으면 null — 멈춤 판단을 하지 않는다.
  static String? _normalizeReportDate(Object? value) {
    final text = (value ?? '').toString().trim();
    if (text.isEmpty) return null;
    final match =
        _isoDatePattern.firstMatch(text) ?? _compactDatePattern.firstMatch(text);
    if (match == null) return null;
    final month = int.tryParse(match.group(2)!);
    final day = int.tryParse(match.group(3)!);
    if (month == null ||
        day == null ||
        month < 1 ||
        month > 12 ||
        day < 1 ||
        day > 31) {
      return null;
    }
    return '${match.group(1)}-${match.group(2)}-${match.group(3)}';
  }

  /// 연도 한정([listYears]) 목록 읽기에서 멈춤을 보류할 재캡처 대기 ID만 남긴다.
  /// 로컬 DB의 `신고일` 연도가 명확히 [listYears] 밖인 ID만 제외하고,
  /// 로컬 DB에 없거나 신고일을 읽을 수 없는 ID는 보수적으로 유지한다.
  static Future<Set<String>> _retryIdsForListYears(
    Set<String> retryIds,
    Set<int> listYears,
  ) async {
    if (retryIds.isEmpty) return <String>{};
    final db = await LocalDbService.db;
    final idList = retryIds.toList();
    final reportDates = <String, Object?>{};
    const chunk = 400;
    for (var start = 0; start < idList.length; start += chunk) {
      final end = start + chunk > idList.length ? idList.length : start + chunk;
      final part = idList.sublist(start, end);
      final rows = await db.rawQuery(
        'SELECT ID, 신고일 FROM reports '
        'WHERE ID IN (${List.filled(part.length, '?').join(',')})',
        part,
      );
      for (final row in rows) {
        reportDates[row['ID'].toString()] = row['신고일'];
      }
    }
    final filtered = <String>{};
    for (final id in retryIds) {
      final normalized = _normalizeReportDate(reportDates[id]);
      if (normalized == null) {
        filtered.add(id);
        continue;
      }
      final year = int.tryParse(normalized.substring(0, 4));
      if (year == null || listYears.contains(year)) {
        filtered.add(id);
      }
    }
    return filtered;
  }

  /// 폰에 처리 중(종결여부 != 'Y')으로 남은 신고 가운데 가장 오래된 신고일.
  /// 날짜를 읽을 수 없는 행이 하나라도 있으면 [hasUnreadableDate]가 참 —
  /// 그 실행에서는 멈추지 않고 끝까지 읽는다(이른 멈춤으로 놓치지 않게).
  static Future<({bool hasUnreadableDate, String? oldest})>
  _oldestInProgressReportDate() async {
    final db = await LocalDbService.db;
    final rows = await db.query(
      'reports',
      columns: ['신고일'],
      where: "IFNULL(종결여부,'N') != 'Y'",
    );
    String? oldest;
    for (final row in rows) {
      final date = _normalizeReportDate(row['신고일']);
      if (date == null) return (hasUnreadableDate: true, oldest: null);
      if (oldest == null || date.compareTo(oldest) < 0) oldest = date;
    }
    return (hasUnreadableDate: false, oldest: oldest);
  }

  static Future<
    Map<
      String,
      ({String status, String finished, String supplementOpen, bool hasRaw})
    >
  >
  _localStopStates(List<Map<String, dynamic>> items) async {
    final ids = [
      for (final item in items)
        if ((item['C_NO']?.toString() ?? '').isNotEmpty)
          item['C_NO'].toString(),
    ];
    if (ids.isEmpty) return {};
    final db = await LocalDbService.db;
    final states =
        <
          String,
          ({String status, String finished, String supplementOpen, bool hasRaw})
        >{};
    const chunk = 400;
    for (var start = 0; start < ids.length; start += chunk) {
      final end = start + chunk > ids.length ? ids.length : start + chunk;
      final part = ids.sublist(start, end);
      final rows = await db.rawQuery(
        "SELECT r.ID, r.상태, r.종결여부, r.보완_미응답, "
        "EXISTS(SELECT 1 FROM report_detail_raw d WHERE d.ID = r.ID) AS has_raw "
        "FROM reports r WHERE r.ID IN (${List.filled(part.length, '?').join(',')})",
        part,
      );
      for (final row in rows) {
        states[row['ID'].toString()] = (
          status: row['상태']?.toString() ?? '',
          finished: row['종결여부']?.toString() ?? '',
          supplementOpen: row['보완_미응답']?.toString() ?? '',
          hasRaw: (row['has_raw'] as num?)?.toInt() == 1,
        );
      }
    }
    return states;
  }

  static String? _oldestListDate(List<Map<String, dynamic>> items) {
    String? oldest;
    for (final item in items) {
      final date = _normalizeReportDate(item['C_DATE']);
      // 날짜를 읽지 못한 항목이 있으면 구간을 판단할 수 없으므로 멈추지 않는다.
      if (date == null) return null;
      if (oldest == null || date.compareTo(oldest) < 0) oldest = date;
    }
    return oldest;
  }

  /// 이 페이지를 다 읽은 뒤 기본 멈춤 기준에 맞는가.
  static Future<bool> _shouldStopAfterFinishedPage({
    required CommunityStore store,
    required List<Map<String, dynamic>> items,
    required Set<String> captureRetryIds,
    required bool hasUnreadableInProgressDate,
    required String? oldestInProgressDate,
  }) async {
    if (items.isEmpty) return false;
    // 폰에 날짜를 읽을 수 없는 처리 중 신고가 있으면 그 신고의 구간을 알 수 없다.
    if (hasUnreadableInProgressDate) return false;
    final oldestPageDate = _oldestListDate(items);
    if (oldestPageDate == null) return false;
    // 처리 중인 신고의 날짜를 아직 지나지 않았으면(더 최신 구간) 멈추지 않는다.
    if (oldestInProgressDate != null &&
        oldestPageDate.compareTo(oldestInProgressDate) >= 0) {
      return false;
    }
    final ids = {
      for (final item in items)
        if ((item['C_NO']?.toString() ?? '').isNotEmpty)
          item['C_NO'].toString(),
    };
    final detailLabels = await _detailStatusLabels(store, ids: ids);
    final local = await _localStopStates(items);
    for (final item in items) {
      final id = item['C_NO']?.toString() ?? '';
      final row = local[id];
      if (row == null) return false; // 폰에 없는 신고 → 이번에 저장해야 한다.
      final listLabel = _listLabel(item);
      if (row.finished != 'Y') return false; // 진행 중 신고 → 이번에 갱신해야 한다.
      if (listLabel != row.status) return false; // 서버 상태가 바뀌었다.
      // 상세가 없거나, 보완 미응답·재캡처 의도·상세 라벨 차이처럼 다시 받아야 하는
      // 신고가 이 페이지에 있으면 멈추지 않는다. 아래 페이지에 있어도 재캡처 의도는
      // 목록 순회에서 아직 만나지 못했으면 위에서 멈춤을 막는다.
      if (shouldRefetchListItem(
        inPersonalDetail: true,
        listLabel: listLabel,
        detailStatusLabel: detailLabels[id],
        closed: row.finished,
        supplementOpen: row.supplementOpen,
        hasPersonalDetailRaw: row.hasRaw,
        personalStatusLabel: row.status,
        rebuildFailedPermanent: false,
        failedListLabel: null,
        inCaptureRetry: captureRetryIds.contains(id),
      )) {
        return false;
      }
    }
    return true;
  }

  /// 상세 1건: parse 직후·_augmentRatingCause 전에 capture →
  /// 개인 저장 → markPersonalSave. 단건·증분·rebuild 가 같은 함수를 쓴다.
  ///
  /// [detail] 은 상세 응답의 `result`(파서 입력 — 지금처럼 result 이다).
  /// [envelope] 은 저장용 상세 원본(응답 전체). 있으면 같은 시점에 정규 직렬화해
  /// [upsertReport] 와 같은 트랜잭션에서 원본 표에 저장하고, 원본 파일도 쓴다
  /// (서버 detail_pipeline.build_detail_result + reports_repo._save_one 과 같은 시점, 명세 1-3).
  /// 파일 쓰기 실패는 DB 저장을 막지 않고 로그만 남긴다(명세 1-4).
  ///
  /// capture 가 실패하면 그 신고의 upsert 를 하지 않는다([DetailFailed] throw,
  /// 호출자는 오류로 집계하고 계속한다). 한 실행에서 연속 3회 실패하면
  /// [CaptureStoreUnavailable] 을 던져 동기화를 멈춘다.
  static Future<SavedDetail> captureAndSaveDetail({
    required String cNo,
    required Map<String, dynamic> item,
    required Map<String, dynamic> detail,
    Map<String, dynamic>? envelope,
    String rawSource = 'crawl',
    Directory? rawFileDir,
    required String trigger,
    String? rebuildRunId,
    required CaptureTracker tracker,
    required CommunityStore? communityStore,
    required File retryFile,
    required String projectNamespace,
    LocalCaptureDraft localDraft = const LocalCaptureDraft.none(),
    bool Function()? isCancelled,
  }) async {
    void checkCancel() {
      if (isCancelled?.call() == true) throw const QueryCancelled();
    }

    checkCancel();
    await SyncOperationAdmission.checkOwnership();
    if (localDraft.hasKnownGrant && communityStore == null) {
      throw CaptureStoreUnavailable('local_capture_store_unavailable');
    }
    // 응답을 해석하는 단계(응답 값만 읽는다). 여기서 나는 형식·형 변환 오류는 앱이 이 응답을
    // 읽지 못한 것이다 — 원인 형식 이름만 담아 OfficialResponseUnreadable 로 드러낸다.
    // 앱용 응답 계약 불일치(NativeCompatibilityException)는 이미 고유 형식이라 그대로 둔다.
    final Report parsed;
    final String ev;
    final String cat;
    final String raw;
    try {
      parsed = parseJsonToReport(
        item,
        detail,
        nativeSupplementCompletion: nativeSupplementCompletionFromEnvelope(
          envelope,
        ),
        supplementFiles: supplementAttachmentFiles(envelope),
      );
      ev = entryValueFromDetail(item, detail);
      cat = categoryFromDetail(parsed, ev);
      // 본문 원문(서버와 같은 정규화) — 중복 해시·변경 판정이 서버와 같아진다
      raw = normalizeRawPayloadText(rawContentOf(detail));
    } on FormatException {
      throw const OfficialResponseUnreadable('FormatException');
    } on TypeError {
      throw const OfficialResponseUnreadable('TypeError');
    }
    var report = parsed;

    // 주정차 사진 촬영 시각(서버 상세 저장과 같은 시점·규칙) — capture 전에 준비한다: fine_estimate 입력이
    // local_statistics.dart 와 같은 사진 촬영 시각을 쓰려면 capture() 전에 알아야 한다. 이번에 새로
    // 못 읽었으면(주정차가 아니거나 이미 읽어 둠) 직전 저장값을 그대로 쓴다.
    checkCancel();
    final photo = await MaintenanceService.prefetchForSave(
      report.id,
      cat,
      ev,
      report.attachedPhotos,
    );
    final photoForEstimate = photo != null
        ? (first: photo.first, last: photo.last)
        : await LocalDbService.getStoredPhotoCapture(report.id);

    // 공유 DTO(v1 payload)는 사유 보강 이전의 report 로 만든다 — 기준 버전과 같은 입력. 보강한 값은 개인 저장과
    // v2 보조 필드(rawFields)에만 쓴다.
    final dtoReport = report;
    // 별점이 있는 신고 한정으로 사유 추가 fetch (인증 불필요 별도 API)
    var augmented = (report: report, lookup: RatingLookup.failed);
    try {
      augmented = await _augmentRatingCause(report);
    } catch (error) {
      if (!isOfficialIosItemFailure(error)) rethrow;
      emitOfficialFailure(error);
    }
    checkCancel();
    report = augmented.report;

    checkCancel();
    ({bool isNew, bool changed, int syncedAt}) saved;
    // 상세 원본: 응답 envelope 을 정규 직렬화해 신고 행과 같은 트랜잭션에서 저장한다.
    // 준비 실패는 원본 저장만 건너뛰고 신고 저장은 계속한다(조용히 버리지 않고 로그).
    RawDetailUpsert? rawDetail;
    Map<String, dynamic>? rawSanitized;
    if (envelope != null) {
      try {
        final prepared = prepareRawDetail(envelope);
        rawSanitized = prepared.sanitized;
        rawDetail = RawDetailUpsert(
          zlib: compressRawDetail(prepared.canonical),
          sha256: prepared.sha256,
          size: prepared.canonical.length,
          fetchedAt: formatRawFetchedAt(DateTime.now()),
          source: rawSource,
        );
      } catch (e) {
        emitLog('원문 저장을 준비하지 못했지만 신고 저장은 계속해요. ($cNo): $e');
        rawDetail = null;
        rawSanitized = null;
      }
    }

    final existingRawFields =
        await LocalDbService.readReparseBase(report.id) ?? <String, Object?>{};
    final rawFields = <String, Object?>{...existingRawFields};
    for (final entry in <String, Object?>{
      '신고명': report.name,
      '신고일': report.date,
      '상태': report.result,
      'entry_value': ev,
      'ssnpc_cd': report.ssnpcCd,
      'ssnpc_type': report.ssnpcType,
    }.entries) {
      if (entry.value != null && entry.value != '') {
        rawFields[entry.key] = entry.value;
      }
    }
    if (augmented.lookup == RatingLookup.found ||
        augmented.lookup == RatingLookup.confirmedNone) {
      rawFields.addAll({
        '별점': report.rating,
        '별점사유': report.ratingCause,
        '만족도조사여부': report.pollStatus,
      });
    } else {
      if (report.rating != null) rawFields['별점'] = report.rating;
      if (report.pollStatus == '참여 완료' || rawFields['만족도조사여부'] != '참여 완료') {
        rawFields['만족도조사여부'] = report.pollStatus;
      }
    }
    rawFields['사진_첫촬영'] = photoForEstimate.first;
    rawFields['사진_끝촬영'] = photoForEstimate.last;
    if (photo != null) rawFields['사진_촬영수'] = photo.count;
    CaptureResult? cap;
    var revokedDuringCapture = false;
    // This file is a PRIVATE fetch/save retry intent, never a grant/proof or a
    // queue producer. A read/write failure remains an observable local error.
    await recordCaptureIntent(retryFile, cNo);
    if (localDraft.hasKnownGrant) {
      final adapterInput = buildReportAdapterInput(
        dtoReport,
        ev,
        category: cat,
        photoFirstCapture: photoForEstimate.first,
        photoLastCapture: photoForEstimate.last,
      );
      checkCancel();
      try {
        await localDraft.recoverPrior(cNo);
        cap = await capture(
          adapterInput,
          scope: localDraft.scope!,
          sourceReportId: cNo,
          trigger: trigger,
          rebuildRunId: rebuildRunId,
          store: communityStore,
          rawDetailSnapshot: await rawSnapshotIfReady(
            communityStore,
            rawDetail,
            rawFields,
          ),
          beforeWrite: (tx) =>
              SyncOperationAdmission.checkOwnership(executor: tx),
        );
      } on LocalDraftRevoked catch (error) {
        // Shared-only transition; the same private response is still saved.
        // 원 근거의 철회·교체만 원 결정(정해짐)이다. 보류(소유·연결값 모순)는 정해지지 않았다.
        cap = null;
        revokedDuringCapture = revocationSettlesSharing(error);
      } catch (_) {
        if (tracker.recordFailure()) {
          throw CaptureStoreUnavailable(
            'community_store_unavailable: $cNo (연속 ${tracker.consecutiveFailures}회 저장 실패)',
          );
        }
        throw DetailFailed('community_capture_failed: $cNo');
      }
    }

    final captured = cap;
    final captureWitness =
        captured?.eventId == null || captured?.localDatasetId == null
        ? null
        : (
            localDatasetId: captured!.localDatasetId!,
            eventId: captured.eventId!,
          );
    await localDraft.requirePersonalScope();
    try {
      saved = await SyncOperationAdmission.protectWrite(
        () => LocalDbService.upsertReport(
          report,
          cat,
          ev,
          rawContent: raw,
          ratingLookup: augmented.lookup,
          photoCapture: photo,
          ssnpcCd: report.ssnpcCd,
          ssnpcType: report.ssnpcType,
          rawDetail: rawDetail,
          captureCommitWitness: captureWitness,
        ),
      );
    } catch (e) {
      // 개인 저장 실패: 재조회 의도(retry)는 남겨 다음 실행이 이 신고를 다시 읽게 한다.
      await markPersonalSave(cap?.eventId, false, store: communityStore);
      rethrow;
    }
    var sharingPending = false;
    if (cap?.eventId != null) {
      try {
        await markPersonalSave(cap!.eventId, true, store: communityStore);
      } catch (error) {
        // 개인 저장은 끝났고 공유 관측의 '개인 저장됨' 표시만 못 남겼다. 공유는 다시
        // 해야 하므로 대기로 돌려주고(재시도 의도는 지우지 않는다), 원래 오류의 종류를
        // 진단에 남긴다(닫힌 형, 메시지·경로 0).
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.channel,
          RuntimeDiagStage.error,
          code: 'personal_save_mark_failed',
          error: error,
        );
        sharingPending = true;
        emitLog('신고는 휴대폰에 저장했어요. 공유 저장 확인은 다시 시도해야 해요.');
      }
    }
    // This is the REAL observed private status after the personal commit. It
    // is not a shared journal/receipt or a substitute for rebuild save proof.
    if (communityStore != null) {
      await communityStore.transaction((tx) async {
        await SyncOperationAdmission.checkOwnership(executor: tx);
        await tx.insert('detail_status', {
          'local_dataset_id': await communityStore.localDatasetId(tx),
          'source_report_id': cNo,
          'c_now_label': report.result,
          'observed_at': isoUtc(DateTime.now()),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });
    }
    // 원본 파일(사람이 보는 사본): DB 저장을 막지 않는다. 실패하면 로그만 남긴다(명세 1-4).
    // 안전하지 않은 ID 면 쓰지 않고 진단만 기록한다(서버 write_raw_file 과 같음).
    if (rawSanitized != null) {
      try {
        final written = await writeRawDetailFile(
          cNo,
          rawSanitized,
          dir: rawFileDir,
        );
        if (written == null) {
          emitLog('신고번호가 안전하지 않아 원문 파일 저장을 건너뛰었어요. ($cNo)');
        }
      } catch (e) {
        emitLog('원문 파일을 저장하지 못했지만 신고 저장은 그대로예요. ($cNo): $e');
      }
    }
    // 개인 저장 완료 뒤에 깨운다. pending 상태에서 먼저 돌면 업로더가 보낼 행을 찾지 못할 수 있다.
    if (localDraft.hasKnownGrant && cap != null) _wakeCollectionUpload();
    // 재시도 의도는 개인 저장이 끝나고 공유 쪽도 끝났을 때만 지운다: 공유 관측을
    // 만들었거나, 연동 안 함·철회가 원 결정으로 정해졌을 때. 판정 서비스가 없거나(개인만
    // 돈 실행 포함) 판정을 읽지 못한 실행은 공유 재시도 의도를 남긴다 — 이미 연동 중인
    // 폰에서 그 신고의 공유 관측을 다시 만드는 길이 이 의도뿐이다(수집 job은 grant당 한 번).
    // 알려진 grant로 저장하려 했으면 그 저장의 결과(관측 만듦·철회 확인)로만 정한다 —
    // 저장 중 보류(소유·연결값 모순)로 끝났으면 정해지지 않았다.
    final sharingDone = localDraft.hasKnownGrant
        ? cap != null || revokedDuringCapture
        : localDraft.sharingSettled;
    if (rawDetail != null && !sharingPending && sharingDone) {
      await CaptureRetryStore.removeIntent(retryFile, cNo);
    }
    tracker.recordSuccess();
    // 반환 Report(알림·상세 화면이 DB 를 다시 읽지 않고 쓰는 값)에도 추정·오타 보정 판정 맥락을 채운다 —
    // 통계·업로드와 같은 입력(접수 메뉴·분류·사진 촬영 시각)이어야 같은 금액이 나온다.
    report = report.copyWith(
      entryValue: ev,
      category: cat,
      photoFirstCapture: photoForEstimate.first,
      photoLastCapture: photoForEstimate.last,
    );
    return SavedDetail(
      report: report,
      entryValue: ev,
      category: cat,
      saved: saved,
      capture: cap,
      sharingPending: sharingPending,
      rawReady: rawDetail != null,
    );
  }

  static Future<void> _touchRebuildProgress(String runId) =>
      SyncOperationAdmission.protectWrite(() async {
        final personal = await LocalDbService.db;
        await personal.transaction(
          (tx) => PersonalRebuildState.updateJob(tx, runId, {
            'updated_at': isoUtc(DateTime.now()),
          }),
        );
      });

  /// 항목 결과와 개인 commit 증거를 개인 tx 한 번에 남긴다. 증거는 같은 tx 에서 읽은 개인 행·상세 원본의
  /// 해시다(원 개인 세대에 묶여 물리 경로는 쓰지 않는다). 상세 저장과는 별도 tx 라 저장 뒤·기록 전에 끊기면
  /// 미체크 항목으로 남아 다시 받는다.
  static Future<void> _markRebuildItem(
    String runId,
    String cNo,
    String state,
    String? error,
  ) => SyncOperationAdmission.protectWrite(() async {
    final personal = await LocalDbService.db;
    await personal.transaction((tx) async {
      final generation = await PersonalRebuildState.generation(tx);
      if (generation == null) throw StateError('rebuild_generation_missing');
      final proof = state == 'fetched'
          ? {
              'run_id': runId,
              'generation': generation,
              ...await readRebuildPersonalCommit(tx, cNo),
            }
          : null;
      await PersonalRebuildState.updateItem(tx, runId, cNo, (item) {
        final attempts = (item['attempts'] as num).toInt() + 1;
        return {
          ...item,
          'state': state,
          'attempts': attempts,
          'last_error': error,
          'proof': ?proof,
        };
      });
      await PersonalRebuildState.updateJob(tx, runId, {
        'updated_at': isoUtc(DateTime.now()),
      });
    });
  });

  static Future<RebuildDetailFailure> _markRebuildItemFailed(
    String runId,
    String cNo,
    String listLabel,
    Object error, {
    required int previousConsecutiveFailures,
    required bool loginRequired,
  }) => SyncOperationAdmission.protectWrite(() async {
    final personal = await LocalDbService.db;
    return personal.transaction((tx) async {
      final item = await PersonalRebuildState.readItem(tx, runId, cNo);
      if (item == null) throw StateError('rebuild_item_checkpoint_missing');
      final attempts = (item['attempts'] as num).toInt() + 1;
      final failure = rebuildDetailFailureAfterAttempt(
        error,
        attempts: attempts,
        previousConsecutiveFailures: previousConsecutiveFailures,
        loginRequired: loginRequired,
      );
      await PersonalRebuildState.updateItem(
        tx,
        runId,
        cNo,
        (current) => {
          ...current,
          'state': failure.state,
          'attempts': attempts,
          'last_error': '$error',
          if (failure.state == 'failed_permanent') 'last_list_label': listLabel,
        },
      );
      await PersonalRebuildState.updateJob(tx, runId, {
        'updated_at': isoUtc(DateTime.now()),
        if (failure.pause) ...{
          'state': RebuildStates.paused,
          'last_error': rebuildDetailRetryLimitReason,
        },
      });
      return failure;
    });
  });

  /// 신규/처리변경 신고 emit:
  ///   1. flutter.pending_crawl_changes SharedPref 에 누적 (main.dart 카드 시트 트리거)
  ///   2. 20건 이하면 개별 heads-up, 21건 이상이면 총건수 알림 한 건
  ///   3. changesEmitted Stream 신호 → ReportProvider 가 nonce 갱신
  static Future<void> emitChanges(List<Map<String, dynamic>> changes) async {
    if (changes.isEmpty) return;

    // 기존 pending 데이터에 누적 (main.dart 가 처리 전이면 함께 노출)
    await PendingChangesStore.append(changes);

    if (changes.length > 20) {
      try {
        await _methodChannel.invokeMethod('showNotification', {
          'title': '🔔 신고 변경',
          'body': '신고 ${changes.length}건이 바뀌었어요',
          'nav_tab': 4,
          'nav_subtab': 1,
          'event_type': 'crawl_changes',
        });
      } catch (_) {}
      if (!_changesEmittedController.isClosed) {
        _changesEmittedController.add(null);
      }
      return;
    }

    for (final r in changes) {
      final notificationKind = r['notification_kind']?.toString() ?? 'report';
      if (notificationKind == 'duplicate') {
        final title = r['title']?.toString() ?? '🧩 중복 신고 변경';
        final body = r['body']?.toString() ?? '';
        try {
          await _methodChannel.invokeMethod('showNotification', {
            'title': title,
            'body': body,
            'nav_tab': 4,
            'nav_subtab': 1,
            'event_type': 'crawl_changes',
            'payload_json': jsonEncode(r),
          });
        } catch (_) {}
        continue;
      }

      final changeType = r['change_type']?.toString() ?? '';
      final name = (r['신고명'] ?? '신고').toString();
      final reportNo = (r['신고번호'] ?? '').toString();
      final status = (r['처리상태'] ?? '').toString();
      final agency = changeMapAgencyDisplay(r);
      final fine = (r['범칙금_과태료'] ?? '').toString();

      final lines = <String>[];
      if (reportNo.isNotEmpty) lines.add('신고번호: $reportNo');
      if (status.isNotEmpty) lines.add('처리상태: $status');
      if (agency.isNotEmpty) lines.add('처리기관: $agency');
      if (fine.isNotEmpty && fine != 'null' && fine != '미확인') {
        lines.add('범칙금/과태료: $fine');
      }
      final title = switch (changeType) {
        ChangeType.newReport => '🆕 신규 신고 — $name',
        ChangeType.individualConfirm => '✅ 개별 동기화 — $name',
        _ => '🔄 처리 변경 — $name',
      };
      try {
        await _methodChannel.invokeMethod('showNotification', {
          'title': title,
          'body': lines.join('\n'),
          'nav_tab': 4,
          'nav_subtab': 1,
          'event_type': 'crawl_changes',
          'payload_json': jsonEncode(r),
        });
      } catch (_) {
        // MainActivity 미준비 등 — 무시
      }
    }

    if (!_changesEmittedController.isClosed) {
      _changesEmittedController.add(null);
    }
  }

  /// 서버 reports_repo 와 같은 기준: 새 신고면 '신규', 저장으로 바뀌었으면(추적 열·category·entry_value·원문) 변경.
  /// 처리상태까지 바뀌었으면 '처리변경', 그 밖의 변경(과태료·답변 내용 등)은 서버와 같은 '변경'.
  static void _trackChange(
    Map<String, String>? snap,
    Report r,
    ({bool isNew, bool changed, int syncedAt}) saved,
  ) {
    if (snap == null || saved.isNew) {
      _lastChanges.add(
        reportToChangeMap(r, ChangeType.newReport, syncedAt: saved.syncedAt),
      );
    } else if (saved.changed) {
      _lastChanges.add(
        reportToChangeMap(
          r,
          snap['처리상태'] != r.status
              ? ChangeType.statusChanged
              : ChangeType.contentChanged,
          syncedAt: saved.syncedAt,
        ),
      );
    }
  }

  /// 서버 crawl_state_store._report_change_sort_key 와 같은 순서: synced_at 있는 것 먼저(최신순), 없으면 답변일, 그다음 신고번호.
  static void _sortReportChanges(List<Map<String, dynamic>> changes) {
    int keyRank(Map<String, dynamic> c) =>
        (int.tryParse('${c['synced_at'] ?? ''}') ?? -1) >= 0 ? 1 : 0;
    changes.sort((a, b) {
      final ra = keyRank(a), rb = keyRank(b);
      if (ra != rb) return rb.compareTo(ra);
      final pa = ra == 1 ? (int.tryParse('${a['synced_at']}') ?? 0) : 0;
      final pb = rb == 1 ? (int.tryParse('${b['synced_at']}') ?? 0) : 0;
      if (pa != pb) return pb.compareTo(pa);
      if (ra == 0) {
        final da = '${a['답변일'] ?? ''}', db = '${b['답변일'] ?? ''}';
        if (da != db) return db.compareTo(da);
      }
      return '${b['신고번호'] ?? ''}'.compareTo('${a['신고번호'] ?? ''}');
    });
  }

  /// Report 객체를 Report.fromJson 키 형식의 Map 으로 변환 + change_type 부여.
  /// pending_crawl_changes / notification history / bottom sheet 에서 공통 사용.
  static Map<String, dynamic> reportToChangeMap(
    Report r,
    String changeType, {
    int? syncedAt,
  }) {
    // 서버 crawl_state_store.save_crawl_changes 와 같은 보완 판정·필드
    final supplementOpen = r.supplementOpen;
    final changeReason = (supplementOpen || r.status.trim() == '보완요청')
        ? 'supplement'
        : 'report';
    return {
      'notification_kind': 'report',
      'change_type': changeType,
      'change_reason': changeReason,
      'supplement_open': supplementOpen,
      'supplement_count': r.supplementCount,
      '보완횟수': r.supplementCount,
      '보완_미응답': supplementOpen ? 'Y' : 'N',
      '보완_요청자': r.supplementRequester,
      '보완_요청일시': r.supplementRequestedAt,
      '보완_완료일시': r.supplementCompletedAt,
      '보완_요청_내용': r.supplementRequest,
      '보완_신고자_의견': r.supplementOpinion,
      'ID': r.id,
      '신고번호': r.reportNumber,
      '신고명': r.name,
      '신고일': r.date,
      '답변일': r.responseDate,
      '처리기관': r.agency,
      // 알림·상세 시트가 registry 로 현행 기관명을 풀 수 있게 원문 코드도 싣는다(2026-10-18).
      '처리기관코드': r.agencyCode,
      '담당자': r.manager,
      '처리상태': r.status,
      '범칙금_과태료': r.fineInfo,
      '벌점': r.penaltyPoints,
      '차량번호': r.carNumber,
      'ssnpc_cd': r.ssnpcCd,
      'ssnpc_type': r.ssnpcType,
      'entry_value': r.entryValue,
      '사진_첫촬영': r.photoFirstCapture,
      '사진_끝촬영': r.photoLastCapture,
      '위반법규': r.law,
      '위반장소': r.location,
      '발생일자': r.occurrenceDate,
      '발생시각': r.occurrenceTime,
      '신고내용': r.reportContent,
      '처리내용': r.processContent,
      '첨부사진': r.attachedPhotos,
      '첨부파일': r.attachedFiles,
      '보완_첨부사진': r.supplementPhotos,
      '보완_첨부파일': r.supplementFiles,
      '지도': r.mapImage,
      '만족도조사여부': r.pollStatus,
      '종결여부': r.processingFinish,
      'category': r.category,
      'synced_at': syncedAt ?? r.syncedAt,
    };
  }

  /// 별점이 부여된 신고에 한해 별점사유를 추가 fetch.
  /// 안전신문고 만족도 조회는 로그인 ID가 아니라 휴대폰번호가 필요하다.
  /// fetch 실패해도 별점 자체는 보존, ratingCause만 빈 채로 남김.
  /// (auto_sync_service에서도 호출 → public)
  static Future<({Report report, RatingLookup lookup})> augmentRatingCause(
    Report report,
  ) => _augmentRatingCause(report);

  static Future<({Report report, RatingLookup lookup})> _augmentRatingCause(
    Report report,
  ) async {
    if (report.rating == null || report.rating! <= 0) {
      return (report: report, lookup: RatingLookup.notTried);
    }
    final prefs = await SharedPreferences.getInstance();
    final phone = (prefs.getString(AppPrefsKeys.standalonePhoneNumber) ?? '')
        .replaceAll(RegExp(r'[^0-9]'), '');
    if (phone.isEmpty) return (report: report, lookup: RatingLookup.failed);
    final result = await StandaloneApiService.fetchSatisfaction(
      report.reportNumber,
      phone,
    );
    if (result.score == null) {
      return (
        report: report,
        lookup: result.confirmed
            ? RatingLookup.confirmedNone
            : RatingLookup.failed,
      );
    }
    return (
      report: report.copyWith(
        rating: result.score! > 0 ? result.score : report.rating,
        ratingCause: result.cause,
      ),
      lookup: RatingLookup.found,
    );
  }

  static Future<void> _saveSyncTime() async {
    // 원천은 DB 의 last_sync 하나.
    await LocalDbService.setMeta('last_sync', DateTime.now().toIso8601String());
  }

  static Future<String?> getLastSyncTime() async {
    return LocalDbService.getMeta('last_sync');
  }

  /// 목록을 끝까지 성공적으로 읽어 받을 것을 모두 받은 뒤에만 '1'이 된다.
  /// 없거나 '0'이면 다음 기본 동기화는 멈추지 않고 끝까지 읽는다.
  @visibleForTesting
  static const fullListCompletedKey = 'sync_full_list_completed';

  static Future<bool> _isFullListCompleted() async {
    try {
      return await LocalDbService.getMeta(fullListCompletedKey) == '1';
    } catch (_) {
      // 읽지 못하면 끝까지 읽는 쪽이 안전하다.
      return false;
    }
  }

  static Future<void> _markFullListCompleted() async {
    try {
      await LocalDbService.setMeta(fullListCompletedKey, '1');
    } catch (_) {
      // 쓰지 못하면 표시가 없어 다음에 다시 끝까지 읽는다(놓치지 않는 쪽).
    }
  }

  /// 실패·중단을 다음 실행에 알린다. 지우지 못하면 예외로 끝내 다음 실행이 다시 시도한다.
  static Future<void> _clearFullListCompleted() =>
      LocalDbService.deleteMeta(fullListCompletedKey);

  /// 멈춤을 요청한다. 진행 중인 요청 하나가 끝나면 루프가 빠져나가고, 그때 [isRunning] 이 false 가 된다.
  static void stop() {
    if (_running || _fgsRefCount > 0) _stopRequested = true;
  }
}

/// 상세 1건의 저장 결과 (capture+개인 저장 — 단건·증분·rebuild 공용).
class SavedDetail {
  SavedDetail({
    required this.report,
    required this.entryValue,
    required this.category,
    required this.saved,
    this.capture,
    this.sharingPending = false,
    this.rawReady = false,
  });

  final Report report;
  final String entryValue;
  final String category;
  final ({bool isNew, bool changed, int syncedAt}) saved;
  final CaptureResult? capture;
  final bool sharingPending;
  final bool rawReady;
}

/// 건너뛴 상세 (오류 집계 후 계속). 인증 오류·CaptureStoreUnavailable 은 그대로 던진다.
class DetailFailed implements Exception {
  DetailFailed(this.message);
  final String message;
  @override
  String toString() => message;
}

class _CaptureRotationStopped implements Exception {
  const _CaptureRotationStopped(this.result);
  final CaptureDatasetMoveResult result;
}
