import '../../services/db_failure.dart';
import '../capture/original_observation_scope.dart';
import '../capture/latest_uploads.dart' show legacyTerminalOutboxExclusion;
import '../v3/normal_observation.dart';
import '../v3/persistence.dart';
import '../upload/share_upload_service.dart';
import '../../services/database_snapshot.dart';
import '../capture/local_capture_draft.dart';
import '../capture/canonical_json.dart';
import 'rebuild_contract.dart';
export 'rebuild_contract.dart';
import '../sharing/sharing_status.dart';
import '../../services/file_storage.dart';
import '../manifest_result.dart';
import '../../services/sqlite_connection.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../../services/local_db_service.dart';
import '../../services/sync_engine.dart';
import '../../services/sync_operation_admission.dart';
import '../community_store.dart';
import '../sharing/sharing_assembly.dart' show collectionCaptureJudge;
import '../capture/rebuild_helpers.dart';
import 'personal_rebuild_state.dart';

/// 1회 초기화 크롤링 범위 키 (`contracts/community-ingest/rebuild.md`).
// 2026-10-11: 신고 분류 5분류·SSNPC 코드·차량번호(VHRNO)를 기존 신고에도 채우려고 한 번 더 다시 불러온다(앱 DB 17, 서버 스키마 6).
const String communityRebuildRequiredVersion = 'source-rebuild-2026-10-11.1';

/// 상태기계 상태 (`rebuild.md`).
abstract class RebuildStates {
  static const required = 'required';
  static const prerequisitesRequired = 'prerequisites_required';
  static const waitingRetry = 'waiting_retry';
  static const awaitingConfirmation = 'awaiting_confirmation';
  static const preparingBackup = 'preparing_backup';
  static const running = 'running';
  static const validating = 'validating';
  static const committing = 'committing';
  static const completed = 'completed';
  static const completedWithGaps = 'completed_with_gaps';
  static const paused = 'paused';
  static const failed = 'failed';

  static const terminalOk = {completed, completedWithGaps};
  static const inactiveTerminal = {completed, completedWithGaps, 'abandoned'};
}

/// 초기화 안내 기준 문구 (`rebuild.md`, 2026-10-11). Standalone 은 이 기기가, Client 는 연결된 서버가 다시 불러온다.
const String communityRebuildGuideText =
    '이번 업데이트로 신고 분류가 안전신문고 공식 분류에 맞게 바뀌었어요. 교통위반·주정차위반에 더해 기타 신고가 '
    '안전신고·생활불편·기타로 나뉘고, 차량번호도 안전신문고에 등록된 값을 먼저 써요. '
    '바뀐 분류를 반영하려고 저장된 신고를 안전신문고에서 한 번 다시 불러와요. '
    '다시 불러오기는 앱을 쓰는 동안 뒤에서 진행되고, 진행 상황은 대시보드와 알림에서 볼 수 있어요. '
    '앱을 닫았다가 다시 열면 이어서 진행해요.';

const String communityRebuildClientGuideText =
    '이번 업데이트로 신고 분류가 안전신문고 공식 분류에 맞게 바뀌었어요. 교통위반·주정차위반에 더해 기타 신고가 '
    '안전신고·생활불편·기타로 나뉘어요. 바뀐 분류를 반영하려고 연결한 서버가 저장된 신고를 안전신문고에서 한 번 다시 불러와요. '
    '서버에서 진행되니 시작한 뒤에는 앱을 계속 쓰거나 닫아도 돼요.';

/// 사용자 지정 문구(2026-10-11). Client·PC 는 서버가 다시 불러오므로 '서버 사양 개선',
/// Standalone 은 서버 없이 이 기기가 하므로 '앱 구조 개선'(2026-10-11 사용자 결정).
const String communityRebuildApologyText =
    '서버 사양 개선에 따른 추가적인 불가피한 조치입니다. 불편을 드려 죄송합니다.';
const String communityRebuildStandaloneApologyText =
    '앱 구조 개선에 따른 추가적인 불가피한 조치입니다. 불편을 드려 죄송합니다.';

const String communityRebuildPreservedText =
    '그대로 남는 것: 관리자·공식 계정 설정, 커뮤니티 연결·동의, 앱 설정, 직접 고친 값·메모·감시 목록·중복 판단, '
    '주소 좌표 기록, 공유 대기 자료. 시작하기 전에 자동으로 백업해요.';

/// 이전 버전 DB 를 비운 기존 사용자 안내(2026-09-26 — 이번 릴리스는 이전 DB 를 새 구조로 옮기지 않는다). PC onboarding_rebuild.html 과 같은 뜻.
const String communityRebuildLegacyText =
    '이전 버전의 DB는 이번 업데이트에서 옮기지 않았어요. 이전 DB 전체를 백업한 뒤 신고를 비웠고, '
    '감시 목록과 지도 좌표 기록은 그대로 두었어요. 신고는 초기화 동기화로 안전신문고에서 다시 가져와요. '
    '예전에 직접 고친 값·중복 판단·메모는 옮겨지지 않으니 필요하면 다시 지정해 주세요. 이전 DB는 이 버전에서 가져올 수 없어요.';

/// 새 설치 판정에 쓰는 개인 DB 사실(신고 수, 이전 DB 를 비운 기록). 신고 수 null = 읽지 못함(새 설치로 보지 않음).
typedef PersonalDbFacts = ({int? reports, Map<String, Object?>? legacyReset});

/// 새 설치 기준선 표시(`rebuild_jobs.confirmed_at`). PC community_rebuild.FRESH_INSTALL_BASELINE 과 같다.
const String communityRebuildFreshInstallBaseline = 'fresh_install';

/// PC 서버 DB 가져오기에서 이미 새 분류 기준 자료로 판단한 데이터셋의 완료 기준선(`LocalDbService.pcImportCurrentMetaPrefix`).
const String communityRebuildPcImportBaseline = 'pc_import_current';

/// 같은 버전·공식 계정의 완료 사실을 전체 재동기화 데이터셋으로 이어받은 기준선.
const String communityRebuildFullResyncBaseline = 'full_resync_carry';

/// 다른 일꾼이 개인 배타권을 쥐고 있어 이번 판정(인계·기준선·확인 쓰기)을 아직 끝내지 못했다.
/// 판정 실패나 "근거 없음"이 아니다 — 호출한 쪽은 기다렸다가 다시 판정한다(차단은 유지, 안내는 바꾸지 않는다).
class RebuildJudgmentPending extends StateError {
  RebuildJudgmentPending() : super('rebuild_exclusive_unavailable');
}

/// 초기화 필요·진행 중 전역 가드. 수동·자동 동기화 시작点에서 확인한다.
class CommunityRebuildGuard {
  CommunityRebuildGuard._();
  static bool active = false;
  static const String blockedMessage = SyncEngine.rebuildBlockedMessage;
}

/// 안내 확인 기록(`community.db` meta) 접두사. 범위 키마다 한 번 — 확인한 뒤에는 안내 없이 백그라운드로 이어서 진행한다.
const String communityRebuildGuideAckPrefix = 'rebuild_guide_ack:';

/// 실제 수집 엔진 자리. 기본값은 `SyncEngine.start(fullSync: true)` — T6 가
/// `start(fullSync:rebuildRunId:)` 시그니처를 제공하면 그 호출로 교체한다(REQUESTS.md).
class RebuildEngine {
  const RebuildEngine({this.judge = collectionCaptureJudge});

  /// 수집 판정을 얻는 곳(실행 때 읽는다). 기본은 이 isolate의 판정 —
  /// 설치된 공유 판정 서비스, 없으면 로컬 기록만 읽는 좁은 판정(D235).
  /// 비어 있을 수 없다: 판정 없이 도는 다시 불러오기는 없다.
  final Future<LocalCaptureJudge> Function() judge;

  void cancel() => SyncEngine.stop();

  /// rebuild 모드 전체 수집(T6): 목록 부재 행을 지우지 않고 rebuild_items 에 checkpoint 를 남긴다.
  /// 실패(목록 일부 실패·로그인 실패 포함)는 성공으로 보지 않는다(G12).
  Future<RebuildRunOutcome> run({required String runId}) async {
    final result = await SyncEngine.start(
      fullSync: true,
      rebuildRunId: runId,
      sharing: await judge(),
    );
    if (result.cancelled) {
      throw StateError('paused: ${result.errorMessage ?? 'sync_cancelled'}');
    }
    final personal = await LocalDbService.db;
    final job = await PersonalRebuildState.readJob(personal, runId);
    final detailRetriesPaused =
        job?['state'] == RebuildStates.paused &&
        job?['last_error'] == rebuildDetailRetryLimitReason;
    if (result.failed &&
        (!result.listComplete || result.busy) &&
        !detailRetriesPaused) {
      throw StateError(result.errorMessage ?? 'rebuild_sync_failed');
    }
    final permanent = await PersonalRebuildState.failedPermanentIds(
      personal,
      runId,
    );
    final fetched =
        (await PersonalRebuildState.itemCounts(personal, runId))['fetched'] ?? 0;
    return RebuildRunOutcome(
      listComplete: job?['list_complete'] == 1,
      fetched: fetched,
      permanentFailures: permanent,
      orphanCount: result.orphans,
      note: 'sync_engine_rebuild',
      detailRetriesPaused: detailRetriesPaused,
    );
  }
}

class RebuildRunOutcome {
  final bool listComplete;
  final int fetched;
  final List<String> permanentFailures;
  final int orphanCount;
  final String? note;
  final bool detailRetriesPaused;
  const RebuildRunOutcome({
    required this.listComplete,
    required this.fetched,
    required this.permanentFailures,
    required this.orphanCount,
    this.note,
    this.detailRetriesPaused = false,
  });
}

enum RebuildBackupFailureKind {
  storageFull,
  inUse,
  readWrite,
  validation,
  sourceUnavailable,
  unknown,
}

String rebuildBackupFailureMessage(
  RebuildBackupFailureKind kind,
) => switch (kind) {
  RebuildBackupFailureKind.storageFull =>
    '휴대폰 저장공간이 부족해 백업을 만들지 못했어요. 공간을 확보한 뒤 다시 시도해 주세요.',
  RebuildBackupFailureKind.inUse =>
    '다른 작업이 자료를 사용 중이라 백업을 만들지 못했어요. 그 작업이 끝난 뒤 다시 시도해 주세요.',
  RebuildBackupFailureKind.readWrite =>
    '신고 내용을 읽거나 백업에 저장하지 못해 시작하지 않았어요. 다시 시도해도 같으면 오류 내용과 함께 문의해 주세요.',
  RebuildBackupFailureKind.validation =>
    '백업을 제대로 확인하지 못해 시작하지 않았어요. 기존 자료와 백업은 그대로 두었어요. 다시 시도해도 같으면 오류 내용과 함께 문의해 주세요.',
  RebuildBackupFailureKind.sourceUnavailable =>
    '백업할 신고 내용을 확인하지 못해 시작하지 않았어요. 다시 확인해 주세요. 계속 같으면 오류 내용과 함께 문의해 주세요.',
  RebuildBackupFailureKind.unknown =>
    '백업을 만들지 못해 다시 불러오기를 시작하지 않았어요. 기존 신고는 그대로예요. 다시 시도해도 같으면 오류 내용과 함께 문의해 주세요.',
};

String? _storedBackupFailureNotice(Object? error) {
  if (error is! String || !error.startsWith('backup_failure:')) return null;
  final name = error.substring('backup_failure:'.length);
  final kind =
      RebuildBackupFailureKind.values
          .where((kind) => kind.name == name)
          .firstOrNull ??
      RebuildBackupFailureKind.unknown;
  return rebuildBackupFailureMessage(kind);
}

class RebuildBackupResult {
  final bool ok;
  final String? ref;
  final String? check;
  final String? error;
  final Object? cause;
  RebuildBackupFailureKind get failureKind {
    switch (classifyDbFailure(cause ?? error)) {
      case DbFailureKind.storageFull:
        return RebuildBackupFailureKind.storageFull;
      case DbFailureKind.inUse || DbFailureKind.locked:
        return RebuildBackupFailureKind.inUse;
      case DbFailureKind.other:
        break;
    }
    if (error == 'backup_missing_or_invalid' || cause is FormatException) {
      return RebuildBackupFailureKind.validation;
    }
    if (error == 'no_personal_db' ||
        (cause is StateError &&
            (cause as StateError).message == 'rebuild_personal_db_changed')) {
      return RebuildBackupFailureKind.sourceUnavailable;
    }
    if (cause is FileSystemException) return RebuildBackupFailureKind.readWrite;
    return RebuildBackupFailureKind.unknown;
  }

  const RebuildBackupResult({
    required this.ok,
    this.ref,
    this.check,
    this.error,
    this.cause,
  });
}

/// Standalone 로컬 초기화 job (`rebuild.md` 상태기계).
class CommunityRebuild extends ChangeNotifier {
  CommunityRebuild({
    required CommunityStore store,
    required Future<String> Function() localDatasetId,
    required Future<String?> Function() sourceNamespace,
    required Future<bool> Function() gateFresh,
    this.personalCheck,
    this.sharing,
    this.onSharingPending,
    RebuildEngine? engine,
    Future<RebuildBackupResult> Function(String runId)? backup,
    Future<ManifestResult> Function()? manifestCheck,
    Future<ManifestResult> Function()? gateCheck,
    Future<String> Function()? personalDbPath,
    Future<PersonalDbFacts> Function()? personalDbFacts,
    int Function()? scopeGeneration,
    Stopwatch? progressClock,
    this.stallTimeout = const Duration(minutes: 5),
    this.pollInterval = const Duration(seconds: 2),
  }) : _idle = progressClock ?? Stopwatch(),
       _scopeGeneration = scopeGeneration,
       _store = store,
       _personalDbFacts = personalDbFacts,
       _localDatasetId = localDatasetId,
       _sourceNamespace = sourceNamespace,
       _engine =
           engine ??
           RebuildEngine(judge: _defaultJudge(sharing, store)),
       _backupOverride = backup,
       _personalDbPath = personalDbPath;

  /// 기본 수집 엔진의 판정: 넘겨받은 공유 판정 서비스가 있으면 그것, 없으면 이
  /// isolate의 판정(같은 저장소로 만든다).
  static Future<LocalCaptureJudge> Function() _defaultJudge(
    SharingStatusService? sharing,
    CommunityStore? store,
  ) {
    if (sharing != null) return () async => sharing;
    return () => collectionCaptureJudge(
      openStore: store == null ? null : () async => store,
    );
  }

  /// Local-only injection from FLOW. Missing wiring is not a ready result.
  final RebuildPersonalCheck? personalCheck;
  final SharingStatusService? sharing;
  final RebuildSharingWake? onSharingPending;
  RebuildSharingProgress _sharingProgress = const RebuildSharingProgress(
    RebuildSharingPhase.unknown,
  );
  RebuildSharingProgress get sharingProgress => _sharingProgress;
  RebuildResult get result => RebuildResult(
    personal: state == RebuildStates.completed
        ? RebuildPersonalOutcome.completed
        : state == RebuildStates.completedWithGaps
        ? RebuildPersonalOutcome.completedWithGaps
        : RebuildPersonalOutcome.incomplete,
    sharing: _sharingProgress,
  );

  final Duration stallTimeout;
  final Duration pollInterval;
  final int Function()? _scopeGeneration;
  final CommunityStore _store;
  final Future<String> Function() _localDatasetId;
  final Future<String?> Function() _sourceNamespace;
  final RebuildEngine _engine;
  final Future<RebuildBackupResult> Function(String runId)? _backupOverride;
  final Future<String> Function()? _personalDbPath;
  final Future<PersonalDbFacts> Function()? _personalDbFacts;

  Map<String, Object?>? _legacyReset;

  /// 이전 버전 DB 를 비운 기록(안내 화면용). [required]·[load] 뒤에 채워진다.
  Map<String, Object?>? get legacyReset => _legacyReset;

  final String _leaseOwner = newUuidV4();
  Timer? _leaseHeartbeat;
  Timer? _progressTimer;
  Future<bool>? _operation;
  bool _leaseHeld = false;
  bool _leaseLost = false;
  bool _collecting = false;
  bool _disposed = false;
  bool _refreshing = false;
  int _viewRevision = 0;
  String? _cancelReason;
  int? _executionGeneration;
  Map<String, Object?>? _executionScope;
  final Stopwatch _idle;
  int? pendingUploads;
  bool _waitingForWorker = false;
  bool get waitingForWorker => _waitingForWorker;

  /// 이전 버전의 30분 잠금도 만료 뒤에 재개한다. 잠금이 없으면 실행기가 짧게 재확인한다.
  Future<DateTime?> workerLeaseExpiresAt() async {
    final rows = await _store.db.rawQuery(
      "SELECT MAX(until) AS expires FROM leases WHERE name IN ('rebuild','personal_sync')",
    );
    return DateTime.tryParse('${rows.single['expires']}');
  }

  bool get isExecuting => _operation != null;
  bool get stopping => isExecuting && _cancelReason != null;
  bool get countsKnown => job != null;
  DateTime? get lastProgressAt => DateTime.tryParse('${job?['updated_at']}');

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    // A detached screen never disposes its running coordinator. Tests/callers
    // may dispose only after completion; retain ownership until work drains.
    if (!isExecuting) {
      _leaseHeartbeat?.cancel();
      _progressTimer?.cancel();
    }
    super.dispose();
  }

  Map<String, Object?>? _job;
  Map<String, Object?>? get job => _job;
  String get state => (_job?['state'] ?? RebuildStates.required) as String;
  bool get isBusy =>
      state == RebuildStates.running ||
      state == RebuildStates.preparingBackup ||
      state == RebuildStates.validating ||
      state == RebuildStates.committing;

  ManifestResult? get manifestFailure =>
      ManifestResult.fromJobError(job?['last_error']);
  bool get waitingForManifest => manifestFailure?.retryable == true;
  bool get detailRetriesPaused =>
      state == RebuildStates.paused &&
      job?['last_error'] == rebuildDetailRetryLimitReason;

  String? _notice;
  String? get notice =>
      _notice ??
      manifestFailure?.message ??
      _storedBackupFailureNotice(_job?['last_error']) ??
      switch (_job?['last_error']) {
        null => null,
        'interrupted' => '이전 초기화가 중단됐어요. 저장된 자료부터 이어서 진행할 수 있어요.',
        'user_paused' => '초기화를 일시정지했어요. 가져온 자료는 그대로 남아요.',
        rebuildDetailRetryLimitReason => rebuildDetailRetryLimitNotice,
        'progress_timeout' => '한동안 진행이 없어 멈췄어요. 연결 상태를 확인한 뒤 이어서 진행해 주세요.',
        'gate_required' ||
        'gate_not_fresh' => '계정이나 공유 연결을 확인하지 못했어요. 연결을 복구한 뒤 이어서 진행해 주세요.',
        'rebuild_lease_lost' => '다른 작업이 먼저 진행 중이라 멈췄어요. 잠시 뒤 다시 확인해 주세요.',
        'backup_missing_or_invalid' =>
          '처음 만든 백업을 확인하지 못해 멈췄어요. 기존 백업과 가져온 자료는 그대로 남아요.',
        _ => '초기화를 마치지 못했어요. 가져온 자료는 그대로 두고 다시 시도할 수 있어요.',
      };

  /// 구판이 공유 `community.db` 에 남긴 같은 범위의 상태를 개인 상태로 한 번 인계하고, 인계가 확정되면 그 구판 공유 행을
  /// 정리한다(이슈 152, 검토서 「구판 권위 이관」·검수 P1-3·P2-1).
  /// - 인계 대상: 현재 공유 dataset 의 job·items·확인·증거, 직전 dataset 의 2.6.0 전체 재동기화 완료(`dataset_history`,
  ///   `72c1a0a20`), 구판 `pc_import_current:<dataset>` 복원 면제.
  /// - 확정 지점: 개인 tx 의 run·항목·확인·면제·`adopted` 식별자 commit. 그 뒤에는 개인 원천으로만 판정한다.
  /// - 정리: 같은 공유 tx(같은 배타권) 안에서, 인계한 같은 dataset·run 의 구판 행만 지운다. 정리하지 않으면 공유 의무
  ///   판독·계정 교체가 미완료 구판 행 때문에 영원히 막힌다. 정리가 끊기면 다음 판정에서 `adopted` 표시를 보고 이어서 한다.
  /// - 공유에 근거가 없으면(이미 격리돼 공유 DB 가 바뀐 구판) 추정으로 복구하지 않는다 — 안내를 한 번 다시 보인다.
  /// 읽기 오류는 그대로 올리고("근거 없음"으로 바꾸지 않는다), 배타권이 없으면 [RebuildJudgmentPending] 이다.
  Future<void> _ensureAdopted() async {
    final s = await _scope();
    final personal = await _personal;
    final generation = s['generation']! as String;
    final dataset = await _localDatasetId();
    final version = s['required_version']! as String;
    final ns = s['source_account_namespace']! as String;
    final key = generation.isEmpty ? null : _scopeKey(s);
    final hasPersonalJob =
        key != null &&
        await PersonalRebuildState.readLatestJob(personal, key) != null;
    final adoptedKey = _adoptedKey(dataset, version, ns);
    final adopted =
        (await personal.query(
          'sync_meta',
          columns: ['key'],
          where: 'key=?',
          whereArgs: [adoptedKey],
        )).isNotEmpty;

    final legacyJobs = await _store.db.rawQuery(
      'SELECT * FROM rebuild_jobs WHERE required_version=? AND local_dataset_id=? AND source_account_namespace=? ORDER BY updated_at DESC LIMIT 1',
      [version, dataset, ns],
    );
    final ackKey = '$communityRebuildGuideAckPrefix$version|$dataset|$ns';
    final legacyAck = await _store.meta(ackKey);
    final pcMeta = await _store.meta(
      '${LocalDbService.pcImportCurrentMetaPrefix}$dataset',
    );
    final legacy = legacyJobs.isEmpty
        ? null
        : Map<String, Object?>.from(legacyJobs.single);

    // 2.6.0 전체 재동기화 복구: 현재 dataset 에 완료 행이 없고 직전 회전이 full_resync 이면 직전 dataset 의 완료를 계승한다.
    String? carriedFrom;
    if (!adopted &&
        !hasPersonalJob &&
        (legacy == null ||
            RebuildStates.inactiveTerminal.contains(legacy['state'])) &&
        !(legacy != null && RebuildStates.terminalOk.contains(legacy['state'])) &&
        ns.isNotEmpty) {
      carriedFrom = await _previousFullResyncCompletion(version, ns);
    }

    final needsAdopt =
        !adopted &&
        !hasPersonalJob &&
        (legacy != null ||
            legacyAck != null ||
            pcMeta == version ||
            carriedFrom != null);
    final runId = legacy?['run_id'] as String?;
    final needsClose =
        runId != null || legacyAck != null; // 인계 뒤 남은 구판 행(끊긴 정리 포함)
    if (!needsAdopt && !(adopted && needsClose)) return;

    final items = runId == null
        ? const <Map<String, Object?>>[]
        : await _store.db.query(
            'rebuild_items',
            where: 'run_id=?',
            whereArgs: [runId],
          );
    final proofs = <String, Object?>{};
    if (runId != null && needsAdopt) {
      for (final item in items.where((i) => i['state'] == 'fetched')) {
        final id = item['source_report_id']! as String;
        proofs[id] = await _store.meta(rebuildPersonalCommitKey(runId, id));
      }
    }
    final offeredRaw = runId == null
        ? null
        : await _store.meta('rebuild_offered_gaps:$runId');
    final active =
        legacy != null &&
        !RebuildStates.inactiveTerminal.contains(legacy['state']);
    String? backupSha;
    var backupOk = true;
    if (active && needsAdopt) {
      final ref = legacy['backup_ref'] as String?;
      if (legacy['backup_check'] == 'ok' && ref != null) {
        backupOk = _backupOverride != null || await _validBackup(ref);
        if (backupOk && _backupOverride == null) backupSha = await _fileSha(ref);
      }
      // 백업을 만들기 전에 끊긴 run(backup_ref 없음)은 수집 전이므로 최초 백업부터 잇는다.
    }

    await _writeAdmittedWithShared((shared, tx) async {
      final scope = await _scope(tx);
      final scopeKey = _scopeKey(scope);
      final marked =
          (await tx.query('sync_meta', where: 'key=?', whereArgs: [adoptedKey]))
              .isNotEmpty;
      var covered = marked; // 이 개인 범위가 이 구판 dataset 을 인계했다(방금 또는 이전에)
      if (!marked && await PersonalRebuildState.readLatestJob(tx, scopeKey) == null) {
        covered = true;
        if (legacy != null) {
          final job = <String, Object?>{
            'run_id': legacy['run_id'],
            'required_version': legacy['required_version'],
            'generation': scope['generation'],
            'source_account_namespace': legacy['source_account_namespace'],
            'state': legacy['state'],
            'phase': legacy['phase'],
            'confirmed_at': legacy['confirmed_at'],
            'started_at': legacy['started_at'],
            'updated_at': legacy['updated_at'],
            'completed_at': legacy['completed_at'],
            'list_complete': legacy['list_complete'],
            'counts_json': legacy['counts_json'],
            'backup_ref': legacy['backup_ref'],
            'backup_check': legacy['backup_check'],
            'last_error': legacy['last_error'],
            'gaps_accepted_at': legacy['gaps_accepted_at'],
            'backup_sha256': ?backupSha,
            'adopted_from': dataset,
          };
          if (active && !backupOk) {
            // 원 사전 백업을 확인하지 못하면 자동으로 잇지 않는다. 사유를 보이고 멈춘다.
            job['state'] = RebuildStates.paused;
            job['last_error'] = 'backup_missing_or_invalid';
          }
          for (final item in items) {
            final id = item['source_report_id']! as String;
            await PersonalRebuildState.registerItems(tx, runId!, [id]);
            Object? proof;
            final rawProof = proofs[id];
            if (rawProof is String) {
              final map = Map<String, Object?>.from(jsonDecode(rawProof) as Map)
                ..remove('personal_db')
                ..remove('local_dataset_id');
              proof = {
                'run_id': runId,
                'generation': scope['generation'],
                ...map,
              };
            }
            await PersonalRebuildState.updateItem(tx, runId, id, (_) => {
              'state': item['state'],
              'attempts': item['attempts'],
              'last_error': item['last_error'],
              'last_list_label': item['last_list_label'],
              'proof': proof,
            });
          }
          if (offeredRaw != null) {
            await PersonalRebuildState.replaceOfferedGaps(tx, runId!, [
              for (final id in jsonDecode(offeredRaw) as List) '$id',
            ]);
          }
          await PersonalRebuildState.insertJob(tx, scopeKey, job);
        } else if (carriedFrom != null) {
          await _recordBaseline(
            tx,
            scope,
            baseline: communityRebuildFullResyncBaseline,
          );
        }
        if (legacyAck != null) {
          await PersonalRebuildState.acknowledge(tx, scopeKey, legacyAck);
        }
        if (pcMeta == version) {
          await PersonalRebuildState.writeExemption(
            tx,
            scope['generation']! as String,
            {'kind': 'pc_import_current', 'version': version},
          );
        }
        await tx.insert('sync_meta', {
          'key': adoptedKey,
          'value': jsonEncode({
            'source_dataset': dataset,
            'run_id': runId,
            'carried_from': carriedFrom,
            'version': 1,
            'adopted_at': isoUtc(DateTime.now()),
          }),
        });
      }
      // 정리: 개인 commit 이 끝난 뒤 같은 공유 tx 에서 인계한 구판 행만 지운다. dataset·run 이 같은 것만.
      if (!covered) return;
      if (runId != null) {
        final stagedRows =
            (await shared.rawQuery(
                  'SELECT COUNT(*) n FROM report_latest_staging WHERE run_id=?',
                  [runId],
                )).single['n']
                as int;
        final done =
            legacy != null && RebuildStates.terminalOk.contains(legacy['state']);
        if (done && stagedRows > 0) {
          // 구판 완료 행이 게시 조건이었다. 행을 지우기 전에 같은 뜻의 원 grant 게시 근거를 남긴다.
          await _store.setMeta(
            'rebuild_shared_pending_v1:$runId',
            jsonEncode({
              'run_id': runId,
              'local_dataset_id': dataset,
              'state': 'pending',
              'updated_at': isoUtc(DateTime.now()),
              'origin': 'personal_v2',
            }),
            shared,
          );
        }
        await shared.delete('rebuild_items', where: 'run_id=?', whereArgs: [runId]);
        await shared.delete(
          'rebuild_jobs',
          where: 'run_id=? AND local_dataset_id=?',
          whereArgs: [runId, dataset],
        );
        for (final k in [
          'rebuild_offered_gaps:$runId',
          for (final i in items.where((i) => i['state'] == 'fetched'))
            rebuildPersonalCommitKey(runId, i['source_report_id']! as String),
        ]) {
          await shared.delete('meta', where: 'key=?', whereArgs: [k]);
        }
      }
      if (legacyAck != null) {
        await shared.delete('meta', where: 'key=?', whereArgs: [ackKey]);
      }
    });
    if (legacy != null &&
        RebuildStates.terminalOk.contains(legacy['state']) &&
        runId != null) {
      onSharingPending?.call(runId);
    }
  }

  String _adoptedKey(String dataset, String version, String ns) =>
      '${PersonalRebuildState.adoptedPrefix}${Uri.encodeComponent('$dataset|$version|$ns')}';

  /// 2.6.0 에서 전체 재동기화를 했고 완료가 직전 dataset 에만 있는 사용자의 직전 dataset ID. 없으면 null.
  /// 직전 회전이 `full_resync` 이고, 그 dataset 의 같은 버전·계정 완료 행이 있을 때만 인정한다(바로 직전 하나만).
  Future<String?> _previousFullResyncCompletion(String version, String ns) async {
    final history = jsonDecode(await _store.meta('dataset_history') ?? '[]');
    if (history is! List || history.isEmpty) return null;
    final last = history.last;
    if (last is! Map || last['reason'] != 'full_resync') return null;
    final previous = last['dataset_id'];
    if (previous is! String || previous.isEmpty) return null;
    final rows = await _store.db.query(
      'rebuild_jobs',
      columns: ['state'],
      where:
          'required_version=? AND local_dataset_id=? AND source_account_namespace=?',
      whereArgs: [version, previous, ns],
    );
    return rows.any((r) => RebuildStates.terminalOk.contains(r['state']))
        ? previous
        : null;
  }

  Future<String> _fileSha(String path) async =>
      (await sha256.bind(File(path).openRead()).first).toString();

  /// 개인 DB 상태 읽기(배타권 없이 가능). 쓰기는 [_write] 만 쓴다.
  Future<Database> get _personal => LocalDbService.db;

  String _scopeKey(Map<String, Object?> s) => PersonalRebuildState.scopeKey(
    s['required_version']! as String,
    s['generation']! as String,
    s['source_account_namespace']! as String,
  );

  /// 개인 상태 쓰기. 순서는 항상 「공유 lease tx → 개인 tx」다(반대 순서·재진입 없음).
  /// 공유 tx 안에서 배타권(작업 세대·personal_sync lease·rebuild lease)을 확인한 뒤 개인 tx 에서 쓴다.
  /// 공유 store 를 열지 못하면 쓰지 않고 오류를 그대로 올린다 — 공유 DB 로 대신하지 않는다.
  Future<T> _write<T>(Future<T> Function(Transaction personal) body) =>
      _writeWithShared((_, personal) => body(personal));

  /// [_write] 와 같되 공유 tx 도 본문에 준다(공유에 남기는 게시 근거·구판 정리용). 개인 tx 는 공유 tx 안에서 열리고
  /// (공유 → 개인 순서), 본문이 던지면 둘 다 되돌아 반쯤 인계된 상태가 남지 않는다.
  Future<T> _writeWithShared<T>(
    Future<T> Function(Transaction shared, Transaction personal) body,
  ) => _store.transaction((shared) async {
    await _assertLease(shared);
    await SyncOperationAdmission.checkOwnership(executor: shared);
    final personal = await _personal;
    return personal.transaction((ptx) => body(shared, ptx));
  });

  /// 이 범위 키의 안내를 사용자가 이미 확인했는가(2026-10-11 — 안내는 한 번, 다시 불러오기는 백그라운드).
  /// 확인 기록이 없더라도 이미 job 이 있으면(예전 화면에서 시작) 확인한 것으로 본다. 개인 상태만 읽는다.
  Future<bool> guideAcknowledged() async {
    await _ensureAdopted();
    final s = await _scope();
    final key = _scopeKey(s);
    final personal = await _personal;
    if (await PersonalRebuildState.acknowledgedAt(personal, key) != null) {
      return true;
    }
    return await PersonalRebuildState.readLatestJob(personal, key) != null;
  }

  /// 안내 확인을 기록한다. 신고·run 은 바꾸지 않는다. 기록하지 못하면 오류를 올린다(확인했다고 보지 않는다).
  Future<void> acknowledgeGuide() async {
    await _writeAdmitted((personal) async {
      final s = await _scope(personal);
      await PersonalRebuildState.acknowledge(
        personal,
        _scopeKey(s),
        isoUtc(DateTime.now()),
      );
    });
    // 안내 확인이 개인 DB 에 commit 됐다.(복원 경합 시험이 이 줄 바로 뒤에 끼어든다 — tool/verify_restore_regression.py)
  }

  /// 실행 중이 아닐 때의 쓰기(확인 기록·기준선): 개인 배타권을 얻은 뒤 [_write]. 얻지 못하면 [StateError].
  Future<T> _writeAdmitted<T>(
    Future<T> Function(Transaction personal) body,
  ) => _admitted(() => _write(body));

  Future<T> _writeAdmittedWithShared<T>(
    Future<T> Function(Transaction shared, Transaction personal) body,
  ) => _admitted(() => _writeWithShared(body));

  /// 개인 배타권을 얻은 뒤 [inner] 를 한다. 다른 일꾼이 쥐고 있으면 [exclusiveWait] 동안 기다리고, 그래도 못 얻으면
  /// [RebuildJudgmentPending] 이다 — "신규 run 필요"나 안내 재표시로 확정하지 않는다(검수 P2-2).
  Future<T> _admitted<T>(Future<T> Function() inner) async {
    if (_leaseHeld) return inner();
    final waited = Stopwatch()..start();
    while (true) {
      final result = await SyncOperationAdmission.runPersonal<(bool, T?)>(
        () async => (true, await inner()),
        (false, null),
        openStore: () async => _store,
      );
      if (result.$1) return result.$2 as T;
      if (waited.elapsed >= exclusiveWait) throw RebuildJudgmentPending();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// 판정·확인 쓰기가 다른 일꾼의 배타권을 기다리는 시간(시험이 줄인다).
  @visibleForTesting
  static Duration exclusiveWait = const Duration(seconds: 3);

  /// 범위. [writer] 가 있으면 개인 세대가 없을 때 그 tx 에서 만든다(쓰기 경로 전용).
  Future<Map<String, Object?>> _scope([DatabaseExecutor? writer]) async {
    final personal = writer ?? await _personal;
    final generation = writer != null
        ? await PersonalRebuildState.ensureGeneration(writer)
        : await PersonalRebuildState.generation(personal) ?? '';
    return {
      'required_version': communityRebuildRequiredVersion,
      'generation': generation,
      'source_account_namespace': await _sourceNamespace() ?? '',
    };
  }

  /// 새 설치: 개인 DB 에 신고가 없고 이전 DB 를 비운 기록도 없다(2026-09-26 결정 — 처음 실행은 안내 없이 평소대로).
  /// 사실을 주지 않으면(테스트·주입 없음) 새 설치로 보지 않는다.
  Future<bool> _isFreshInstall() async {
    final facts = await _personalDbFacts?.call();
    if (facts == null) return false;
    _legacyReset = facts.legacyReset;
    return facts.reports == 0 && facts.legacyReset == null;
  }

  /// 실제 수집 run과 구분되는 완료 기준선. 개인 run 머리 한 행으로만 남긴다.
  static Future<void> _recordBaseline(
    Transaction personal,
    Map<String, Object?> s, {
    String baseline = communityRebuildFreshInstallBaseline,
  }) async {
    final now = isoUtc(DateTime.now());
    final scope = PersonalRebuildState.scopeKey(
      s['required_version']! as String,
      s['generation']! as String,
      s['source_account_namespace']! as String,
    );
    await PersonalRebuildState.insertJob(personal, scope, {
      'run_id': 'baseline-${newUuidV4()}',
      'required_version': s['required_version'],
      'generation': s['generation'],
      'source_account_namespace': s['source_account_namespace'],
      'state': RebuildStates.completed,
      'phase': 'done',
      'confirmed_at': baseline,
      'started_at': now,
      'updated_at': now,
      'completed_at': now,
      'list_complete': 1,
      'counts_json': jsonEncode({'baseline': baseline}),
    });
  }

  /// 전체 재동기화는 공유 dataset 만 돌린다. 다시 불러오기 상태는 개인 세대에 묶여 있어 그대로 이어진다
  /// (이전에는 공유 dataset ID 가 범위에 있어 완료를 새 ID 로 옮겨 적어야 했다 — 이슈 152 원인).
  static Future<String> rotateForFullResync(
    CommunityStore store, {
    required String sourceNamespace,
    Future<void> Function(Transaction tx, String? from, String to)? onRotate,
  }) => store.rotateDataset(
    'full_resync',
    onRotate: (tx, oldId, newId) async {
      await onRotate?.call(tx, oldId, newId);
    },
  );

  /// 초기화 필요 여부. 완료 행이 없으면 필요. 새 설치([_isFreshInstall])는 필요 없음 — 공식 계정이 있으면 그 자리에서
  /// 완료 기준선을 적어, 첫 동기화로 신고가 생긴 뒤에도 다시 필요해지지 않는다(PC community_rebuild.required 와 같은 규칙).
  /// 읽기는 개인 상태만 쓴다. 기준선을 적는 일(쓰기)만 배타권 아래에서 하고, 배타권을 얻지 못하면 오류를 올린다.
  Future<bool> required() async {
    await _ensureAdopted();
    final s = await _scope();
    final fresh = await _isFreshInstall();
    final personal = await _personal;
    final ns = s['source_account_namespace']! as String;
    final generation = s['generation']! as String;
    // 복원 파일이 이미 새 기준 자료라는 면제 근거(2026-10-25 사용자 결정, 개인 파일에 함께 있다).
    // 표시 값은 그때 만족한 기준 버전이다 — 기준이 바뀌면(새 다시 불러오기) 통하지 않는다.
    final exemption = generation.isEmpty
        ? null
        : await PersonalRebuildState.exemption(personal, generation);
    final pcCurrent = exemption?['version'] == s['required_version'];
    if (ns.isEmpty && (fresh || pcCurrent)) return false;
    final job = generation.isEmpty
        ? null
        : await PersonalRebuildState.readLatestJob(personal, _scopeKey(s));
    if (job != null && RebuildStates.terminalOk.contains(job['state'])) {
      return false;
    }
    final active =
        job != null && !RebuildStates.inactiveTerminal.contains(job['state']);
    if (!active && ns.isNotEmpty && (fresh || pcCurrent)) {
      await _writeAdmitted((tx) async {
        final scope = await _scope(tx);
        final latest = await PersonalRebuildState.readLatestJob(
          tx,
          _scopeKey(scope),
        );
        if (latest != null &&
            !RebuildStates.inactiveTerminal.contains(latest['state'])) {
          return;
        }
        if (latest != null && RebuildStates.terminalOk.contains(latest['state'])) {
          return;
        }
        await _recordBaseline(
          tx,
          scope,
          baseline: fresh
              ? communityRebuildFreshInstallBaseline
              : communityRebuildPcImportBaseline,
        );
      });
      return false;
    }
    return true;
  }

  Future<void> load() async {
    if (!isExecuting) {
      try {
        await _ensureAdopted();
      } on RebuildJudgmentPending {
        // 다른 일꾼이 배타권을 쥐고 있다. 읽기 화면은 지금 있는 개인 상태를 그대로 보이고 다음 갱신 때 다시 시도한다.
      }
    }
    final revision = ++_viewRevision;
    final facts = await _personalDbFacts?.call();
    if (facts != null) _legacyReset = facts.legacyReset;
    final s = isExecuting && _executionScope != null
        ? _executionScope!
        : await _scope();
    final personal = await _personal;
    final loaded = (s['generation']! as String).isEmpty
        ? null
        : await PersonalRebuildState.readLatestJob(personal, _scopeKey(s));
    if (revision != _viewRevision) return;
    final previousAt = _job?['updated_at'];
    final previousCounts = _job?['counts_json'];
    _job = loaded == null ? null : Map<String, Object?>.from(loaded);
    CommunityRebuildGuard.active =
        _job != null && !RebuildStates.terminalOk.contains(_job!['state']);
    await _readCounts();
    if (RebuildStates.terminalOk.contains(state)) {
      try {
        final pending = await _store.transaction((tx) async {
          final unsettled = await legacyTerminalOutboxExclusion(tx);
          return tx.rawQuery(
            "SELECT COUNT(*) n FROM outbox o JOIN source_journal j ON j.event_id=o.event_id "
            "WHERE j.rebuild_run_id=? AND o.state IN ('pending','in_flight','retry_wait','auth_required')"
            '$unsettled',
            [_job!['run_id']],
          );
        });
        pendingUploads = pending.single['n'] as int;
      } catch (_) {
        pendingUploads = null;
      }
    }
    if (RebuildStates.terminalOk.contains(state)) {
      if (!isExecuting) await _reconcilePublication(_job!['run_id'] as String);
      await _refreshSharingProgress();
    }
    if (isExecuting &&
        (previousAt != _job?['updated_at'] ||
            previousCounts != _job?['counts_json'])) {
      _progress();
    }
    notifyListeners();
  }

  String _newRunId() =>
      'run-${DateTime.now().toUtc().millisecondsSinceEpoch}-${(_job == null ? 0 : 1)}';

  Future<void> _readCounts() async {
    final runId = _job?['run_id'];
    final revision = _viewRevision;
    if (runId == null) return;
    final byState = await PersonalRebuildState.itemCounts(
      await _personal,
      runId as String,
    );
    if (revision != _viewRevision || _job?['run_id'] != runId) return;
    final values = counts();
    for (final key in [
      'fetched',
      'failed_permanent',
      'failed_retryable',
      'pending',
    ]) {
      values[key] = 0;
    }
    values.addAll(byState);
    values['listed'] = byState.values.fold<int>(0, (sum, n) => sum + n);
    _job = {..._job!, 'counts_json': jsonEncode(values)};
  }

  /// A durable running flag is not proof of a live worker. Never steal a live
  /// lease; old releases may retain it for up to 30 minutes after process death.
  Future<void> refresh() async {
    // Preparation/commit own the model. Poll only the collecting worker; an
    // overlapping read must not invalidate the row being created by start().
    if (_refreshing || (isExecuting && !_collecting)) return;
    _refreshing = true;
    try {
      await load();
      if (isExecuting || _job == null) return;
      _notice = null;
      final runId = _job!['run_id'];
      final leases = await _store.transaction(
        (tx) => tx.rawQuery(
          "SELECT name FROM leases WHERE name IN ('rebuild','personal_sync') AND until>?",
          [isoUtc(DateTime.now())],
        ),
      );
      _waitingForWorker = leases.isNotEmpty;
      if (!_waitingForWorker) {
        // Preserve phase, checkpoint and counts. Completed transactions remain
        // completed; a validating job with explicit gaps still needs consent.
        // 다른 개인 상태 쓰기와 같은 경로(개인 배타권 `runPersonal` → 공유 → 개인 tx)로 쓴다. 살아 있는 일꾼이 없다는
        // 확인은 그 tx 안에서 다시 한다(자기 `personal_sync` 는 제외하고 `rebuild` lease 만 본다).
        try {
          await _writeAdmittedWithShared((shared, ptx) async {
            final live = await shared.rawQuery(
              "SELECT name FROM leases WHERE name='rebuild' AND until>?",
              [isoUtc(DateTime.now())],
            );
            if (live.isNotEmpty) {
              _waitingForWorker = true;
              return;
            }
            final current = await PersonalRebuildState.readJob(ptx, runId! as String);
            if (current != null &&
                const {
                  'running',
                  'preparing_backup',
                  'awaiting_confirmation',
                  'committing',
                }.contains(current['state'])) {
              await PersonalRebuildState.updateJob(ptx, runId as String, {
                'state': 'paused',
                'last_error': 'interrupted',
              });
            }
          });
        } on RebuildJudgmentPending {
          _waitingForWorker = true; // 다른 일꾼이 개인 배타권을 쥐었다 — 쓰지 않고 다음에 다시 본다
        }
      }
      await load();
    } catch (_) {
      _notice = '초기화 상태를 불러오지 못했어요. 상태를 다시 확인해 주세요.';
      notifyListeners();
    } finally {
      _refreshing = false;
    }
  }

  Future<void> _assertLease(DatabaseExecutor tx) async {
    if (!_leaseHeld) return;
    final rows = await tx.query(
      'leases',
      where: 'name=? AND owner=? AND until>?',
      whereArgs: ['rebuild', _leaseOwner, isoUtc(DateTime.now())],
    );
    if (rows.isEmpty) throw StateError('rebuild_lease_lost');
  }

  Future<void> _validateScope() async {
    if (_executionGeneration != _scopeGeneration?.call()) {
      throw StateError('rebuild_generation_changed');
    }
    final scope = await _scope();
    if (_executionGeneration != _scopeGeneration?.call() ||
        _executionScope?.entries.any((e) => scope[e.key] != e.value) == true) {
      throw StateError('rebuild_scope_changed');
    }
    await _assertLease(_store.db);
  }

  void _progress() {
    if (_cancelReason == null) _idle.reset();
  }

  Future<void> _save(Map<String, Object?> fields) async {
    final job = _job;
    if (job == null) return;
    _viewRevision++;
    final update = {...fields, 'updated_at': isoUtc(DateTime.now())};
    await _write((personal) async {
      // Update only owned fields: replacing a stale row erases engine checkpoints.
      await PersonalRebuildState.updateJob(
        personal,
        job['run_id']! as String,
        update,
      );
    });
    _viewRevision++;
    _job = {...job, ...update};
    CommunityRebuildGuard.active = !RebuildStates.terminalOk.contains(state);
    _progress();
    notifyListeners();
  }

  Future<bool> start({required String confirmedBy}) =>
      _begin(confirmedBy: confirmedBy);

  Future<void> resume() async {
    await _begin(confirmedBy: 'resume');
  }

  Future<void> acceptGaps() async {
    await _begin(confirmedBy: 'user', acceptGaps: true);
  }

  Future<bool> _begin({required String confirmedBy, bool acceptGaps = false}) {
    if (_operation != null) return _operation!;
    _cancelReason = null;
    // Set the single-flight future before any callback or database await.
    // 백그라운드 작업으로 등록한다: 진행 중(백업·수집·반영 전 단계)에는 DB 백업·복원·서버 DB 가져오기·신고 지우기가
    // 기존 규칙(`DbBusyException`)으로 거절되고, 그런 파일 교체가 진행 중이면 끝날 때까지 시작하지 않는다(무결성 §3-1).
    final operation = Future<bool>.microtask(
      () => LocalDbService.runBackgroundWork(
        () => _execute(confirmedBy, acceptGaps),
      ),
    );
    _operation = operation;
    notifyListeners();
    return operation;
  }

  Future<bool> _execute(String confirmedBy, bool acceptGaps) async {
    _notice = null;
    _leaseLost = false;
    _waitingForWorker = false;
    _executionGeneration = _scopeGeneration?.call();
    _idle
      ..reset()
      ..start();
    _progressTimer = Timer.periodic(pollInterval, (_) {
      final limit = state == RebuildStates.preparingBackup
          ? const Duration(minutes: 15)
          : stallTimeout;
      if (_idle.elapsed >= limit && _cancelReason == null) {
        requestPause('progress_timeout');
      }
      unawaited(refresh());
    });
    var admitted = false;
    try {
      _executionScope = await _scope();
      return await SyncOperationAdmission.runPersonal(
        () async {
          admitted = true;
          if (!await _store.acquireLease(
            'rebuild',
            _leaseOwner,
            const Duration(minutes: 2),
          )) {
            _waitingForWorker = true;
            _notice = '다른 작업이 끝나기를 기다리고 있어요. 잠시 뒤 상태를 다시 확인해 주세요.';
            return false;
          }
          _leaseHeld = true;
          _startLeaseHeartbeat();
          // 개인 세대가 아직 없으면(처음 쓰는 개인 DB) 배타권 아래에서 만든 뒤 그 범위로 실행한다.
          await _write((personal) async {
            await PersonalRebuildState.ensureGeneration(personal);
          });
          await _ensureAdopted();
          _executionScope = await _scope();
          await load();
          if (RebuildStates.terminalOk.contains(state)) return true;
          await SyncOperationAdmission.checkOwnership();
          final localAccess = await personalCheck?.call();
          if (localAccess != RebuildPersonalAccess.ready) {
            _notice = localAccess == null
                ? '개인 자료 확인을 시작하지 못했어요. 잠시 뒤 다시 시도해 주세요.'
                : '개인 자료 범위를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
            return false;
          }
          await _refreshSharingProgress();
          if (acceptGaps) {
            if (state != RebuildStates.validating) return false;
            await _commit(finishedWithGaps: true);
          } else {
            // A validated checkpoint resumes validation, without fetching or
            // replacing the initial backup. Gaps remain explicitly user-confirmed.
            final validateOnly =
                _job?['list_complete'] == 1 &&
                (state == RebuildStates.validating ||
                    state == RebuildStates.committing ||
                    const {
                      'validate',
                      'commit',
                      'committing',
                    }.contains(_job?['phase']));
            if (validateOnly) {
              await _finishCollected(await _storedOutcome());
            } else {
              if (_job == null || state == 'abandoned') {
                // 판정을 거치지 않고 붙은 객체가 [시작]을 받는 옛 경로를 닫는다. 지금 다시 판정해서 필요 없으면
                // 새 수집 run 을 만들지 않는다(추정하지 않는다). 판정·기준선 쓰기는 이미 잡은 배타권 안에서 한다.
                if (!await required()) {
                  await load();
                  return true;
                }
                await _insertRow();
              }
              await _save({
                'state': RebuildStates.awaitingConfirmation,
                'confirmed_at': _job?['confirmed_at'] ?? isoUtc(DateTime.now()),
                'last_error': null,
              });
              await _runToCompletion();
            }
          }
          return RebuildStates.terminalOk.contains(state);
        },
        false,
        openStore: () async => _store,
        // 모드 전환 등이 DB 연결 닫기를 요청하면 다음 확인 지점에서 멈춘다(같은 run 은 다음 실행 때 이어서).
        stopRequested: () =>
            _cancelReason != null ||
            _leaseLost ||
            LocalDbService.closeRequested,
        validateScope: _validateScope,
        onProgress: _progress,
      );
    } catch (e) {
      if (_leaseHeld && _job != null) {
        try {
          await _ensureRow(
            state: RebuildStates.paused,
            error: _cancelReason ?? (_leaseLost ? 'rebuild_lease_lost' : '$e'),
          );
        } catch (_) {
          _notice = '다른 작업이 먼저 진행 중이거나 저장 공간을 확인하지 못했어요. 상태를 다시 확인해 주세요.';
        }
      } else {
        _notice = '초기화를 시작하지 못했어요. 상태를 다시 확인해 주세요.';
      }
      return false;
    } finally {
      _progressTimer?.cancel();
      _leaseHeartbeat?.cancel();
      _idle.stop();
      if (_leaseHeld) {
        try {
          await _store.releaseLease('rebuild', _leaseOwner);
        } catch (_) {}
      }
      _leaseHeld = false;
      _operation = null;
      if (!admitted) {
        _waitingForWorker = true;
        _notice = '다른 동기화가 끝나기를 기다리고 있어요. 잠시 뒤 상태를 다시 확인해 주세요.';
      }
      if (_cancelReason != null && state == RebuildStates.paused) {
        _notice = null;
      }
      if (!RebuildStates.terminalOk.contains(state) &&
          _notice == null &&
          _job == null) {
        _notice = '다른 동기화가 끝난 뒤 다시 시도해 주세요.';
      }
      notifyListeners();
    }
  }

  /// Do not publish paused until the old future drains. Late responses cannot
  /// become a second writer, and the UI keeps saying "중단 확인 중" meanwhile.
  void requestPause([String reason = 'user_paused']) {
    if (!isExecuting || _cancelReason != null) return;
    _cancelReason = reason;
    _notice = reason == 'progress_timeout'
        ? '한동안 진행이 없어 멈추는 중이에요. 하던 작업이 끝나기를 기다리고 있어요.'
        : '멈추는 중이에요. 하던 작업이 끝나기를 기다리고 있어요.';
    if (_collecting) _engine.cancel();
    notifyListeners();
  }

  Future<void> pause(String reason) async {
    await _save({'state': RebuildStates.paused, 'last_error': reason});
  }

  void _startLeaseHeartbeat() {
    _leaseHeartbeat?.cancel();
    _leaseHeartbeat = Timer.periodic(const Duration(seconds: 30), (_) async {
      try {
        if (await _store.renewLease(
          'rebuild',
          _leaseOwner,
          const Duration(minutes: 2),
        )) {
          return;
        }
      } catch (_) {}
      _leaseLost = true;
      requestPause('rebuild_lease_lost');
    });
  }

  Future<RebuildRunOutcome> _storedOutcome() async {
    final runId = _job!['run_id'] as String;
    await _readCounts();
    final gaps = await PersonalRebuildState.failedPermanentIds(
      await _personal,
      runId,
    );
    return RebuildRunOutcome(
      listComplete: _job?['list_complete'] == 1,
      fetched: counts()['fetched'] ?? 0,
      permanentFailures: gaps,
      orphanCount: counts()['orphan_preserved'] ?? 0,
    );
  }

  Future<void> _runToCompletion() async {
    final runId = _job!['run_id'] as String;
    // 백업.
    await _save({'state': RebuildStates.preparingBackup, 'phase': 'backup'});
    final backup = await _doBackup(runId);
    await SyncOperationAdmission.checkOwnership();
    if (!backup.ok) {
      await _save({
        'state': RebuildStates.failed,
        'last_error': 'backup_failure:${backup.failureKind.name}',
      });
      _notice = rebuildBackupFailureMessage(backup.failureKind);
      notifyListeners();
      return;
    }
    final ref = backup.ref;
    final digest = ref != null && _backupOverride == null && await File(ref).exists()
        ? await _fileSha(ref)
        : null;
    await _save({
      'backup_ref': backup.ref,
      'backup_check': backup.check,
      'backup_sha256': ?digest,
    });
    // 실행.
    await _save({
      'state': RebuildStates.running,
      'phase': 'collect',
      'list_complete': 0,
      'started_at': _job?['started_at'] ?? isoUtc(DateTime.now()),
    });
    late final RebuildRunOutcome outcome;
    try {
      _collecting = true;
      try {
        outcome = await _engine.run(runId: runId);
      } finally {
        _collecting = false;
        _viewRevision++; // Discard a polling read still in flight.
      }
      await SyncOperationAdmission.checkOwnership();
    } catch (e) {
      if (_cancelReason != null || _leaseLost) rethrow;
      final msg = '$e';
      if (msg.contains('paused') ||
          msg.contains('revoked') ||
          msg.contains('logout')) {
        await _save({'state': RebuildStates.paused, 'last_error': msg});
      } else {
        await _save({'state': RebuildStates.failed, 'last_error': msg});
      }
      notifyListeners();
      return;
    }
    if (outcome.detailRetriesPaused) {
      await load();
      return;
    }
    await _finishCollected(outcome);
  }

  Future<void> _finishCollected(RebuildRunOutcome outcome) async {
    await SyncOperationAdmission.checkOwnership();
    final runId = _job!['run_id'] as String;
    if (!outcome.listComplete) {
      await _save({
        'state': RebuildStates.failed,
        'last_error': 'list_incomplete',
      });
      _notice = '전체 신고를 확인하지 못했어요. 다시 시도해 주세요.';
      notifyListeners();
      return;
    }
    final personal = await _personal;
    final itemCounts = await PersonalRebuildState.itemCounts(personal, runId);
    final fetchedCount = itemCounts['fetched'] ?? 0;
    if (fetchedCount != outcome.fetched) {
      await _save({
        'state': RebuildStates.paused,
        'last_error': 'rebuild_personal_count_mismatch',
      });
      return;
    }
    final unfinished = itemCounts.entries
        .where((e) => e.key != 'fetched' && e.key != 'failed_permanent')
        .fold<int>(0, (sum, e) => sum + e.value);
    if (unfinished != 0) {
      await _save({
        'state': RebuildStates.paused,
        'last_error': 'rebuild_items_pending',
      });
      _notice = '다시 시도할 신고가 남아 있어요. 이어서 진행하면 계속 가져와요.';
      notifyListeners();
      return;
    }
    // 고정 시점에 제안한 누락 집합을 행으로 남긴다. 수락할 때 실제 누락 집합과 한 건씩 대조한다.
    await _write(
      (ptx) => PersonalRebuildState.replaceOfferedGaps(
        ptx,
        runId,
        outcome.permanentFailures,
      ),
    );
    await _save({
      'state': RebuildStates.validating,
      'phase': 'validate',
      'list_complete': 1,
      'counts_json': jsonEncode({
        'fetched': outcome.fetched,
        'orphan_preserved': outcome.orphanCount,
        'failed_permanent': outcome.permanentFailures.length,
      }),
    });
    if (outcome.permanentFailures.isNotEmpty) {
      _notice =
          '가져오지 못한 신고 ${outcome.permanentFailures.length}건이 있어요. 확인한 뒤 계속할 수 있어요.';
      notifyListeners();
      return;
    }
    await _commit(finishedWithGaps: false);
  }

  Future<void> _commit({required bool finishedWithGaps}) async {
    final generation = _scopeGeneration?.call();
    await SyncOperationAdmission.checkOwnership();
    final runId = _job!['run_id'] as String;
    final scope = await _scope();
    await SyncOperationAdmission.checkOwnership();
    var sharedPending = false;
    try {
      // 공유 tx(배타권·lease 확인과 원 공유 staging 읽기) → 개인 tx(검증과 완료 한 번에 commit).
      // 완료는 공유 쓰기를 기다리지 않는다. 공유 쪽 게시 근거는 개인 commit 뒤에 따로 남기고,
      // 못 남겨도 개인 완료는 그대로이며 개인 `publish` 근거로 다음 기동·주기 작업이 다시 남긴다.
      await _store.transaction((shared) async {
        await _assertLease(shared);
        await SyncOperationAdmission.checkOwnership(executor: shared);
        if (generation != _scopeGeneration?.call()) {
          throw StateError('rebuild_generation_changed');
        }
        final staging =
            (await shared.rawQuery(
                  'SELECT COUNT(*) n FROM report_latest_staging WHERE run_id=?',
                  [runId],
                )).single['n']
                as int;
        final personal = await _personal;
        await personal.transaction((tx) async {
          final job = await PersonalRebuildState.readJob(tx, runId);
          if (job == null) throw StateError('rebuild_job_missing');
          if (job['list_complete'] != 1 ||
              job['state'] != RebuildStates.validating ||
              job['generation'] != scope['generation'] ||
              job['source_account_namespace'] !=
                  scope['source_account_namespace'] ||
              await PersonalRebuildState.generation(tx) != scope['generation']) {
            throw StateError('rebuild_scope_or_state_changed');
          }
          final itemCounts = await PersonalRebuildState.itemCounts(tx, runId);
          final pending = itemCounts.entries
              .where((e) => e.key != 'fetched' && e.key != 'failed_permanent')
              .fold<int>(0, (sum, e) => sum + e.value);
          if (pending != 0) throw StateError('rebuild_items_pending');
          final ids = await PersonalRebuildState.failedPermanentIds(tx, runId);
          final offered = await PersonalRebuildState.offeredGapIds(tx, runId);
          if ((!finishedWithGaps && ids.isNotEmpty) ||
              (finishedWithGaps &&
                  (ids.isEmpty ||
                      jsonEncode(ids) != jsonEncode(offered)))) {
            throw StateError('rebuild_gaps_changed');
          }
          await _requirePersonalCommits(tx, runId, scope);
          if (generation != _scopeGeneration?.call()) {
            throw StateError('rebuild_generation_changed');
          }
          final now = isoUtc(DateTime.now());
          if (staging > 0) {
            sharedPending = true;
            await tx.insert('sync_meta', {
              'key': PersonalRebuildState.publishKey(runId),
              'value': jsonEncode({
                'run_id': runId,
                'generation': scope['generation'],
                'state': 'pending',
                'updated_at': now,
              }),
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
          await PersonalRebuildState.updateJob(tx, runId, {
            'state': finishedWithGaps
                ? RebuildStates.completedWithGaps
                : RebuildStates.completed,
            'phase': 'done',
            'completed_at': now,
            'updated_at': now,
            if (finishedWithGaps) 'gaps_accepted_at': now,
          });
        });
      });
      await load();
      if (sharedPending) await _reconcilePublication(runId);
      await _refreshSharingProgress();
      _notice = null;
    } catch (e) {
      await pause('$e');
      _notice = '가져온 개인 자료는 저장돼 있어요. 완료 확인을 마치지 못했어요. 이어서 진행해 주세요.';
    }
    notifyListeners();
  }

  /// 개인 완료 뒤 공유 쪽에 원 run 의 게시 근거만 남기고 기존 업로드 wake 를 부른다. 실패는 개인 완료를 되돌리지 않고
  /// 개인 `publish` 근거(`pending`)가 남아 있어 다음 기동·주기 작업이 다시 시도한다(이슈 152, 검토서 5).
  /// 공유 staging 이 없으면(공유 DB 교체·새 DB) 게시할 것이 없으므로 근거를 남기지 않고 `none` 으로 닫는다.
  Future<void> _reconcilePublication(String runId) async {
    try {
      final personal = await _personal;
      final raw = (await personal.query(
        'sync_meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: [PersonalRebuildState.publishKey(runId)],
      )).firstOrNull?['value'];
      if (raw is! String) return;
      if ((jsonDecode(raw) as Map)['state'] != 'pending') return;
      var staged = 0;
      final dataset = await _localDatasetId(); // 공유 tx 를 열기 전에 읽는다(같은 DB 를 tx 안에서 다시 열면 잠긴다)
      // 공유 근거와 개인 인계 표시를 같은 배타권·같은 순서(공유 → 개인)로 남긴다.
      await _writeAdmittedWithShared((shared, tx) async {
        final current = (await tx.query(
          'sync_meta',
          columns: ['value'],
          where: 'key=?',
          whereArgs: [PersonalRebuildState.publishKey(runId)],
        )).firstOrNull?['value'];
        if (current is! String) return;
        final evidence = Map<String, Object?>.from(jsonDecode(current) as Map);
        if (evidence['state'] != 'pending') return;
        staged =
            (await shared.rawQuery(
                  'SELECT COUNT(*) n FROM report_latest_staging WHERE run_id=?',
                  [runId],
                )).single['n']
                as int;
        if (staged > 0) {
          await _store.setMeta(
            'rebuild_shared_pending_v1:$runId',
            jsonEncode({
              'run_id': runId,
              'local_dataset_id': dataset,
              'state': 'pending',
              'updated_at': isoUtc(DateTime.now()),
              'origin': 'personal_v2',
            }),
            shared,
          );
        }
        await tx.insert('sync_meta', {
          'key': PersonalRebuildState.publishKey(runId),
          'value': jsonEncode({
            ...evidence,
            'state': staged > 0 ? 'handed' : 'none',
            'updated_at': isoUtc(DateTime.now()),
          }),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });
      if (staged > 0) onSharingPending?.call(runId);
    } catch (_) {
      // 개인 완료는 유지한다. 개인 publish 근거가 pending 으로 남아 다음에 다시 시도한다.
    }
  }

  Future<void> _requirePersonalCommits(
    DatabaseExecutor personal,
    String run,
    Map<String, Object?> scope,
  ) async {
    var after = '';
    while (true) {
      final ids = await PersonalRebuildState.itemIdsInStates(
        personal,
        run,
        {'fetched'},
        after: after,
      );
      if (ids.isEmpty) break;
      final items = await PersonalRebuildState.readItems(personal, run, ids);
      for (final id in ids) {
        final proof = items[id]?['proof'];
        if (proof == null) throw StateError('rebuild_personal_commit_missing');
        final expected = {
          'run_id': run,
          'generation': scope['generation'],
          ...await readRebuildPersonalCommit(personal, id),
        };
        if (canonicalJson(proof) != canonicalJson(expected)) {
          throw StateError('rebuild_personal_commit_changed');
        }
      }
      after = ids.last;
    }
  }

  Future<void> _refreshSharingProgress() async {
    try {
      await _readSharingProgress();
    } catch (error) {
      _sharingProgress = RebuildSharingProgress(
        RebuildSharingPhase.unknown,
        reasonCode: 'sharing_state_unavailable:${error.runtimeType}',
      );
    }
  }

  Future<void> _readSharingProgress() async {
    // 기본 수집 엔진과 같은 판정으로 읽는다(넘겨받은 서비스, 없으면 이 isolate의 판정).
    final judge = await _defaultJudge(sharing, _store)();
    final session = await SyncEngine.openCommunitySession();
    final draft = await LocalCaptureDraft.beforeFetch(
      sharing: judge,
      store: _store,
      projectNamespace: session.projectNamespace,
    );
    if (!draft.hasKnownGrant) {
      _sharingProgress = RebuildSharingProgress(
        draft.sharingStopReason == 'ownership_blocked'
            ? RebuildSharingPhase.blocked
            // 공유 쪽이 정해지지 않았으면(판정 없음·읽기 실패) 연동 안 함으로 보이지 않는다.
            : draft.sharingSettled
            ? RebuildSharingPhase.notSelected
            : RebuildSharingPhase.unknown,
        reasonCode: draft.sharingStopReason,
      );
    } else {
      _sharingProgress = const RebuildSharingProgress(
        RebuildSharingPhase.pending,
        reasonCode: 'normal_receipt_pending',
      );
      if (!RebuildStates.terminalOk.contains(state) || _job == null) return;
      final local = draft.scope!, origin = local.localOrigin!;
      final scope = ShareUploadScope(
        projectNamespace: local.projectNamespace,
        ownerId: origin.ownerId!,
        datasetKey: origin.datasetKey!,
        localDatasetId: local.localDatasetId,
        consentGrantId: origin.consentGrantId!,
      );
      final hasState = (await _store.db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE name='v3_client_state'",
      )).isNotEmpty;
      final sqlState = SqlV3State.readOnly(
        _store.db,
        v3StateScope(
          owner: scope.ownerId,
          dataset: scope.datasetKey,
          local: scope.localDatasetId,
        ),
      );
      var after = '', total = 0, confirmed = 0;
      while (true) {
        final rows = await _store.db.rawQuery(
          'SELECT j.* FROM report_latest_staging s JOIN source_journal j ON j.event_id=s.event_id WHERE s.run_id=? AND s.source_report_id>? ORDER BY s.source_report_id LIMIT 200',
          [_job!['run_id'], after],
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          total++;
          if (!sameGrantObservationScope(
            observation: row,
            localDatasetId: scope.localDatasetId,
            context: local.context,
            projectNamespace: scope.projectNamespace,
          )) {
            pendingUploads = null;
            _sharingProgress = const RebuildSharingProgress(
              RebuildSharingPhase.blocked,
              reasonCode: 'original_grant_changed',
            );
            return;
          }
          final observation = await readNormalObservation(
            _store.db,
            scope,
            row['source_report_id'] as String,
          );
          if (hasState &&
              observation != null &&
              await normalCompletionReference(
                    db: _store.db,
                    state: sqlState,
                    scope: scope,
                    observation: observation,
                  ) !=
                  null) {
            confirmed++;
          }
        }
        after = rows.last['source_report_id'] as String;
      }
      pendingUploads = total - confirmed;
      if (total > 0 && confirmed == total) {
        _sharingProgress = const RebuildSharingProgress(
          RebuildSharingPhase.confirmed,
        );
      }
      if (total == 0) {
        _sharingProgress = const RebuildSharingProgress(
          RebuildSharingPhase.notSelected,
          reasonCode: 'no_original_grant_observations',
        );
      }
    }
  }

  Future<RebuildBackupResult> _doBackup(String runId) async {
    final original = _job?['backup_ref'] as String?;
    if (original != null && _job?['backup_check'] == 'ok') {
      // 같은 이름의 다른 정상 SQLite 로 바뀐 백업은 받지 않는다: 기록한 digest 와 같아야 한다(검수 P2-3).
      final expected = _job?['backup_sha256'] as String?;
      if (_backupOverride != null ||
          (await _validBackup(original) &&
              (expected == null || await _fileSha(original) == expected))) {
        return RebuildBackupResult(ok: true, ref: original, check: 'ok');
      }
      return const RebuildBackupResult(
        ok: false,
        error: 'backup_missing_or_invalid',
      );
    }
    final backupOverride = _backupOverride;
    if (backupOverride != null) {
      try {
        return await backupOverride(runId);
      } catch (e) {
        return RebuildBackupResult(ok: false, error: 'backup_failed', cause: e);
      }
    }
    try {
      final personalPath = await _personalDbPath?.call();
      if (personalPath == null || personalPath.isEmpty) {
        return const RebuildBackupResult(ok: false, error: 'no_personal_db');
      }
      final dir = p.join(p.dirname(personalPath), 'backups');
      final dest = p.join(dir, 'pre-rebuild-$runId.db');
      // The destination owns the exchange, not the live personal DB: the source
      // stays on its read snapshot so this rebuild's own work guard is not
      // conflicted. Android refuses every write below the DB root without the
      // lease, so the folder, the snapshot copy and the rename all share it.
      return await DatabaseStorage.withExchange(dest, () async {
        await DatabaseFiles.ensureDirectory(Directory(dir));
        // Recover a completed snapshot whose job update was interrupted. Never
        // overwrite it with an already partially rebuilt personal database.
        if (await File(dest).exists()) {
          return await _validBackup(dest)
              ? RebuildBackupResult(ok: true, ref: dest, check: 'ok')
              : const RebuildBackupResult(
                  ok: false,
                  error: 'backup_missing_or_invalid',
                );
        }
        final temporary = '$dest.${newUuidV4()}.tmp';
        try {
          final personal = await LocalDbService.db;
          if (File(personal.path).absolute.path !=
              File(personalPath).absolute.path) {
            throw StateError('rebuild_personal_db_changed');
          }
          // Keep the original managed source connection/file lease alive and
          // copy one read snapshot. Exchanging the live source would conflict
          // with this very rebuild's background-work guard.
          await personal.transaction(
            (snapshot) => copyReadOnlyDatabaseSnapshot(
              personalPath,
              temporary,
              sourceSnapshot: snapshot,
            ),
            exclusive: false,
          );
          await SyncOperationAdmission.protectWrite(() async {
            if (await File(dest).exists()) {
              throw StateError('backup_already_exists');
            }
            await DatabaseFiles.rename(File(temporary), File(dest));
          });
        } catch (e) {
          return RebuildBackupResult(
            ok: false,
            error: 'backup_failed',
            cause: e,
          );
        }
        return RebuildBackupResult(ok: true, ref: dest, check: 'ok');
      });
    } catch (e) {
      return RebuildBackupResult(ok: false, error: 'backup_failed', cause: e);
    }
  }

  Future<bool> _validBackup(String path) async {
    if (!await File(path).exists()) return false;
    Database? copy;
    try {
      copy = await openAppDatabase(path, readOnly: true);
      final result = await copy.rawQuery('PRAGMA integrity_check');
      return result.length == 1 && result.single.values.single == 'ok';
    } catch (_) {
      return false;
    } finally {
      await copy?.close();
    }
  }

  Future<void> _insertRow() async {
    await _write((personal) async {
      final s = await _scope(personal);
      final row = {
        'run_id': _newRunId(),
        'required_version': s['required_version'],
        'generation': s['generation'],
        'source_account_namespace': s['source_account_namespace'],
        'state': RebuildStates.required,
        'updated_at': isoUtc(DateTime.now()),
        'list_complete': 0,
        'counts_json': '{}',
      };
      await PersonalRebuildState.insertJob(personal, _scopeKey(s), row);
    });
    await load();
  }

  Future<void> _ensureRow({required String state, String? error}) async {
    if (_job == null) {
      await _insertRow();
    }
    await _save({'state': state, 'last_error': ?error});
  }

  /// 진행 표시용 건수.
  Map<String, int> counts() {
    try {
      final json = jsonDecode((_job?['counts_json'] ?? '{}') as String) as Map;
      return json.map((k, v) => MapEntry('$k', (v as num?)?.toInt() ?? 0));
    } catch (_) {
      return {};
    }
  }
}
