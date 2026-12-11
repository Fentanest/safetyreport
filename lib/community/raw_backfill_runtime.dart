import 'auth/shared_scope_assessment.dart' show SharingWorkAdmission;
import '../services/official_ios_failure.dart';
import '../services/native_work_scheduler.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:workmanager/workmanager.dart';
import '../models/app_mode.dart';
import '../services/community_auth_service.dart';
import '../services/app_prefs_keys.dart';
import '../services/community_auth_config.dart';
import '../services/attachment_policy.dart';
import '../services/db_optimize.dart';
import '../services/local_db_service.dart';
import '../services/photo_capture_time.dart';
import '../services/maintenance_service.dart';
import '../services/standalone_api_service.dart';
import '../services/standalone_auth_service.dart';
import '../services/standalone_auto_sync_service.dart';
import '../services/sync_engine.dart';
import '../services/sync_inventory.dart';
import '../services/sync_operation_admission.dart';
import 'backfill_errors.dart';
import 'backfill_failure.dart';
import 'backfill_progress.dart';
import 'backfill_store.dart';
import 'capture/capture_retry_store.dart';
import 'capture/community_capture.dart';
import 'capture/original_observation_scope.dart';
import 'capture/raw_capture_source.dart';
import 'capture/raw_ingest.dart';
import 'capture/report_adapter.dart';
import 'capture/supplement_recapture.dart' show reportFromStoredSnapshot;
import 'community_store.dart';
import 'diagnostics/runtime_diagnostics.dart';
import 'raw_backfill.dart';
import 'raw_backfill_unstick.dart';
import 'sharing/sharing_assembly.dart' show collectionCaptureJudge;
import 'sharing/sharing_status.dart';
import 'update_requirement.dart';
import 'upload_hooks.dart';
import 'upload_pause.dart';
import 'upload/share_upload_service.dart';
import 'upload/community_schedule.dart' show reserveCommunityUploadWake;
import 'ownership/upload_gate.dart';
import 'v3/normal_observation.dart';
import 'v3/normal_personal_commit.dart';
import 'v3/wire.dart' show v3Hash, v3SourceKey;
import 'v3/persistence.dart';

const _manualLoginKey = rawLoginManualKey;

/// 보류만 남은 run 을 다음 보류 시각에 깨우는 1회 작업(WorkManager). 디스패처가 업로드 작업과 같은 경로로 처리한다.
const String rawBackfillWakeTaskName = 'community-raw-backfill-wake';
const String rawBackfillWakeUniqueName = 'community-raw-backfill-wake-v1';
const _loginPausesKey = 'raw_login_pauses';
const _scopeKeys = [
  'contributor_fingerprint',
  'dataset_key',
  'consent_grant_id',
  'connection_id',
  'writer_epoch',
];

/// Runs [RawBackfill] in short, resumable slices.
///
/// - The per-report state lives in `raw_backfill_items`; `meta.raw_backfill` only holds a summary.
/// - Nothing is scheduled once the run is `done`. A run with only holds wakes itself at the earliest
///   hold time (timer in the app, a one-off WorkManager job in the background); the timer is
///   re-planned after every slice from the marker, never left ticking.
/// - Upload pause (server maintenance) and the required-version lock stop the run entirely.
/// - `personal_sync` is taken only around the local personal-DB writes (see [RawBackfillRuntimeBackend.local]),
///   never across the official-site requests, so a user's sync is not told `sync_busy` for minutes.
/// wake() 결과. 호출자가 "아무것도 하지 않음"을 구분할 수 있다.
enum WakeResult {
  /// run을 예약했다.
  scheduled,

  /// 보관된 진입이 없어(start 전이거나 stop 뒤) 예약하지 않았다.
  noEntry,
}

/// start()가 보관하는 진입 한 덩어리. 저장소·게이트 확인·공유 판정을 함께 들고 있어
/// "저장소는 있는데 공유 판정은 없는" 상태가 생기지 않는다.
typedef _HeldEntry = ({
  CommunityStore store,
  Future<bool> Function() verify,
  SharingStatusService sharing,
});

class RawBackfillRuntime {
  static Timer? _timer;
  static bool _running = false;
  static int _generation = 0;

  /// start()가 받은 진입(저장소·게이트 확인·공유 판정)을 한 덩어리로 보관한다.
  ///
  /// 새 전역 holder가 아니다: start가 받은 인자를 wake()가 다시 쓰려고 들고 있는
  /// 비공개 보관이며, 읽는 곳은 이 파일뿐이다. 수명: start에서 넣고 stop에서 비운다.
  /// 공유 판정은 모든 진입에서 필수 인자라 보관값에도 빠질 수 없다.
  static _HeldEntry? _entry;

  /// Bumped whenever the marker changes; the progress card reloads on it instead of polling.
  static final changed = ValueNotifier<int>(0);

  /// How long one slice may run before yielding to the user's own work.
  @visibleForTesting
  static Duration foregroundSlice = const Duration(seconds: 20);
  @visibleForTesting
  static Duration backgroundSlice = const Duration(minutes: 4);

  static Future<void> start(
    CommunityStore store,
    Future<bool> Function() verify, {
    required SharingStatusService sharing,
  }) async {
    _entry = (store: store, verify: verify, sharing: sharing);
    final admission = await SharingWorkAdmission.read(store);
    if (admission != null) await _unstick(store, admission);
    if (admission == null || !await _v2Ready(store)) {
      _cancelTimer();
      return;
    }
    unawaited(
      run(
        store: store,
        verify: verify,
        sharing: sharing,
      ).catchError(_reportRunError),
    );
  }

  static void stop() {
    _generation++;
    _entry = null;
    _cancelTimer();
  }

  /// 예약·깨우기로 띄운 run 의 오류를 버리지 않고 Flutter 오류 보고로 낸다
  /// (기다리는 호출자가 없는 run 이라 여기서 드러낸다).
  static Map<String, dynamic>? _reportRunError(Object error, StackTrace stack) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stack,
        library: 'raw_backfill_runtime',
        context: ErrorDescription('while running raw backfill'),
      ),
    );
    return null;
  }

  static void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
  }

  /// 2-3: 새 버전 첫 실행에 한 번 멈춘 run 을 푼다(완료 표시가 있으면 아무것도 하지 않는다).
  static Future<void> _unstick(CommunityStore store, SharingWorkAdmission admission) async {
    try {
      if (await unstickRawBackfill(store, current: admission.current) != null) changed.value++;
    } catch (_) {}
  }

  /// 시험에서 WorkManager 대신 쓴다(보류 깨우기 1회 작업의 지연).
  @visibleForTesting
  static Future<void> Function(Duration delay)? scheduleWakeForTest;

  /// 보류만 남은 run 을 다음 보류 시각에 깨운다(앱이 닫혀 있어도). 같은 이름이면 새 시각으로 바꾼다.
  /// 예약 실패는 삼키지 않는다: 호출자([run])가 기록하고 다시 던진다.
  static Future<void> _scheduleHoldWake(Duration delay) async {
    final hook = scheduleWakeForTest;
    if (hook != null) {
      await hook(delay);
      return;
    }
    await const NativeWorkScheduler().registerOneOffTask(
      rawBackfillWakeUniqueName,
      rawBackfillWakeTaskName,
      initialDelay: delay,
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingWorkPolicy.replace,
    );
  }

  /// 중지가 풀렸거나(점검 끝) 잠금이 풀렸을 때 포그라운드 run 을 바로 깨운다.
  /// typed 결과: 예약했으면 scheduled, 보관된 진입이 없으면(start 전·stop 뒤) noEntry.
  static WakeResult wake() {
    final entry = _entry;
    if (entry == null) return WakeResult.noEntry;
    _cancelTimer();
    unawaited(
      run(
        store: entry.store,
        verify: entry.verify,
        sharing: entry.sharing,
      ).catchError(_reportRunError),
    );
    return WakeResult.scheduled;
  }

  static Future<bool> _v2Ready(CommunityStore store) async {
    try {
      final text = await store.meta('ingest_status');
      return text != null &&
          rawV2Ready((jsonDecode(text) as Map).cast<String, Object?>());
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>?> status([
    CommunityStore? store,
    bool forDisplay = false,
  ]) async {
    final s = store ?? _entry?.store ?? await CommunityStore.open();
    final text = await s.meta('raw_backfill');
    if (text == null) return null;
    try {
      final marker = (jsonDecode(text) as Map).cast<String, dynamic>();
      if (forDisplay) await _attachWaitingHoldState(s, marker);
      return marker;
    } catch (_) {
      return null;
    }
  }

  /// 화면 분류용 값(대기/실패 hold, 가장 이른 대기 시각)을 지금 DB 에서 계산해 붙인다.
  /// 저장 marker 계약(stats 키 집합·meta 키)은 건드리지 않는다 — 돌려주는 사본에만 넣는다.
  static Future<void> _attachWaitingHoldState(
    CommunityStore store,
    Map<String, dynamic> marker,
  ) async {
    final stats = marker['stats'];
    try {
      final run = marker['run_id'];
      if (run is! String) return;
      final holds = stats is Map
          ? (stats['holds'] as num?)?.toInt() ?? 0
          : 0;
      if (holds <= 0) {
        marker.remove('next_hold_at');
        return;
      }
      final items = SqliteBackfillItems(store, () async {});
      final summary = await items.summary(run);
      if (stats is Map) {
        stats['waiting_holds'] = summary['waiting_holds'];
        stats['failed_holds'] = summary['failed_holds'];
      }
      final at = await items.nextWaitingHoldAt(run);
      if (at != null && at > 0) {
        marker['next_hold_at'] = at;
      } else {
        marker.remove('next_hold_at');
      }
    } catch (error) {
      marker.remove('next_hold_at');
      if (stats is Map) {
        stats.remove('waiting_holds');
        stats.remove('failed_holds');
      }
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: 'backfill_hold_display_failed',
        error: error,
      );
    }
  }

  /// 화면 전용 키를 storage 계약 밖으로 내보내지 않는다(진행 보고·저장 값 검증은
  /// 정해진 stats 키와 meta 키만 받는다).
  static Map<String, dynamic> _storedMarker(Map<String, dynamic> marker) {
    final out = Map<String, dynamic>.of(marker)..remove('next_hold_at');
    final stats = out['stats'];
    if (stats is Map) {
      out['stats'] = Map<String, dynamic>.from(stats)
        ..remove('waiting_holds')
        ..remove('failed_holds');
    }
    return out;
  }

  /// 보류와 업로드 확인 대기만 남은 run 을 다시 깨우는 가장 긴 간격(R1-3).
  static const holdsWaitingWake = Duration(minutes: 10);

  /// Delay until the next slice, or null when nothing needs to run by itself.
  @visibleForTesting
  static Future<Duration?> nextDelay(
    CommunityStore store,
    Map<String, dynamic>? marker, {
    bool yielded = false,
    DateTime? now,
  }) async {
    if (marker == null) return null;
    switch (marker['state']) {
      case 'done':
        return null;
      case 'paused':
        // Maintenance waits for the status that says "resumed" (the gate refresh wakes the run); the
        // resume-time check is the WorkManager job of UploadPause. No timer of its own here.
        if (marker['reason'] == 'maintenance') return null;
        final at = (marker['next_attempt_at'] as num? ?? 0).toDouble();
        final left = at - (now ?? DateTime.now()).millisecondsSinceEpoch / 1000;
        return Duration(seconds: left.ceil().clamp(5, 3600));
      case 'waiting_optimize':
        return const Duration(seconds: 30);
      case 'holds':
        // 보류만 남음: 가장 이른 보류 시각에 깨운다(15초 하한, 24시간 상한).
        // 보류 + 업로드 확인 대기(queued)만 남음(진행할 채우기 없음): 확인 결과는 업로더가 받아 오므로
        // 다음 깨움 = min(가장 이른 보류 시각, 10분) — 15초마다 WorkManager·status 를 돌리지 않는다(R1-3).
        final run = marker['run_id'] as String?;
        if (run == null) return null;
        final items = SqliteBackfillItems(store, () async {});
        final s = await items.summary(run);
        final at = await items.nextHoldAt(run);
        final waiting = s['unfinished']! > s['holds']!;
        if (s['pending']! > 0) return const Duration(seconds: 15);
        if (at == null) return waiting ? holdsWaitingWake : null;
        final left =
            at - (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
        final hold = Duration(seconds: left.clamp(15, 24 * 3600));
        return waiting && hold > holdsWaitingWake ? holdsWaitingWake : hold;
      case 'uploading':
        // 업로드 단계는 업로더가 영수증을 받기를 기다릴 뿐이다 — 15초마다 대기 항목을 훑지 않는다.
        return yielded
            ? const Duration(seconds: 3)
            : const Duration(seconds: 60);
      default:
        return yielded
            ? const Duration(seconds: 3)
            : const Duration(seconds: 15);
    }
  }

  static Future<void> _plan(
    CommunityStore store,
    Map<String, dynamic>? marker, {
    bool yielded = false,
  }) async {
    _cancelTimer();
    final delay = await nextDelay(store, marker, yielded: yielded);
    if (delay == null) return;
    // 다음 조각은 start()가 보관한 진입으로만 예약한다(start 전·stop 뒤에는 예약 0).
    final entry = _entry;
    if (entry == null) return;
    _timer = Timer(
      delay,
      () => unawaited(
        run(
          store: store,
          verify: entry.verify,
          sharing: entry.sharing,
        ).catchError(_reportRunError),
      ),
    );
  }

  static Future<void> retry({required SharingStatusService sharing}) async {
    final entry = _entry;
    final s = entry?.store ?? await CommunityStore.open();
    final admission = await SharingWorkAdmission.read(s);
    if (admission == null) return;
    await s.transaction((tx) async {
      if (await admission.current(tx)) await s.setMeta('raw_backfill_retry', 'true', tx);
    });
    await run(
      store: s,
      verify: entry?.verify ?? () async => false,
      sharing: sharing,
    );
  }

  /// Marker says "finished for this device state": same dataset and account, nothing asked for.
  static Future<bool> _alreadyDone(
    CommunityStore store,
    Map<String, dynamic>? marker,
  ) async {
    if (marker == null || marker['state'] != 'done') return false;
    if (await store.meta('raw_backfill_retry') == 'true') return false;
    final context = await store.activeContext();
    if (context == null) return false;
    return marker['local_dataset_id'] == await store.localDatasetId() &&
        marker['contributor_fingerprint'] ==
            context['contributor_fingerprint'] &&
        marker['dataset_key'] == context['dataset_key'];
  }

  static Future<Map<String, dynamic>?> run({
    required CommunityStore store,
    required Future<bool> Function() verify,
    bool background = false,
    required SharingStatusService sharing,
    Future<Map<String, dynamic>?> Function(
      Future<Map<String, dynamic>?> Function(),
    )? runProtected,
  }) async {
    final gate = sharing;
    if (_running) return null;
    final admission = await SharingWorkAdmission.read(store);
    if (admission == null) return null;
    await _unstick(store, admission);
    // Cheap local checks first: no network, no lease, no fresh gate when there is nothing to do.
    if (!await _v2Ready(store)) return null;
    final before = await status(store);
    if (await _alreadyDone(store, before)) {
      await BackfillProgress.report(store, background: background);
      return before;
    }
    if (before != null &&
        before['state'] == 'paused' &&
        before['reason'] == 'official_login_required' &&
        await store.meta(_manualLoginKey) != null) {
      // 공식 로그인이 거부되어 멈춘 상태: 수동 로그인으로 결과가 바뀔 때까지 공식 API 를 부르지 않는다.
      ReloginStatus? login;
      try {
        login = await StandaloneAuthService.lastReloginStatus();
      } catch (_) {}
      if (login?.needsManualLogin == true) {
        if (!background) await _plan(store, before);
        return null;
      }
      if (!await store.transaction((tx) async {
        if (!await admission.current(tx)) return false;
        await tx.delete('meta', where: 'key IN (?,?)', whereArgs: [_manualLoginKey, _loginPausesKey]);
        before['next_attempt_at'] = 0;
        await store.setMeta('raw_backfill', jsonEncode(before), tx);
        return true;
      })) {
        return null;
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (AppModeX.fromString(prefs.getString(AppPrefsKeys.appMode)) !=
            AppMode.standalone ||
        (prefs.getBool(AppPrefsKeys.standaloneDemoMode) ?? false)) {
      return null;
    }
    // 필수 버전 잠금(6절): 1회 전송을 하지 않는다(marker 는 그대로 — 업데이트 뒤 이어 간다).
    if ((await UpdateRequirement.load(prefs)).locked) {
      await BackfillProgress.report(store, background: background);
      return null;
    }
    // 공유 판정 비활성에서는 실행하지 않는다(verify=게이트 확인도 묻지 않음).
    // 판정을 읽지 못한 예외는 비활성으로 바꾸지 않고 호출자에게 그대로 낸다.
    if (!await gate.isSharingActive()) return null;
    if (_running || !await verify() || _running) return null;
    Future<Map<String, dynamic>?> admitted() => _runAdmitted(
      store, admission, gate, background: background,
    );
    return runProtected == null ? admitted() : runProtected(admitted);
  }

  static Future<Map<String, dynamic>?> _runAdmitted(
    CommunityStore store,
    SharingWorkAdmission admission,
    SharingStatusService gate, {
    required bool background,
  }) async {
    if (_running) return null;
    _running = true;
    final generation = _generation, owner = 'raw-backfill:${newUuidV4()}';
    Timer? heartbeat;
    Map<String, dynamic>? outcome;
    var yielded = false;
    ({Object error, StackTrace stack})? failure;
    // 보류 깨우기 예약 실패. 앱이 닫힌 동안 보류가 풀려도 아무도 깨우지 않게
    // 되므로, 기록하고 run 의 실패로 호출자에게 알린다(run 자체 실패가 먼저다).
    ({Object error, StackTrace stack})? wakeFailure;
    try {
      if (!await store.transaction((tx) async =>
          await admission.current(tx) &&
          await store.acquireLease('raw_backfill', owner, const Duration(minutes: 2), executor: tx))) {
        return null;
      }
      var leaseLost = false;
      heartbeat = Timer.periodic(const Duration(seconds: 20), (_) async {
        try {
          if (!await store.renewLease(
            'raw_backfill',
            owner,
            const Duration(minutes: 2),
          )) {
            leaseLost = true;
          }
        } catch (_) {
          leaseLost = true;
        }
      });
      final backend = RawBackfillRuntimeBackend(
        store,
        () => generation == _generation && !leaseLost,
        admission: admission,
        slice: background ? backgroundSlice : foregroundSlice,
        background: background,
        sharing: gate,
      );
      await BackfillProgress.countRun(store, background: background);
      final retry = await store.transaction((tx) async {
        if (!await admission.current(tx)) throw BackfillCancelled();
        final requested = await store.meta('raw_backfill_retry', tx) == 'true';
        if (requested) await tx.delete('meta', where: 'key=?', whereArgs: ['raw_backfill_retry']);
        return requested;
      });
      outcome = await RawBackfill(
        load: () => status(store),
        save: (marker, scope) async {
          if (!await backend.current(scope)) throw BackfillCancelled();
          await store.transaction((tx) async {
            if (!await admission.current(tx)) throw BackfillCancelled();
            await store.setMeta('raw_backfill', jsonEncode(_storedMarker(marker)), tx);
          });
          changed.value++;
        },
        backend: backend,
        items: SqliteBackfillItems(store, backend.check),
        shouldYield: backend.yieldRequested,
        maintenance: () async {
          final pause = await UploadPause.read(store);
          return pause == null ? null : {'wake_at': pause.wakeAt};
        },
      ).run(budget: 1000, retryHolds: retry);
      yielded = backend.yieldRequested();
      if (outcome != null && outcome['reason'] != 'official_login_required') {
        await store.transaction((tx) async {
          if (!await admission.current(tx)) throw BackfillCancelled();
          await tx.delete('meta', where: 'key IN (?,?)', whereArgs: [_manualLoginKey, _loginPausesKey]);
        });
      }
    } on BackfillCancelled {
      /* The persisted cursor resumes under the next valid scope. */
    } catch (error, stack) {
      // 끊긴 run 을 완료로 표시하지 않는다. 다음 조각 예약·진행 보고는 아래에서
      // 그대로 하고, 오류는 삼키지 않고 호출자에게 다시 던진다.
      failure = (error: error, stack: stack);
    } finally {
      heartbeat?.cancel();
      try {
        await store.releaseLease('raw_backfill', owner);
      } finally {
        _running = false;
      }
    }
    try {
      final latest = outcome ?? await status(store);
      if (generation == _generation && !background) {
        await _plan(store, latest, yielded: yielded);
      }
      if (latest?['state'] == 'holds') {
        try {
          final delay = await nextDelay(store, latest);
          if (delay != null) await _scheduleHoldWake(delay);
        } catch (error, stack) {
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.channel,
            RuntimeDiagStage.error,
            code: 'raw_backfill_wake_schedule_failed',
            error: error,
          );
          wakeFailure = (error: error, stack: stack);
        }
      }
      await BackfillProgress.report(store, background: background);
    } finally {
      final f = failure ?? wakeFailure;
      if (f != null) Error.throwWithStackTrace(f.error, f.stack);
    }
    return outcome;
  }
}

class _Slot<T> {
  _Slot(this.value);
  final T value;
}

/// Production adapter of [RawBackfill] (official site, personal DB, community store).
@visibleForTesting
class RawBackfillRuntimeBackend
    implements RawBackfillBackend, BatchedReceipts, BackfillFailureDetails {
  /// Replaced in tests: the satisfaction lookup (official site).
  static Future<({int? score, String cause, bool confirmed, bool exists})>
  Function(String reportNumber)?
  satisfactionForTest;

  /// Replaced in tests: the first list request (total count).
  static Future<int> Function()? totalCountForTest;

  /// Replaced in tests: the configured project namespace (the build's server URL hash).
  /// `run()` builds the backend itself, so a run-entry test sets the namespace here
  /// (same pattern as `SyncEngine.projectNamespaceForTest`).
  static String? projectNamespaceForTest;

  /// Replaced in tests: one official detail fetch (B step).
  static Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
  Function(String id)?
  fetchDetailForTest;

  /// Replaced in tests: the photo capture time reader for one URL.
  static Future<String?> Function(String url)? fetchCaptureTimeForTest;

  RawBackfillRuntimeBackend(
    this.store,
    this.allowed, {
    this.admission,
    required Duration slice,
    this.background = false,
    required this.sharing,
    String? projectNamespaceOverride,
  }) : namespace =
           projectNamespaceOverride ??
           projectNamespaceForTest ??
           projectNamespace(CommunityAuthConfig.fromEnvironment.supabaseUrl),
       sliceEnd = DateTime.now().add(slice);
  final String namespace;
  final CommunityStore store;
  final bool Function() allowed;
  final SharingWorkAdmission? admission;

  /// 공유 판정(필수). run()이 받은 것을 그대로 넘긴다.
  final SharingStatusService sharing;

  /// 슬라이스가 끝나면 항목 사이에서 양보한다([yieldRequested]). 항목·목록 요청 도중에는 끊지 않는다 —
  /// 중간에 끊으면 같은 목록·같은 항목을 처음부터 반복하며 공식 API 를 계속 부른다.
  final DateTime sliceEnd;

  /// 백그라운드 isolate 는 DB 최적화를 시작하지 않는다(기다리기만).
  final bool background;
  Map<String, dynamic>? activeScope;
  final _listItems = <String, Map<String, Object?>>{};

  /// B단계가 이번 run에서 고정 grant로 공식 상세를 새로 받아 저장한 신고 → 그 grant.
  /// 저장된 옛 원문에는 이 근거가 없다(새 grant로 옛 원문을 올리지 않는다).
  final _freshUnderGrant = <String, LocalCaptureOrigin>{};

  bool yieldRequested() => DateTime.now().isAfter(sliceEnd);

  Future<void> check() async {
    if (activeScope == null || !await current(activeScope!)) {
      throw BackfillCancelled();
    }
  }

  /// 보충은 "그 원문을 관측했던 원 grant와 지금 grant가 같을 때만" 재개한다.
  /// 값 대조는 전송 담당과 같은 helper(`sameGrantObservationScope`)로 한다.
  /// 판정·읽기 실패, 근거 없음(none/unavailable)은 `origin_unavailable`,
  /// helper 불일치는 `grant_changed`로 닫는다(항목은 hold, 완료로 치지 않는다).
  /// 고정된 origin을 돌려준다 — B단계가 fetch 전 이것을 고정하고 저장 직전에
  /// 재확인한다(받는 도중 바뀐 grant로 관측을 만들지 않는다, D212).
  /// 값 대조는 전송 담당과 같은 helper(`sameGrantObservationScope`)로 한다.
  /// 판정·읽기 실패, 근거 없음(none/unavailable)은 `origin_unavailable`,
  /// helper 불일치는 `grant_changed`로 닫는다(항목은 hold, 완료로 치지 않는다).
  Future<LocalCaptureOrigin> _fixedOrigin(SharingStatusService gate) async {
    LocalCaptureOrigin origin;
    try {
      origin = await gate.readLocalCaptureOrigin();
    } catch (_) {
      throw BackfillBlocked('origin_unavailable');
    }
    if (!origin.isKnownGrant) throw BackfillBlocked('origin_unavailable');
    final scope = activeScope;
    final same =
        scope != null &&
        sameGrantObservationScope(
          observation: {
            'local_dataset_id': origin.localDatasetId,
            'dataset_key': origin.datasetKey,
            'contributor_fingerprint': origin.contributorFingerprint,
            'consent_grant_id': origin.consentGrantId,
          },
          localDatasetId: scope['local_dataset_id'] as String? ?? '',
          context: {
            'dataset_key': scope['dataset_key'],
            'contributor_fingerprint': scope['contributor_fingerprint'],
            'consent_grant_id': scope['consent_grant_id'],
          },
        );
    if (!same) throw BackfillBlocked('grant_changed');
    return origin;
  }

  Future<void> pause() async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await check();
  }

  /// Local personal-DB writes run under a short `personal_sync` lease (and its ownership checks);
  /// network requests never do. A user sync in progress only delays this report: [BackfillPaused].
  Future<T> local<T>(Future<T> Function() body) async {
    final slot = await SyncOperationAdmission.run<_Slot<T>?>(
      () async => _Slot<T>(await body()),
      null,
      openStore: () async => store,
      stopRequested: () => !allowed(),
      validateScope: () async {
        if (activeScope != null && !await current(activeScope!)) {
          throw BackfillCancelled();
        }
      },
    );
    if (slot == null) throw BackfillPaused('sync_busy', retrySeconds: 60);
    return slot.value;
  }

  @override
  Future<Map<String, dynamic>?> scope() async {
    final ctx = await store.activeContext(),
        text = await store.meta('ingest_status');
    final status = text == null
        ? <String, Object?>{}
        : (jsonDecode(text) as Map).cast<String, Object?>();
    final consent = status['consent'];
    if (ctx == null ||
        !rawV2Ready(status) ||
        consent is! Map ||
        consent['grant_id'] != ctx['consent_grant_id']) {
      return null;
    }
    activeScope = {
      for (final k in _scopeKeys) k: ctx[k],
      'local_dataset_id': await store.localDatasetId(),
      'parser_target': mobileParserVersion,
    };
    return activeScope;
  }

  @override
  Future<bool> current(Map<String, dynamic> scope) async {
    if (!allowed() || LocalDbService.closeRequested ||
        (admission != null && !await admission!.current(store.db))) {
      return false;
    }
    final ctx = await store.activeContext();
    final statusText = await store.meta('ingest_status');
    if (statusText == null ||
        !rawV2Ready((jsonDecode(statusText) as Map).cast<String, Object?>())) {
      return false;
    }
    return ctx != null &&
        await store.localDatasetId() == scope['local_dataset_id'] &&
        _scopeKeys.every((k) => ctx[k] == scope[k]);
  }

  /// 일반 크롤·자동 동기화·사진 작업이 도는가. 시험에서 바꾼다.
  @visibleForTesting
  static bool Function() generalWorkRunning = () =>
      SyncEngine.isRunning ||
      StandaloneAutoSyncService.isRunning ||
      MaintenanceService.isRunning;

  /// 포그라운드에서 DB 최적화를 시작한다 — ReportProvider._startDbOptimizeIfNeeded 와 같은 인자(provider 의
  /// `_lastIsSyncing`/`_lastRebuildPending` 을 null 로 덮지 않는다). 시험에서 바꾼다.
  @visibleForTesting
  static void Function() optimizeStarter = () {
    // 최적화의 재파싱 관측도 이 isolate의 수집 판정으로 남긴다(D235).
    unawaited(() async {
      await DbOptimize.maybeStart(
        sharing: await collectionCaptureJudge(),
        isSyncing: () =>
            SyncEngine.isRunning || StandaloneAutoSyncService.isRunning,
        rebuildPending: () async => SyncEngine.rebuildBlocks != null
            ? await SyncEngine.rebuildBlocks!()
            : false,
      );
    }());
  };

  @override
  Future<bool> optimizationReady() async {
    // 일반 크롤·자동 동기화·사진 작업과 동시에 돌지 않는다(PC·계획 7-2).
    if (generalWorkRunning()) return false;
    if (DbOptimize.isRunning || DbOptimize.blocksSync) return false;
    // 보류만 남은 최적화(재시도 시각 대기)는 준비 완료로 본다.
    final holdsOnly = DbOptimize.holdsOnly(await DbOptimize.readMeta());
    if (!holdsOnly && await DbOptimize.needsRun()) {
      // 백그라운드 isolate 에서는 시작하지 않는다(포그라운드와 동시에 전체 최적화가 돌 수 있다).
      if (!background) optimizeStarter();
      return false;
    }
    return true;
  }

  /// 공식 로그인 거부(수동 로그인 필요)면 수동 로그인까지 멈추고, 그 외에는 5분부터 두 배씩(최대 1시간) 물러난다.
  Future<BackfillPaused> _loginPause() async {
    ReloginStatus? login;
    try {
      login = await StandaloneAuthService.lastReloginStatus();
    } catch (_) {}
    return store.transaction((tx) async {
      if (admission != null && !await admission!.current(tx)) throw BackfillCancelled();
      if (login?.needsManualLogin == true) {
        await store.setMeta(_manualLoginKey, '1', tx);
        return BackfillPaused('official_login_required', retrySeconds: 3600);
      }
      final count = (int.tryParse(await store.meta(_loginPausesKey, tx) ?? '0') ?? 0) + 1;
      await store.setMeta(_loginPausesKey, '$count', tx);
      final seconds = math.min(3600, 300 * (1 << math.min(count - 1, 6)));
      return BackfillPaused('official_login_required', retrySeconds: seconds);
    });
  }

  // ── A: list inventory ─────────────────────────────────────────────────────

  @override
  Future<Map<String, dynamic>> inventory() async {
    try {
      await check();
      final total =
          await (totalCountForTest ?? StandaloneApiService.fetchTotalCount)();
      await pause();
      final inventory = ListInventory(total);
      final ids = <String>[], eligible = <String>[];
      const page = StandaloneApiService.officialListPageLimit;
      for (var start = 1; start <= total; start += page) {
        await check();
        final end = (start + page - 1).clamp(1, total);
        final rows = inventory.addPage(
          await StandaloneApiService.fetchReportList(
            startRow: start,
            endRow: end,
          ),
          start,
          end,
        );
        for (final row in rows) {
          final id = row['C_NO'].toString();
          ids.add(id);
          // D528: 지도 공개 적격(답변 완료)만이 아니라 전 상태 신고가 백업 대상이다.
          eligible.add(id);
          // Only the keys the detail parser reads from a list row.
          _listItems[id] = {
            for (final k in [
              'C_NO',
              'C_A_TITLE',
              'C_DATE',
              'STSFDG_SCORE',
              'STTEMNT_NO',
              'C_NOW',
            ])
              if (row[k] != null) k: row[k],
          };
        }
        await pause();
      }
      await _rememberMissingListItems();
      return {
        'list_ok': inventory.listComplete,
        'ids': ids,
        'eligible_ids': eligible,
      };
    } catch (e) {
      if (e is BackfillCancelled || e is BackfillPaused) rethrow;
      if (isOfficialIosFailure(e)) {
        // 목록 실패로 낮추지 않고 이유(정해진 안내)와 함께 멈춘다.
        throw BackfillPaused(
          'network',
          notice: officialFailureMessage(e, fallback: ''),
          officialFailureKind: officialIosFailureKind(e),
        );
      }
      // The first request (total count) is inside this guard too: a failure is retried with the
      // pause back-off, and a login problem pauses as "official login required".
      if (DbOptimize.classifyFetchError(e) == 'auth') {
        throw await _loginPause();
      }
      return {'list_ok': false, 'ids': <String>[], 'eligible_ids': <String>[]};
    }
  }

  /// List rows of reports that are not on the phone are kept (bounded, in the item database) so a
  /// restart can still build their detail record from the real list values.
  Future<void> _rememberMissingListItems() async {
    final local = (await localIds()).toSet();
    final scopeId = activeScope!['local_dataset_id'];
    await check();
    await store.transaction((tx) async {
      final batch = tx.batch();
      for (final e in _listItems.entries) {
        if (local.contains(e.key)) continue;
        batch.insert('raw_backfill_supplements', {
          'local_dataset_id': scopeId,
          'report_id': e.key,
          'kind': 'list',
          'status': jsonEncode(e.value),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
  }

  @override
  Future<List<String>> localIds() async =>
      (await (await LocalDbService.db).query(
        'reports',
        columns: ['ID'],
      )).map((r) => r['ID'].toString()).toList();
  @override
  Future<List<String>> eligibleIds() async =>
      (await (await LocalDbService.db).query(
        'reports',
        columns: ['ID'],
      )).map((r) => r['ID'].toString()).toList();

  // ── supplement markers ────────────────────────────────────────────────────

  Future<String?> _marker(String kind, String id) async {
    final rows = await store.db.query(
      'raw_backfill_supplements',
      columns: ['status'],
      where: 'local_dataset_id=? AND report_id=? AND kind=?',
      whereArgs: [activeScope!['local_dataset_id'], id, kind],
    );
    return rows.isEmpty ? null : rows.first['status'] as String?;
  }

  Future<void> _mark(String kind, String id, String status) async {
    await check();
    await store.db.insert('raw_backfill_supplements', {
      'local_dataset_id': activeScope!['local_dataset_id'],
      'report_id': id,
      'kind': kind,
      'status': status,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// The list row for the detail parser: this run's inventory, the remembered row, the stored
  /// report (as the optimizer's re-parse does), or — last resort — only the id.
  Future<Map<String, dynamic>> _listItem(
    String id,
    Map<String, Object?>? row,
  ) async {
    final live = _listItems[id];
    if (live != null) return {...live, 'C_NO': id};
    if (row != null) {
      return {
        'C_NO': id,
        'C_A_TITLE': row['신고명'],
        'C_DATE': row['신고일'],
        'STTEMNT_NO': row['신고번호'],
        'STSFDG_SCORE': row['별점'],
      };
    }
    final kept = await _marker('list', id);
    if (kept != null) {
      try {
        return {
          ...(jsonDecode(kept) as Map).cast<String, dynamic>(),
          'C_NO': id,
        };
      } catch (_) {}
    }
    return {'C_NO': id};
  }

  // ── B/C: one report ───────────────────────────────────────────────────────

  @override
  Future<Map<String, dynamic>> prepare(String id) async {
    await check();
    final gate = sharing;
    // 받기 시작할 때의 grant를 고정한다(D212). B단계가 저장 직전에 재확인한다.
    final fixed = await _fixedOrigin(gate);
    final deleted = await store.db.rawQuery(
      "SELECT 1 FROM source_journal WHERE source_report_id=? AND dataset_key IS ? AND contributor_fingerprint IS ? AND blocked_reason IN ('deleted_by_user','deleted','blocked:deleted') LIMIT 1",
      [
        id,
        activeScope!['dataset_key'],
        activeScope!['contributor_fingerprint'],
      ],
    );
    if (deleted.isNotEmpty) throw BackfillBlocked('deleted');
    var row = await LocalDbService.readReparseBase(id);
    var filled = 0, unfilled = 0;
    String? photoUnavailable;
    var loaded = await loadStoredRawSnapshot(id);
    final snapshot = loaded.snapshot;
    if (row == null || snapshot == null) {
      // B: the report (or its raw body) is missing/damaged. One normal detail save creates the
      // single raw event of this report; enqueue() adopts it instead of issuing a second one.
      try {
        final ({Map<String, dynamic> result, Map<String, dynamic> envelope})
        fetched;
        try {
          fetched =
              await (fetchDetailForTest ??
                  StandaloneApiService.fetchReportDetail)(id);
        } on FormatException {
          // 응답이 JSON 이 아님(점검 화면 등) — 공식 사이트의 일시 문제(D1, 신고별 연속 5번이면 보류).
          throw BackfillTransient('no_result');
        } on TypeError {
          throw BackfillTransient('no_result');
        }
        if (fetched.envelope['result'] is! Map) {
          // 상세 응답에 result 가 없다 — 공식 사이트의 일시 문제로 본다(신고 횟수에 넣지 않는다).
          throw BackfillTransient('no_result');
        }
        await pause();
        final session = await SyncEngine.openCommunitySession();
        final listItem = await _listItem(id, row);
        // 저장 직전 원 grant 재확인(D212): 받는 도중 바뀌었으면(철회·재동의)
        // 공유 발급 0. 개인 저장은 B단계 뒤의 기존 경로 그대로.
        final rechecked = await gate.recheckLocalCaptureOrigin(
          fixed,
          executor: store.db,
        );
        if (rechecked.kind == LocalCaptureOriginKind.unavailable) {
          throw BackfillBlocked('origin_unavailable');
        }
        if (!rechecked.isKnownGrant) throw BackfillBlocked('grant_changed');
        await local(
          () => SyncEngine.captureAndSaveDetail(
            cNo: id,
            item: listItem,
            detail: {...fetched.result, 'C_NO': id},
            envelope: fetched.envelope,
            rawSource: 'raw_backfill',
            trigger: 'raw_backfill',
            tracker: CaptureTracker(),
            communityStore: store,
            retryFile: session.retryFile,
            projectNamespace: session.projectNamespace,
            // 상세 저장은 개인 저장만 한다(공유 범위 없음). 이 신고의 공유 이벤트는
            // 아래 enqueue가 고정 grant로 한 번만 만든다.
            isCancelled: () => !allowed(),
          ),
        );
        await check();
        // 이번 run에서 고정 grant로 새로 받았다는 근거(enqueue가 값으로 대조한다).
        _freshUnderGrant[id] = fixed;
        filled++;
        row = await LocalDbService.readReparseBase(id);
        loaded = await loadStoredRawSnapshot(id);
      } catch (e) {
        if (e is BackfillCancelled || e is BackfillPaused) rethrow;
        final kind = DbOptimize.classifyFetchError(e);
        if (kind == 'auth') throw await _loginPause();
        if (kind == 'permanent') {
          return {'raw_unavailable': true, 'filled': 0, 'unfilled': 1};
        }
        rethrow;
      }
    }
    if (row == null) throw StateError('missing_report');
    if (loaded.snapshot == null) {
      return {
        'raw_unavailable': true,
        'raw_state': loaded.state.name,
        'filled': filled,
        'unfilled': 1,
      };
    }
    // D528: 비완료(처리 중·취하·이송·보완요청·기타)도 원문 백필 대상이다.
    // 적격 여부는 로컬 메타일 뿐 백필 차단 사유가 아니다.

    // C: run-level 실패는 현재 신고에서 중단한다. item-level만 종류를 기록하고 계속한다.
    // 앞서 저장한 원본·성공한 부가 값은 그대로 두며, 실패한 값을 unavailable로 낮추지 않는다.
    if (row['만족도조사여부'] == '참여 완료' &&
        (row['별점'] == null || (row['별점사유'] ?? '') == '') &&
        await _marker('rating', id) == null) {
      var outcome = 'unavailable';
      try {
        final number = (row['신고번호'] ?? '').toString();
        final score =
            await (satisfactionForTest ??
                StandaloneApiService.fetchSatisfactionStatus)(number);
        await pause();
        if (score.confirmed) {
          final cause = score.cause.trim();
          if (score.score != null || cause.isNotEmpty) {
            await local(() async {
              await (await LocalDbService.db).update(
                'reports',
                {
                  if (score.score != null) '별점': score.score,
                  if (cause.isNotEmpty) '별점사유': cause,
                },
                where: 'ID=?',
                whereArgs: [id],
              );
              LocalDbService.invalidateCaches();
            });
            outcome = 'success';
            filled++;
          } else {
            outcome = 'none';
            unfilled++;
          }
          row = await LocalDbService.readReparseBase(id) ?? row;
        } else {
          unfilled++;
        }
      } catch (e) {
        if (e is BackfillCancelled) rethrow;
        if (e is BackfillPaused && e.reason == 'sync_busy') rethrow;
        if (stopsOfficialIosRun(e)) rethrow;
        if (isOfficialIosItemFailure(e)) {
          SyncEngine.emitOfficialFailure(e);
          outcome = 'failure:${officialIosFailureKind(e)}';
        }
        unfilled++;
      }
      await _mark('rating', id, outcome);
    }
    final photoRow = row!;
    final photos = (photoRow['첨부사진'] ?? '').toString();
    if (photoUrls(photos).isNotEmpty &&
        photoRow['사진_촬영수'] == null &&
        await _marker('photo', id) == null) {
      var outcome = 'unavailable';
      if (attachmentsExpired((photoRow['신고일'] ?? '').toString())) {
        unfilled++;
        photoUnavailable = 'expired';
      } else {
        try {
          final photo = await collectPhotoCapture(
            photos,
            fetch: (url) async {
              await check();
              final value = await (fetchCaptureTimeForTest ??
                  fetchCaptureTime)(url);
              await pause();
              return value;
            },
          );
          if (photo == null) {
            unfilled++;
          } else {
            await local(
              () => LocalDbService.setPhotoCapture(
                id,
                photo,
                attachedPhotos: photos,
              ),
            );
            if (photo.count > 0) {
              outcome = 'success';
              filled++;
            } else {
              outcome = 'none';
              unfilled++;
              photoUnavailable = 'no_exif';
            }
          }
        } catch (e) {
          if (e is BackfillCancelled) rethrow;
          if (e is BackfillPaused && e.reason == 'sync_busy') rethrow;
          if (stopsOfficialIosRun(e)) rethrow;
          if (isOfficialIosItemFailure(e)) {
            SyncEngine.emitOfficialFailure(e);
            outcome = 'failure:${officialIosFailureKind(e)}';
          }
          unfilled++;
        }
      }
      await _mark('photo', id, outcome);
    }
    await check();
    return {
      'eligible': true,
      'raw_unavailable': false,
      'raw_state': 'ready',
      'filled': filled,
      'unfilled': unfilled,
      'photo_unavailable': photoUnavailable,
    };
  }

  @override
  Future<String?> enqueue(String id, String run) async {
    await check();
    final gate = sharing;
    // 이 항목을 보낼 grant를 지금 고정한다. 아래 capture는 이 고정값으로 만든 scope로
    // 저장해, 저장 트랜잭션 안에서 고정 grant와 다시 대조한다(그 사이 바뀌면 발급 0).
    final fixed = await _fixedOrigin(gate);
    final row = await LocalDbService.readReparseBase(id);
    if (row == null) throw StateError('missing_report');
    final loaded = await loadStoredRawSnapshot(id);
    final snapshot = loaded.snapshot;
    if (snapshot == null) throw BackfillBlocked('raw_${loaded.state.name}');
    final report = reportFromStoredSnapshot(id, row, snapshot);
    final input = buildReportAdapterInput(
      report,
      (row['entry_value'] ?? '').toString(),
      photoFirstCapture: row['사진_첫촬영'] as String?,
      photoLastCapture: row['사진_끝촬영'] as String?,
    );
    final expected = rawWithObservation(snapshot, buildPayload(input));
    // A previous attempt (or the detail save of step B, which labels itself plain `raw_backfill`)
    // may already have issued this report's event: adopt it, never issue a second one.
    final prior = await store.db.query(
      'source_journal',
      columns: [
        'event_id',
        'ack_status',
        'capture_trigger',
        'raw_event_json',
        'project_namespace',
      ],
      where:
          "source_report_id=? AND capture_trigger IN ('raw_backfill', ?) AND raw_event_json IS NOT NULL AND consent_grant_id=? AND local_dataset_id=? AND connection_id=? AND writer_epoch=?",
      whereArgs: [
        id,
        'raw_backfill:$run',
        activeScope!['consent_grant_id'],
        activeScope!['local_dataset_id'],
        activeScope!['connection_id'],
        activeScope!['writer_epoch'],
      ],
      orderBy: 'source_revision DESC',
      limit: 1,
    );
    if (prior.isNotEmpty &&
        prior.first['project_namespace'] == namespace &&
        jsonEncode(
              rawContentKey(
                jsonDecode(prior.first['raw_event_json'] as String) as Map,
              ),
            ) ==
            jsonEncode(rawContentKey(expected))) {
      final previous = prior.first['event_id'] as String;
      final box = await store.db.query(
        'outbox',
        columns: ['state'],
        where: 'event_id=?',
        whereArgs: [previous],
      );
      if (await store.meta('raw_receipt:$previous') == 'stored' ||
          (prior.first['ack_status'] == null &&
              box.isNotEmpty &&
              [
                'pending',
                'retry_wait',
                'in_flight',
                'auth_required',
              ].contains(box.first['state']))) {
        if (prior.first['capture_trigger'] == 'raw_backfill') {
          await store.db.update(
            'source_journal',
            {'capture_trigger': 'raw_backfill:$run'},
            where: 'event_id=?',
            whereArgs: [previous],
          );
        }
        return previous;
      }
    }
    // 근거 없는 stored raw는 새 grant로 강제 enqueue하지 않는다: 같은 grant의
    // 기존 관측·요청이 있을 때만(채택·보충·receipt 복구) 진행하고, 없으면 막는다.
    // 값 대조는 전송 담당과 같은 helper로 한다. 새 grant의 자료는 D206 전체
    // 동기화의 새 관측으로만 만든다.
    {
      final scope = activeScope!;
      final latest = await store.db.rawQuery(
        'SELECT local_dataset_id, dataset_key, contributor_fingerprint, consent_grant_id FROM source_journal WHERE source_report_id=? ORDER BY source_revision DESC LIMIT 1',
        [id],
      );
      final evidenced =
          latest.isNotEmpty &&
          sameGrantObservationScope(
            observation: latest.first,
            localDatasetId: scope['local_dataset_id'] as String? ?? '',
            context: {
              'dataset_key': scope['dataset_key'],
              'contributor_fingerprint': scope['contributor_fingerprint'],
              'consent_grant_id': scope['consent_grant_id'],
            },
          );
      final fresh = _freshUnderGrant[id];
      final freshSame =
          fresh != null &&
          fresh.consentGrantId == fixed.consentGrantId &&
          fresh.localDatasetId == fixed.localDatasetId &&
          fresh.datasetKey == fixed.datasetKey &&
          fresh.revocationRevision == fixed.revocationRevision;
      if (!evidenced && !freshSame) {
        throw BackfillBlocked('no_prior_observation');
      }
    }
    final result = await local(() async {
      // 저장할 scope를 읽어 고정한 grant와 값으로 대조한다. capture의 발급
      // 트랜잭션은 이 scope가 그대로인지 다시 확인하므로, 고정 뒤 grant가
      // 바뀌었으면 새 grant로 발급되지 않는다(그 사이 창 없음).
      final scope = await UploadScope.read(
        projectNamespace: namespace,
        store: store,
      );
      final scopeSame = sameGrantObservationScope(
        observation: {
          'local_dataset_id': scope.localDatasetId,
          'dataset_key': scope.context['dataset_key'],
          'contributor_fingerprint': scope.context['contributor_fingerprint'],
          'consent_grant_id': scope.context['consent_grant_id'],
        },
        localDatasetId: fixed.localDatasetId ?? '',
        context: {
          'dataset_key': fixed.datasetKey,
          'contributor_fingerprint':
              fixed.contributorFingerprint ?? fixed.ownerId,
          'consent_grant_id': fixed.consentGrantId,
        },
      );
      if (!scopeSame) throw BackfillBlocked('grant_changed');
      return capture(
        input,
        scope: scope,
        sourceReportId: id,
        trigger: 'raw_backfill',
        store: store,
        rawDetailSnapshot: snapshot,
        force: true,
        beforeWrite: (tx) async {
          await SyncOperationAdmission.checkOwnership(executor: tx);
          // 발급 트랜잭션 안에서 고정한 원본을 다시 대조한다: 고정 뒤 철회·재동의가
          // 기록됐으면 이 트랜잭션은 아무것도 쓰지 않고 끝난다.
          final now = await gate.recheckLocalCaptureOrigin(fixed, executor: tx);
          if (now.kind == LocalCaptureOriginKind.unavailable) {
            throw BackfillBlocked('origin_unavailable');
          }
          if (!now.isKnownGrant) throw BackfillBlocked('grant_changed');
        },
      );
    });
    await check();
    if (result.eventId == null) {
      // D528: 비완료 상태는 더 이상 'not_eligible' 차단 사유가 아니다. 이벤트가
      // 없으면 사용자가 지운 신고뿐이므로 그때만 제외로 기록한다.
      final gone = await store.db.rawQuery(
        "SELECT 1 FROM source_journal WHERE source_report_id=? AND blocked_reason='deleted_by_user' LIMIT 1",
        [id],
      );
      if (gone.isNotEmpty) throw BackfillBlocked('deleted');
      return null;
    }
    await store.db.update(
      'source_journal',
      {'capture_trigger': 'raw_backfill:$run'},
      where: 'event_id=?',
      whereArgs: [result.eventId],
    );
    await markPersonalSave(result.eventId, true, store: store);
    return result.eventId;
  }

  /// event_id -> 영수증 판정. [prefetchReceipts] 가 채우고 [receipt] 가 한 번 쓰고 비운다.
  final _receipts = <String, String>{};

  /// 업로드 단계의 대기 항목 영수증을 쿼리 3개(메타·저널·outbox)로 한꺼번에 읽는다 — 항목마다 3~4개를 돌리지 않는다.
  @override
  Future<void> prefetchReceipts(Iterable<String> events) async {
    _receipts.clear();
    final ids = events.toSet().toList();
    if (ids.isEmpty) return;
    await check();
    for (var i = 0; i < ids.length; i += 400) {
      await check();
      final part = ids.sublist(i, math.min(ids.length, i + 400));
      final marks = List.filled(part.length, '?').join(',');
      final stored = {
        for (final r in await store.db.query(
          'meta',
          columns: ['key'],
          where:
              'key IN (${List.filled(part.length, '?').join(',')}) AND value=?',
          whereArgs: [for (final e in part) 'raw_receipt:$e', 'stored'],
        ))
          (r['key'] as String).substring('raw_receipt:'.length),
      };
      final journal = {
        for (final r in await store.db.query(
          'source_journal',
          columns: ['event_id', 'ack_status'],
          where: 'event_id IN ($marks)',
          whereArgs: part,
        ))
          r['event_id'] as String: r,
      };
      final box = {
        for (final r in await store.db.query(
          'outbox',
          columns: ['event_id', 'state'],
          where: 'event_id IN ($marks)',
          whereArgs: part,
        ))
          r['event_id'] as String: r['state'] as String?,
      };
      for (final e in part) {
        final row = journal[e];
        _receipts[e] = _judgeReceipt(
          stored.contains(e),
          row != null,
          row?['ack_status'] as String?,
          box[e],
        );
      }
    }
  }

  static String _judgeReceipt(
    bool metaStored,
    bool inJournal,
    String? ack,
    String? boxState,
  ) {
    if (metaStored || (inJournal && ack == 'stored')) return 'stored';
    if (boxState == 'blocked' || boxState == 'dead_letter') return 'blocked';
    if (!inJournal || ack != null) return 'retry';
    return 'pending';
  }

  @override
  Future<String> receipt(String id, String event) async {
    await check();
    if (!_receipts.containsKey(event)) await prefetchReceipts([event]);
    final legacy = _receipts.remove(event)!;
    if (legacy == 'stored') return legacy;
    final stored = await _hasV3Receipt(id, event);
    await check();
    return stored ? 'stored' : legacy;
  }

  Future<bool> _hasV3Receipt(String id, String event) async {
    final current = activeScope!;
    final owner = await CommunityAuthService.instance.sessionUserId();
    if (owner == null ||
        normalContributor(owner) != current['contributor_fingerprint'] ||
        (await store.db.rawQuery(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_client_state'",
        )).isEmpty) {
      return false;
    }
    final share = ShareUploadScope(
      projectNamespace: namespace,
      ownerId: owner,
      datasetKey: current['dataset_key'] as String,
      localDatasetId: current['local_dataset_id'] as String,
      consentGrantId: current['consent_grant_id'] as String,
    );
    final stateScope = v3StateScope(
      owner: owner,
      dataset: share.datasetKey,
      local: share.localDatasetId,
    );
    if (await SqlV3State.readOnly(store.db, stateScope).read('head:$id') == null) {
      return false;
    }
    final loaded = await loadStoredRawSnapshot(id);
    final snapshot = loaded.snapshot;
    if (loaded.state != RawSnapshotState.ready || snapshot == null) return false;
    final rules = await (await OwnershipUploadGate.forStore(store))?.localRules();
    final personal = await LocalDbService.db;
    return store.transaction((tx) async {
      final observation = await readNormalObservation(tx, share, id);
      if (observation == null ||
          !sameNormalBinding(observation.binding, current) ||
          observation.rawSha != (snapshot['raw'] as Map)['sha256'] ||
          observation.wireSupplementSha != v3Hash(snapshot['supplement'])) {
        return false;
      }
      int? minimumOrigin;
      if (observation.eventId != event) {
        final rows = await tx.rawQuery(
          '''SELECT j.source_revision,j.connection_id,j.writer_epoch,j.consent_grant_id,
              EXISTS(SELECT 1 FROM raw_backfill_items i WHERE i.report_id=j.source_report_id
                AND i.event_id=j.event_id AND i.state='queued') AS queued
            FROM source_journal j
            WHERE j.project_namespace=? AND j.local_dataset_id=? AND j.dataset_key=?
              AND j.contributor_fingerprint=? AND j.event_id=? AND j.source_report_id=?
              AND j.personal_save_state='saved' AND j.blocked_reason IS NULL
              AND (j.capture_trigger='raw_backfill' OR substr(j.capture_trigger,1,13)='raw_backfill:')''',
          [
            share.projectNamespace,
            share.localDatasetId,
            share.datasetKey,
            normalContributor(share.ownerId),
            event,
            id,
          ],
        );
        if (rows.isEmpty) return false;
        final origin = rows.single;
        final revision = origin['source_revision'];
        if (revision is! int || observation.revision < revision) return false;
        // The actual queued item can follow a newer saved observation across
        // content and writer changes. That newer observation must still pass
        // the complete current-binding checks below.
        if (origin['queued'] != 1 &&
            (!sameNormalBinding(origin, current) ||
                !await matchesNormalJournalLineage(
                  tx,
                  share,
                  observation,
                  event,
                  requireSavedOrigin: true,
                  requiredBinding: current,
                ))) {
          return false;
        }
        minimumOrigin = revision;
      }
      final state = SqlV3State.readOnly(tx, stateScope);
      final reference = await normalCompletionReference(
        db: tx,
        state: state,
        scope: share,
        observation: observation,
        excluded: rules?.holds(id) ?? false,
        reuploadRequired: rules?.owed.containsKey(v3SourceKey(id)) ?? false,
        requiredBinding: current,
        minimumJournalRevision: minimumOrigin,
      );
      return reference != null &&
          await matchesPersonalObservation(
            personal,
            observation,
            journal: tx,
            scope: share,
          );
    });
  }

  @override
  Future<BackfillFailure?> receiptFailure(String event) async {
    await check();
    final rows = await store.db.rawQuery(
      'SELECT j.blocked_reason, j.ack_status, o.last_error_code FROM source_journal j LEFT JOIN outbox o ON o.event_id=j.event_id WHERE j.event_id=?',
      [event],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final code =
        (row['last_error_code'] ?? row['blocked_reason'] ?? 'upload_rejected')
            .toString();
    return BackfillFailure(
      stage: code == 'raw_required'
          ? BackfillFailureStage.raw
          : BackfillFailureStage.upload,
      code: RegExp(r'^[a-zA-Z0-9_:.-]{1,80}$').hasMatch(code)
          ? code
          : 'upload_rejected',
      source: row['ack_status'] == null
          ? BackfillFailureSource.local
          : BackfillFailureSource.server,
      retryable: true,
    );
  }

  @override
  Future<void> wakeUpload() async {
    // 중지(점검)·필수 버전 잠금 중에는 깨우지 않는다(CLIENT-RULES 3절).
    if (UpdateRequirement.isLocked || await UploadPause.isPaused(store)) return;
    if (background) {
      await reserveCommunityUploadWake();
      return;
    }
    CommunityUploadHooks.wakeUploadNow('raw_backfill');
  }
}
