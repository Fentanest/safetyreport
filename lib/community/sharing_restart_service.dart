// D274 "공유 새로 시작" — 살아 있는 프로세스 쪽(설계 v4.5 §1.2·§1.3·§2.1·§2.7). 화면 상태 하나를 들고
// (`state`), 멈춘 공유 화면에서 제안 판정을 하고(`evaluate`), 사용자가 확인하면 확인 기록만 쓴다(`confirm`).
// 이 프로세스에서는 아무것도 옮기지 않는다 — 다음 시작의 main() 단계가 다시 판정하고 옮긴다(case 51).
//
// 실패를 삼키지 않는다: 판독 실패는 "알 수 없음"(제안 0)이고, 확인 기록 쓰기 실패는 승인된 문구(D273 둘째)로
// 보이며 error 진단을 남긴다. 원시 행·계정 값은 진단에 넣지 않는다.
import 'dart:io';
import 'dart:math' show Random;

import 'package:app_file_storage/app_file_storage.dart'
    show DatabaseStorage, TransferChannel;
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show getDatabasesPath;

import '../services/app_storage_scope.dart';
import '../services/community_auth_config.dart';
import '../services/control_bootstrap_inspection.dart';
import '../services/sharing_restart_facts.dart';
import '../services/sharing_restart_judge.dart';
import '../services/sharing_restart_native.dart';
import '../services/sharing_restart_request.dart';
import '../services/shared_history_upload_obligations.dart';
import '../services/transfer_family.g.dart';
import '../services/transfer_intake.dart';
import '../services/runner_legacy_transfer_evidence.dart';
import '../services/transfer_intake_runner.dart';
import '../services/transfer_owner_facts.dart';
import '../services/unbound_legacy_restart_judge.dart';
import 'installation_identity_port.dart';
import 'community_store.dart' show communityStoreFileName;
import 'diagnostics/runtime_diagnostics.dart';
import 'sharing_restart_state.dart';

/// 카카오 연결 끊김 확인(D298).
typedef RestartUnlinkProbe = Future<RestartUnlinkCheck> Function();

final class SharingRestartService {
  SharingRestartService({
    SharingRestartNative? native,
    SharedHistoryRestartChannel? sharedHistory,
    Future<SharedUploadObligations> Function(String?)? readSharedUpload,
    SharingRestartRequestStore? requests,
    Future<SharingRestartFacts> Function()? readFacts,
    FlutterSecureStorage? secure,
    CommunityAuthConfig? authConfig,
    this.unlinkProbe,
    Future<String?> Function()? readPersonalMember,
    String Function()? newId,
    int Function()? nowSec,
    bool? android,
    TransferDecision? Function()? startupDecision,
  }) : _native = native ?? ChannelSharingRestartNative(),
       _sharedHistory = sharedHistory ?? SharedHistoryRestartChannel(),
       _readSharedUpload = readSharedUpload,
       _requests = requests ?? SharingRestartRequestStore(),
       _readFactsOverride = readFacts,
       _secure =
           secure ??
           const FlutterSecureStorage(
             aOptions: appSecureStorageOptions,
             iOptions: appIosSecureStorageOptions,
           ),
       _authConfig = authConfig,
       _readPersonalMember =
           readPersonalMember ?? readPersonalKakaoMemberForRestart,
       _newId = newId,
       _nowSec =
           nowSec ??
           (() => DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000),
       _android = android ?? Platform.isAndroid,
       _requiresStartupEvidence = startupDecision == null,
       _startupDecision =
           startupDecision ??
           (() => MainProcessTransferEvidence.outcome?.decision);

  static final instance = SharingRestartService();

  final SharingRestartNative _native;
  final SharedHistoryRestartChannel _sharedHistory;
  final Future<SharedUploadObligations> Function(String?)? _readSharedUpload;
  final SharingRestartRequestStore _requests;
  final Future<SharingRestartFacts> Function()? _readFactsOverride;
  final FlutterSecureStorage _secure;
  final CommunityAuthConfig? _authConfig;
  final Future<String?> Function() _readPersonalMember;
  RestartUnlinkProbe? unlinkProbe;
  final String Function()? _newId;
  final int Function() _nowSec;
  final bool _android;
  final bool _requiresStartupEvidence;
  final TransferDecision? Function() _startupDecision;

  /// 화면이 그리는 상태. null = 그릴 것 없음.
  final state = ValueNotifier<CommunityRestartState?>(null);

  /// V4 설정/업로드 패널 공통 제안 상태(Neon ③ 안 A). [state]가 non-null이면 null.
  final setupOffer = ValueNotifier<SharingSetupRestartOffer?>(null);

  /// 마지막 `evaluateForSharingSetup()`이 C4 선행 의무 잔존(`outstanding` / `unlinkNoticePending`)으로
  /// 제안을 열지 못했는지 여부.
  final setupBlockedByObligations = ValueNotifier<bool>(false);

  /// 이번 제안의 판정(확인 때 기록에 남긴다).
  RestartOffered? _offered;
  Future<void>? _evaluating;

  bool _startupLoaded = false;

  /// 이번 시작의 재시작 단계 결과를 화면 상태로 한 번 옮긴다(main이 기록한 F6 결과, main.dart는 고치지 않는다).
  /// 이번 시작에 적용·미적용된 것만 남긴다. 이미 판정한 상태가 있으면 덮지 않는다.
  void loadStartup([TransferIntakeOutcome? outcome]) {
    if (_startupLoaded) return;
    final o = outcome ?? MainProcessTransferEvidence.outcome;
    if (o == null) return;
    _startupLoaded = true;
    state.value ??= startupState(o.restart);
  }

  /// 시작 단계 결과 → 화면 상태(설계 §2.4 보탬 ①·②).
  @visibleForTesting
  static CommunityRestartState? startupState(SharingRestartStep step) =>
      switch (step) {
        RestartStepNone() || RestartStepApplied() => null,
        // 연결 해제는 CommunityGate의 기존 안내가 맡는다.
        RestartStepNotApplied(reason: null || SharingRestartRefusal.kakaoUnlinked) =>
          null,
        RestartStepNotApplied(:final reason?) => CommunityRestartNotApplied(
          reason,
        ),
        RestartStepFailed(:final failure)
            when failure.code == SharingRestartStepFailure.requestUnreadable =>
          const CommunityRestartRequestUnreadable(),
        // 확인 기록은 `requested`로 남아 다음 시작이 다시 한다. 첫 실패만 "다시 열면 새로 시작돼요"가 맞는 약속이다.
        RestartStepFailed(failedStarts: 1) =>
          const CommunityRestartPendingRelaunch(),
        RestartStepFailed() => const CommunityRestartRepeatedFailure(),
      };

  /// 멈춘 공유 화면에서 제안할지 판정한다. 이미 확인했거나(다음 시작 대기) 시작 단계 결과를 보이는 중이면
  /// 다시 판정하지 않는다. 같은 때 두 번 불리면 하나로 묶는다.
  Future<void> evaluate() =>
      _evaluating ??= _evaluate().whenComplete(() => _evaluating = null);

  Future<SharedHistoryRestartEvidence> _readRestartEvidence(
    SharedHistoryCapture capture,
  ) async => readSharedHistoryRestartEvidence(
    capture.snapshotPath,
    _secure,
    captureRetryPath: capture.captureRetryPath,
    prefs: await SharedPreferences.getInstance(),
  );

  /// Keep the existing offer, deletion, handling, and request states in their usual order.
  Future<SharingSetupRestartOffer?> evaluateForSharingSetup() async {
    if (!_android) {
      setupOffer.value = null;
      setupBlockedByObligations.value = false;
      return null;
    }
    await evaluate();
    if (state.value != null) {
      setupOffer.value = null;
      setupBlockedByObligations.value = false;
      return null;
    }
    var blockedByObligations = false;
    try {
      final offer = await _readSetupOffer(
        (capture, unboundReason) async => SharingSetupRestartOffer(
          capture.sourceRef,
          unboundReason: unboundReason,
        ),
        onObligationsBlocked: () => blockedByObligations = true,
      );
      setupOffer.value = offer;
      setupBlockedByObligations.value = offer == null && blockedByObligations;
      return offer;
    } on Exception {
      _setupReadFailed('sharing_restart_setup_read_failed');
      setupOffer.value = null;
      setupBlockedByObligations.value = false;
      return null;
    }
  }

  Future<T?> _readSetupOffer<T>(
    Future<T?> Function(
      SharedHistoryCapture capture,
      UnboundLegacySourceReason? unboundReason,
    )
    use, {
    void Function()? onObligationsBlocked,
  }) async {
    final original = await _native.eligibility();
    final isAbsentFamilyReason =
        original is NativeEligibilityNotEligible &&
        const {
          SharingRestartRefusal.controlFamilyLost,
          SharingRestartRefusal.legacyAdoptionInProgress,
        }.contains(original.reason);
    final isHealthyReason =
        original is NativeEligibilityNotEligible &&
        original.reason == SharingRestartRefusal.healthy;
    if (!isAbsentFamilyReason && !isHealthyReason) {
      return null;
    }
    if (_startupDecision() is! NotTransferred) return null;
    if (_requiresStartupEvidence) {
      final startup = MainProcessTransferEvidence.outcome;
      final evidence = startup?.evidence;
      if (startup?.failure != null ||
          evidence == null ||
          sharedHistoryTransferReadFailed(evidence)) {
        _setupReadFailed('sharing_restart_setup_transfer_unreadable');
        return null;
      }
    }
    // The V4 obligation reader checks the saved unlink state without
    // contacting the server or applying the unlink.
    final facts = await _readFacts(strictSharedHistory: true);
    if (sharedHistoryRestartBlock(facts) != null ||
        facts.unlink == RestartUnlinkCheck.unknown) {
      return null;
    }
    return _sharedHistory.withCapture((read) async {
      if (read is SharedHistoryUnknown) {
        _setupReadFailed('sharing_restart_setup_source_unreadable');
        return null;
      }
      if (read is SharedHistoryOutstanding) {
        onObligationsBlocked?.call();
        return null;
      }
      if (read is! SharedHistoryCapture) return null;
      // 1:1 상호 배타 검증 (Opus N2 + Neon ②):
      // - healthy는 오직 unboundFresh만 허용 (absentFamily 거부)
      // - controlFamilyLost / legacyAdoptionInProgress는 오직 absentFamily만 허용 (unboundFresh 거부)
      final isUnboundFresh =
          read.kind == SharedHistoryEvidenceKind.unboundFresh;
      if (isHealthyReason != isUnboundFresh) {
        return null;
      }
      UnboundLegacySourceReason? unboundReason;
      if (isUnboundFresh) {
        final snapshotPath = read.snapshotPath;
        if (snapshotPath == null) return null;
        final verdict = await classifyUnboundLegacyUnadoptable(
          snapshotPath: snapshotPath,
          secure: _secure,
          prefs: await SharedPreferences.getInstance(),
          authConfig: _authConfig,
          readPersonalMember: _readPersonalMember,
        );
        if (verdict is UnboundLegacyUnknown) {
          _setupReadFailed('sharing_restart_setup_unbound_unreadable');
          return null;
        }
        if (verdict is! UnboundLegacyPermanent) return null;
        unboundReason = verdict.reason;
      }
      final override = _readSharedUpload;
      final (
        obligations: obligations,
        unlinkNoticePending: unlinkNoticePending,
      ) = override == null
          ? await _readRestartEvidence(read)
          : (
              obligations: await override(read.snapshotPath),
              unlinkNoticePending: false,
            );
      if (obligations == SharedUploadObligations.unknown) {
        _setupReadFailed('sharing_restart_setup_obligations_unreadable');
        return null;
      }
      if (unlinkNoticePending || obligations != SharedUploadObligations.idle) {
        onObligationsBlocked?.call();
        return null;
      }
      return use(read, unboundReason);
    });
  }

  static void _setupReadFailed(String code) => RuntimeDiagnostics.emit(
    RuntimeDiagEvent.channel, RuntimeDiagStage.error, code: code,
  );

  Future<void> _evaluate() async {
    loadStartup();
    final current = state.value;
    if (current is CommunityRestartPendingRelaunch ||
        current is CommunityRestartRequestUnreadable ||
        current is CommunityRestartRepeatedFailure ||
        current is CommunityRestartNotApplied) {
      return;
    }
    final pending = await _requests.read();
    switch (pending) {
      case RestartRequestPresent(:final record)
          when record.state == SharingRestartRequestState.requested:
        state.value = record.failedStarts >= 2
            ? const CommunityRestartRepeatedFailure()
            : const CommunityRestartPendingRelaunch();
        return;
      case RestartRequestUnreadable():
        state.value = const CommunityRestartRequestUnreadable();
        return;
      default:
    }
    final native = await _native.eligibility();
    var facts = await _readFacts();
    var offer = judgeRestartOffer(native, facts);
    if (offer is RestartOffered && _readFactsOverride == null) {
      facts = _withUnlink(facts, await _probeUnlink());
      offer = judgeRestartOffer(native, facts);
    }
    // 총괄 결정 2: 끊김 확인이 "알 수 없음"이면 한 번 더 확인한다(그래도 모르면 그대로 제안).
    if (offer is RestartOffered && facts.unlink == RestartUnlinkCheck.unknown) {
      facts = _withUnlink(facts, await _probeUnlink());
      offer = judgeRestartOffer(native, facts);
    }
    switch (offer) {
      case RestartOffered():
        _offered = offer;
        state.value = CommunityRestartOffered(offer.verdict);
      case RestartNeedsDeletionFirst():
        _offered = null;
        state.value = const CommunityRestartDeletionFirst();
      case RestartNotOffered() ||
          RestartOfferUnknown() ||
          RestartNeedsUnlinkHandling():
        // 제안하지 않는다. 끊김 처리(D290·D296)는 그 담당 흐름이 보인다.
        _offered = null;
        if (state.value is CommunityRestartOffered ||
            state.value is CommunityRestartDeletionFirst) {
          state.value = null;
        }
    }
  }

  /// 사용자가 확인 창에서 [새로 시작]을 눌렀다. 확인 기록만 쓴다(옮기는 것 0). 쓰기 실패는 "확인됨"이 아니다:
  /// 승인된 D273 둘째 문구로 보이고(`CommunityRestartNotApplied`가 그 글을 그린다) error 진단을 남긴다.
  ///
  /// 진행 중 보호(R2 수리 1회차): 쓰는 동안 다시 불리면 같은 쓰기를 기다린다(기록은 한 번만 쓴다). 끝난 뒤에는
  /// 제안이 비워져 다시 불려도 쓰지 않는다.
  Future<void> confirm() =>
      _confirming ??= _confirm().whenComplete(() => _confirming = null);
  Future<void>? _confirming;

  Future<void> _confirm() async {
    await _evaluating;
    final offered = _offered;
    if (offered == null) return;
    try {
      final installed = await _requests.installLegacy(
        SharingRestartRecord.requested(
          restartId: (_newId ?? _uuidV4)(),
          eligibility: offered.verdict,
          sourceReason: offered.sourceReason,
          requestedAtSec: _nowSec(),
        ),
      );
      if (installed == InitialRestartInstall.unreadable) {
        _offered = null;
        setupOffer.value = null;
        setupBlockedByObligations.value = false;
        state.value = const CommunityRestartRequestUnreadable();
        return;
      }
    } catch (error) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: 'sharing_restart_request_write_failed',
        error: error,
      );
      _offered = null;
      setupOffer.value = null;
      setupBlockedByObligations.value = false;
      state.value = const CommunityRestartConfirmFailed();
      return;
    }
    _offered = null;
    setupOffer.value = null;
    setupBlockedByObligations.value = false;
    state.value = const CommunityRestartPendingRelaunch();
  }

  Future<void> confirmSharedHistory(
    SharingSetupRestartOffer offer, {
    required bool Function() current,
  }) => _confirming ??= _confirmSharedHistory(
    offer,
    current,
  ).whenComplete(() => _confirming = null);

  Future<void> _confirmSharedHistory(
    SharingSetupRestartOffer offer,
    bool Function() current,
  ) async {
    if (!current()) return;
    SharingRestartRecord? attempted;
    try {
      final old = await _requests.read();
      if (!current()) return;
      if (old is RestartRequestUnreadable) {
        setupOffer.value = null;
        setupBlockedByObligations.value = false;
        state.value = const CommunityRestartRequestUnreadable();
        return;
      }
      if (old is RestartRequestPresent &&
          old.record.state == SharingRestartRequestState.requested) {
        setupOffer.value = null;
        setupBlockedByObligations.value = false;
        state.value = const CommunityRestartPendingRelaunch();
        return;
      }
      final confirmed = await _readSetupOffer((capture, unboundReason) async {
        if (!current() ||
            state.value != null ||
            capture.sourceRef != offer.sourceRef ||
            unboundReason != offer.unboundReason) {
          return false;
        }
        final record = attempted = unboundReason != null
            ? SharingRestartRecord.requestedUnboundLegacy(
                restartId: (_newId ?? _uuidV4)(),
                sourceRef: capture.sourceRef,
                sourceReason: unboundReason,
                requestedAtSec: _nowSec(),
              )
            : SharingRestartRecord.requestedSharedHistory(
                restartId: (_newId ?? _uuidV4)(),
                sourceRef: capture.sourceRef,
                requestedAtSec: _nowSec(),
              );
        return _sharedHistory.confirm(capture, record);
      });
      if (confirmed != true) return;
      _offered = null;
      setupOffer.value = null;
      setupBlockedByObligations.value = false;
      state.value = const CommunityRestartPendingRelaunch();
    } catch (_) {
      final read = await _requests.read();
      if (attempted != null &&
          read is RestartRequestPresent &&
          read.record.state == SharingRestartRequestState.requested &&
          read.record.restartId == attempted!.restartId &&
          read.record.sourceRef == attempted!.sourceRef &&
          read.record.unboundSourceReason == attempted!.unboundSourceReason) {
        _offered = null;
        setupOffer.value = null;
        setupBlockedByObligations.value = false;
        state.value = const CommunityRestartPendingRelaunch();
        return;
      }
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: 'sharing_restart_request_write_failed',
      );
      setupOffer.value = null;
      setupBlockedByObligations.value = false;
      state.value = const CommunityRestartConfirmFailed();
    }
  }

  Future<RestartUnlinkCheck> _probeUnlink() async {
    final probe = unlinkProbe;
    if (probe == null) return RestartUnlinkCheck.notChecked;
    try {
      return await probe();
    } catch (_) {
      return RestartUnlinkCheck.unknown;
    }
  }

  static SharingRestartFacts _withUnlink(
    SharingRestartFacts f,
    RestartUnlinkCheck unlink,
  ) => SharingRestartFacts(
    android: f.android,
    transferBlock: f.transferBlock,
    personalChange: f.personalChange,
    communityFile: f.communityFile,
    dbIncarnation: f.dbIncarnation,
    authorityDbUuid: f.authorityDbUuid,
    deletionPending: f.deletionPending,
    officialScopePending: f.officialScopePending,
    unlink: unlink,
  );

  Future<SharingRestartFacts> _readFacts({bool strictSharedHistory = false}) async {
    final override = _readFactsOverride;
    if (override != null) return override();
    final decision =
        _startupDecision() ??
        const TransferUnresolved('startup evidence unavailable');
    final personal = await inspectTransferPersonalChange(snapshot: true);
    TransferEvidence? evidence;
    try {
      var keys = TransferRead.unreadable;
      if (strictSharedHistory) {
        keys = await TransferIntakeRunner.readSharedPrefsEvidence(
          await SharedPreferences.getInstance(),
        );
      }
      // The OWNER reader verifies the source family and opens a private
      // snapshot. Even a read-only SQLite open of the original can create WAL.
      evidence = TransferEvidence.fromWire(
        await DatabaseStorage.channel.invokeMethod<Object?>(
          TransferChannel.evidence,
          TransferChannel.arguments(TransferChannel.evidence, {
            'sharedFiles': transferSharedFiles,
          }),
        ),
        expectedSharedFiles: transferSharedFiles,
        sharedPrefsKeys: keys,
      );
      if (strictSharedHistory && evidence != null) {
        evidence = evidence.withOwnerFacts(
          cRowMismatch: await cRowMismatchFrom(
            evidence.creationReceipt,
            installation: InstallationIdentityPort.inspectExisting,
            creationRecord: () async => creationRecordRead(
              p.join(await getDatabasesPath(), communityStoreFileName),
            ),
          ),
          personalAccountChange: personal,
        );
      }
    } catch (_) {
      return _unreadableFacts(decision, personal);
    }
    if (evidence == null) return _unreadableFacts(decision, personal);
    if (strictSharedHistory && sharedHistoryTransferReadFailed(evidence)) {
      _setupReadFailed('sharing_restart_setup_transfer_unreadable');
      return _unreadableFacts(decision, personal);
    }
    return restartFactsAtStart(
      android: _android,
      evidence: evidence,
      decision: strictSharedHistory ? decideTransfer(evidence) : decision,
      personalChange: personal,
      communityFileKey: 'databases/$communityStoreFileName',
    );
  }

  SharingRestartFacts _unreadableFacts(
    TransferDecision decision,
    TransferRead personal,
  ) => SharingRestartFacts(
    android: _android,
    transferBlock: transferBlockFrom(decision),
    personalChange: personal,
    communityFile: TransferRead.unreadable,
    dbIncarnation: const RestartFactValue.unreadable(),
    authorityDbUuid: const RestartFactValue.unreadable(),
    deletionPending: TransferRead.unreadable,
    officialScopePending: TransferRead.unreadable,
    unlink: RestartUnlinkCheck.notChecked,
  );

  static String _uuidV4() {
    final r = Random.secure();
    final b = List<int>.generate(16, (_) => r.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
        '${h.substring(16, 20)}-${h.substring(20)}';
  }
}
