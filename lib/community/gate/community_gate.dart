import '../attestation/attestation_issue.dart';
import '../attestation/handshake.dart' show AttestationExchangeFailure;
import '../attestation/session_contract.dart';
import '../attestation/takeover_proof.dart';
import '../../services/server_error_message.dart';
import '../auth/official_account_change_completion.dart'
    show officialAccountChangeCompletionKey;
import '../auth/pending_account_change.dart' show officialChangeTargetDigest;
import '../auth/shared_scope_assessment.dart'
    show
        SharingWorkAdmission,
        isPersonalOnlyOfficialChangeReceipt,
        sharedScopeChangeRecordKey;
import '../reconfirmation/reconfirmation_record.dart';
import '../reconfirmation/post_bind_reapproval.dart';
import '../campaign/control/legacy_adoption_intake.dart';
import '../upload/next_upload_schedule.dart' show computeCloudRetryDelay;
import '../upload/upload_controller.dart';
import '../v3/normal_backlog.dart' show readNormalUploadBacklog;
import '../reconfirmation/reconfirmation_execution.dart';
import '../community_wiring.dart';
import '../reconfirmation/official_account_reconfirmation.dart';
import 'status_read_cache.dart';
import 'access_evidence.dart';
import 'status_verification.dart';
import '../reconfirmation/cloud_writer_recovery.dart';
import '../sharing/first_share_confirmation.dart';
import '../sharing/sharing_assembly.dart';
import '../capture/latest_uploads.dart';
import '../../services/app_storage_scope.dart';
import '../upload/community_schedule.dart' as schedule;
import '../cloud_availability.dart';
import '../consent_history.dart';
import '../soft_reset.dart';
import '../client_notice.dart';
import '../client_server_consent.dart';
import '../client_server_policy.dart';
import '../ingest_status.dart';
import '../report/setup_progress_reporter.dart';
import '../update_requirement.dart';
import '../upload_pause.dart';
import '../ownership/upload_gate.dart';
import '../ownership/support_export.dart';
import 'gate_policy.dart';
import '../../services/standalone_auth_service.dart';
import '../../services/standalone_api_service.dart';
import '../../services/app_prefs_keys.dart';
import '../../services/community_server_link_service.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import '../auth/auth_commit_fence.dart'
    show AuthCommitFence, AuthExecutionContext, AuthFenceWait, AuthFreshSharingRequired;
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/community_auth_config.dart';
import '../../services/community_auth_service.dart';
import '../../services/local_db_service.dart';
import '../../services/file_storage.dart' show DatabaseStorageBusy;
import '../diagnostics/runtime_diagnostics.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException, DatabaseExecutor;
import '../auth/product_auth_fence.dart' show ProductAuthSessionReader;
import '../../services/sync_operation_admission.dart';
import '../capture/server_completed.dart' show deletionState;
import '../deletion_retry.dart'
    show deletionCleanupNoticeText, deletionRetryNoticeText;
import '../community_store.dart';
import '../upload_hooks.dart';
import '../notify/user_action_notifier.dart';
import '../capture/reconnect_outbox.dart';
import 'community_account_client.dart';
import 'kakao_unlink_signal.dart';
import 'community_client_rules.dart';
import 'community_device_label.dart';
import 'gate_state.dart';
import '../../services/sharing_restart_judge.dart' show RestartUnlinkCheck;

export 'gate_state.dart';

import 'package:sqflite/sqflite.dart' show Transaction;

part 'reconfirmation_gate.dart';

enum SharingStartupPhase { preparing, waitingForWorker, changedFamily, unavailable, ready }

/// writer 연결 충돌 (`connections` 409 `writer_conflict`).
/// 한 번의 게이트 확인이 카카오 끊김을 이미 물었는가.
class _KakaoUnlinkAsk {
  _KakaoUnlinkAsk({this.forRestart = false});

  final bool forRestart;
  bool asked = false;
  RestartUnlinkCheck result = RestartUnlinkCheck.notChecked;
}

class _GateScopeChanged implements Exception {}

class _WriterConnectionFailure {
  final String code;
  final bool transient;
  const _WriterConnectionFailure(this.code, {this.transient = false});
}

class WriterConflict {
  final String deviceLabel;
  final String platform;
  final String sourceApp;
  final String createdAt;
  final String? targetToken;
  final Object? _confirmationScope;
  final CommunityAccountStatus? _confirmationStatus;
  const WriterConflict({
    required this.deviceLabel,
    required this.platform,
    required this.sourceApp,
    required this.createdAt,
    this.targetToken,
  }) : _confirmationScope = null, _confirmationStatus = null;

  WriterConflict._confirmed(
    WriterConflict writer,
    this._confirmationScope,
    this._confirmationStatus,
  ) : deviceLabel = writer.deviceLabel,
      platform = writer.platform,
      sourceApp = writer.sourceApp,
      createdAt = writer.createdAt,
      targetToken = writer.targetToken;

  factory WriterConflict._fromServer(Map? writer, String? targetToken) =>
      WriterConflict(
        deviceLabel: writer?['device_label'] is String
            ? writer!['device_label'] as String
            : '',
        platform: writer?['platform'] is String
            ? writer!['platform'] as String
            : '',
        sourceApp: writer?['source_app'] is String
            ? writer!['source_app'] as String
            : '',
        createdAt: writer?['created_at'] is String
            ? writer!['created_at'] as String
            : '',
        targetToken: targetToken,
      );
}

enum TakeoverOutcome {
  succeeded,
  rejectedBeforeCommit,
  ambiguousAfterSend,
  scopeChanged,
  superseded,
}

const _takeoverPendingPrefix = 'community_takeover_pending_v1';
/// 서버가 요청을 받은 뒤라 결과를 아직 모르는 때의 안내. 「실패」라고 하지 않는다.
const takeoverCheckingMessage =
    '공유를 옮겼는지 확인하고 있어요. 서버에는 이미 반영됐을 수 있어요. 같은 휴대폰에서 다시 눌러 확인해 주세요.';
const _takeoverChangedMessage = '공유 상태가 바뀌었어요. 최신 상태를 확인한 뒤 다시 시도해 주세요.';

/// 필수 진입 게이트 (`contracts/community-ingest/gate.md`).
///
/// - 판정 순서는 [evaluateGate] 그대로. 캐시 10분, `requireFresh(60s)`, `invalidate(reason)`.
/// - 5분 주기 poll 은 포그라운드에서만 (`WidgetsBindingObserver.resumed` 에서 즉시 refresh).
/// - Standalone 이고 status active 면 `CommunityStore.setContext(...)`, 게이트 상실이면 `deactivateContext`.
/// - writer 연결(Standalone 만): 등록·rebind·takeover 직후 T6 `refreshServerCompleted()` 호출.
/// - 네트워크 없이 동작하도록 전부 주입 가능하다.
const sharingRepairRequiredState = 'sharing_repair_required';

class CommunityGate extends ChangeNotifier with WidgetsBindingObserver {
  CommunityGate({
    CommunityAuthConfig? config,
    CommunityAuthService? auth,
    CommunityStore? store,
    FlutterSecureStorage? secureStorage,
    http.Client? httpClient,
    CommunityAccountClient? accountClient,
    String Function()? configStatus,
    String Function()? appMode,
    int Function()? datasetGeneration,
    Future<String?> Function()? officialAccountId,
    Future<void> Function()? checkAccountChangeComplete,
    String Function()? deviceLabel,
    String Function()? platformName,
    String Function()? projectNamespace,
    Future<String> Function(String? kakaoId)? checkDataOwner,
    Future<CommunityGateLinkResult> Function()? serverGate,
    Future<bool> Function()? mayQuerySharingOverride,
    SharingStartupPhase? sharingStartup,
    DateTime Function()? statusClock,
    TakeoverProofAcquirer? takeoverProofForTest,
  }) : _config = config ?? CommunityAuthConfig.fromEnvironment,
       _authOverride = auth,
       _storeSlot = store,
       _injectedStatusClock = statusClock,
       _statusClock = statusClock ?? DateTime.now,
       _takeoverProofForTest = takeoverProofForTest,
       _sharingStartup = sharingStartup,
       _secureStorage =
           secureStorage ??
           const FlutterSecureStorage(
              aOptions: appSecureStorageOptions,
              iOptions: appIosSecureStorageOptions,
            ),
       _httpClient = httpClient,
       _accountClientOverride = accountClient,
       _configStatusOverride = configStatus,
       _appModeOverride = appMode,
       _datasetGeneration = datasetGeneration,
       _officialAccountId = officialAccountId,
       _checkAccountChangeComplete = checkAccountChangeComplete,
       _deviceLabelOverride = deviceLabel,
       _platformNameOverride = platformName,
       _projectNamespaceOverride = projectNamespace,
       _checkDataOwnerOverride = checkDataOwner,
       _serverGateOverride = serverGate,
       _mayQuerySharingOverride = mayQuerySharingOverride {
    unawaited(OwnershipSupportExport().cleanup().catchError((_) {}));
    _observedDatasetGeneration = _datasetGeneration?.call();
    _observedAppMode = this.appMode;
    WidgetsBinding.instance.addObserver(this);
    _authPhase = _auth.state.value.phase;
    _settledAuthPhase = _auth.verifiedGateSession?.phase;
    _settledSessionStamp = _auth.state.value.settledSessionStamp;
    _auth.state.addListener(_onAuthChanged);
    CloudAvailability.shared?.addListener(_cloudChanged);
    ClientServerConsent.changed.addListener(_clientRefused);
    AccessEvidence.changed.addListener(_accessChanged);
  }

  void _accessChanged() {
    final currentStore = _storeSlot;
    if (_disposed || currentStore == null) return;
    final generation = _authGen;
    unawaited(
      () async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        final rejected = await AccessEvidence(currentStore, prefs).rejection();
        final proof = AccessEvidence.decode(
          prefs.getString(processingIdentityKey),
        );
        final staleProof =
            rejected == null &&
            proof != null &&
            proof['access_revision'] !=
                (prefs.getString(accessRevisionKey) ?? '0');
        final pendingReset = await CommunityReset.pending(currentStore);
        if (_disposed || generation != _authGen) return;
        if (pendingReset != null || rejected != null || staleProof) {
          _localAllowed = false;
          _invalidated = true;
          // 저장된 거절 원문(출처 접두사 포함)은 한 경계에서만 게이트 상태 이름으로 바꾼다
          // (gateStateForAccessRejection). 원문을 그대로 상태로 쓰면 정확한 이름을 비교하는
          // 계정 복구 화면·공유 판정을 놓친다.
          var next = pendingReset != null
              ? const GateState(state: 'revoke_pending', canEnter: false)
              : rejected != null
              ? gateStateForAccessRejection(rejected)
              : const GateState(
                  state: 'verification_required',
                  canEnter: false,
                );
          // Preserve the actionable owner/quarantine reasons already shown by
          // this gate; the cross-isolate signal only tightens permission.
          if (_state.state != next.state || _state.canEnter) {
            if (pendingReset == null &&
                await _reconfirmationPending(currentStore)) {
              final reconnect = rejected == 'writer_superseded'
                  ? await SharingWorkAdmission.read(
                      currentStore, foreground: true, startSameAccountSharing: true,
                    )
                  : null;
              if (_disposed || generation != _authGen) return;
              if (reconnect?.retainedWriter != null) {
                if (await AccessEvidence(currentStore, prefs).rejection() != rejected ||
                    _disposed || generation != _authGen) {
                  return;
                }
                _reconfirmationHoldsWriterActions = false;
                _setWriterSuperseded(true);
              } else {
                _reconfirmationHoldsWriterActions = true;
                next = const GateState(
                  state: 'verification_required',
                  canEnter: false,
                );
              }
            }
            if (_disposed || generation != _authGen) return;
            _apply(next);
          }
          _checked = true;
          _notifyIfChanged();
        } else if (_state.state == 'cloud_unavailable') {
          await refreshNow(silent: true);
        } else if (_displaySharing != null) {
          notifyListeners();
        }
      }().catchError((Object _) {}),
    );
  }

  final Future<CommunityGateLinkResult> Function()? _serverGateOverride;
  final Future<bool> Function()? _mayQuerySharingOverride;
  int _lastServerLock = 0;
  bool _clientWaiting = false;
  Future<void> _clientRefused() async {
    if (_disposed || appMode != 'server') return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (ClientServerConsent.matches(
        prefs.getString(AppPrefsKeys.baseUrl) ?? '',
        prefs.getString(AppPrefsKeys.apiKey) ?? '',
      )) {
        _lockClient();
      }
    } catch (_) {}
  }

  /// Client: the PHONE's own consent was revoked or the account removed (not the PC's state).
  /// A Client has no local login to reset; it consumes the G1 evidence and asks for consent again.
  Future<void> _clientOwnReset(String? account) async {
    final currentStore = _storeSlot;
    _localAllowed = false;
    if (currentStore != null && account != null) {
      await ConsentHistory(currentStore).event(
        account,
        'consent_required',
        'remote-reset',
        grant: _lastStatus?.consentGrantId,
        localRevoke: true,
      );
      await ConsentHistory(currentStore).clearG1(account);
    }
    _notice = '이 카카오 계정의 공유 동의가 철회됐거나 계정이 정리됐어요. 카카오 로그인과 공유 동의를 다시 진행해 주세요.';
    _apply(const GateState(state: 'consent_required', canEnter: false));
    await _deactivate('gate:consent_required', consentEnded: true);
    _checked = true;
    _notifyIfChanged();
  }

  void _lockClient() {
    if (_disposed || appMode != 'server') return;
    _authGen++;
    _localAllowed = false;
    _invalidated = true;
    _notice = '내 서버에서 카카오 로그인과 공유 동의를 확인해 주세요.';
    _apply(const GateState(state: 'server_consent_required', canEnter: false));
    unawaited(_deactivate('server_consent_required'));
    _notifyIfChanged();
  }

  /// The native WebSocket (4403) leaves a lock stamp. Read only when something already wakes the gate
  /// (poll tick, foreground return, refresh) — never on a timer of its own.
  Future<void> _readServerLock() async {
    if (_disposed || appMode != 'server') return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final stamp = prefs.getInt('community_server_consent_lock') ?? 0;
      if (stamp > _lastServerLock) {
        _lastServerLock = stamp;
        _lockClient();
      }
    } catch (_) {}
  }

  /// 공용 저장소가 붙어 있는가(시작 때 열지 못했으면 false).
  bool get hasStore => _storeSlot != null;
  CommunityStore? get readySharedStore =>
      _sharingStartup == null || _sharingStartup == SharingStartupPhase.ready
      ? _storeSlot : null;

  SharingStartupPhase? _sharingStartup;
  SharingStartupPhase? get sharingStartup => _sharingStartup;
  Future<void> Function()? retrySharingStartup;

  void publishSharingStartup(SharingStartupPhase phase) {
    if (_disposed) return;
    _sharingStartup = phase;
    _notifyIfChanged();
  }

  Future<void>? _startupResetCleanup;

  /// 시작 때 공용 저장소를 열지 못해 저장소 없이 만들어진 게이트에, 앱 안 회복이 연 저장소를
  /// 한 번 붙인다(검수 3회차 P2). 이미 같은 저장소가 붙어 있으면 [GateStoreAttach.sameStore]
  /// (중간에 멈춘 회복을 이어 가는 경우), 다른 저장소가 붙어 있으면 바꾸지 않고
  /// [GateStoreAttach.otherStore]를 돌려준다(조용히 넘기지 않는다). 붙인 뒤 서버 대기 알림을 듣고,
  /// 진행 중이던 확인(저장소 없이 시작)에 합류하지 않고 그 뒤에 저장소를 보는 새 확인을 한다.
  Future<GateStoreAttach> attachStore(
    CommunityStore store, {
    Future<void> Function()? prepare,
    bool refresh = true,
  }) async {
    final current = _storeSlot;
    if (current != null && !identical(current, store)) {
      return GateStoreAttach.otherStore;
    }
    if (prepare != null) await prepare();
    await (_startupResetCleanup ??= CommunityReset.resumeCleanupAtStartup(
      () async => store,
      auth: _auth,
      storage: _secureStorage,
    ));
    if (current != null) return GateStoreAttach.sameStore;
    _storeSlot = store;
    CloudAvailability.shared?.addListener(_cloudChanged);
    if (refresh && !_disposed) await _refreshAfterPending(silent: true);
    return GateStoreAttach.attached;
  }

  void _cloudChanged() {
    if (!_disposed && appMode != 'demo') unawaited(refreshNow(silent: true));
  }

  Future<bool> requireLocalAccess() async {
    if (UpdateRequirement.isLocked ||
        ClientNotice.current.value?['level'] == 'required') {
      return false;
    }
    if (canEnter) return true;
    if (appMode == 'server') {
      // Client(퇴역 모드): 기존 유예 판정을 그대로 쓴다.
      if (!canBrowse) return false;
      try {
        return await _prepareLocalUse(
          consentDenied: _state.state == 'consent_required',
        );
      } catch (_) {
        return false;
      }
    }
    // 개인 사용은 로컬 판정(공식 계정·주인·DB 범위). 서버 동의·세션과 무관하다.
    try {
      return await refreshPersonal();
    } catch (_) {
      return false;
    }
  }

  final int Function()? _datasetGeneration;
  int? _observedDatasetGeneration;
  late String _observedAppMode;

  late CommunityAccountPhase _authPhase;
  CommunityAccountPhase? _settledAuthPhase;
  String? _settledSessionStamp;
  Future<void>? _reauthGateUpdate;

  /// 카카오 로그인이 확정되면(다른 상태 → connected) 곧바로 다시 확인한다. 예전엔 5분 poll·앱 복귀 때까지 기다려,
  /// 이미 동의한 계정도 필수 설정 화면에 머물렀다(2026-09-27). 로그아웃·만료도 즉시 반영한다.
  bool _disposed = false;

  /// 로그인 상태 세대 — 확정된 로그인 변화마다 올린다. 이전 세대에 시작한 확인 결과는 적용하지 않는다(Codex 검수 P1).
  int _authGen = 0;

  /// 게이트가 만들어진 시각(앱 실행 시작). D216 묵은 세션 판정에 쓴다 —
  /// 세션 연결 시각이 이것보다 이전이면 이번 실행에서 새로 로그인한 것이 아니다.
  final DateTime _bornAt = DateTime.now();
  int get generation => _authGen;
  void _assertCurrent(int generation, String mode) {
    if (_disposed || generation != _authGen || mode != appMode) {
      throw _GateScopeChanged();
    }
  }

  /// 폐기 뒤에 끝난 확인(로그인 상태 변화로 시작된 refresh 등)은 조용히 멈춘다.
  @override
  void notifyListeners() {
    if (_disposed) return;
    _displaySharing = null;
    _displaySharingRevision++;
    _notifiedSnapshot = _observableSnapshot();
    super.notifyListeners();
  }

  /// 마지막으로 알렸을 때 화면이 읽던 값([_observableSnapshot]).
  String? _notifiedSnapshot;

  /// 확인(refresh)은 화면이 읽는 값이 실제로 바뀌었을 때만 알린다(SQ-P01). 5분 poll·앱 복귀의 조용한 확인이
  /// 같은 결과를 낼 때마다 알리면 루트와 화면 전체가 다시 빌드된다.
  void _notifyIfChanged() {
    if (_disposed) return;
    if (_notifiedSnapshot != null &&
        _observableSnapshot() == _notifiedSnapshot) {
      return;
    }
    notifyListeners();
  }

  /// 공개 getter 로 읽히는 값의 요약. status 의 `server_time` 은 매번 바뀌고 화면이 쓰지 않으므로 뺀다.
  String _observableSnapshot() {
    String status() {
      final raw = _lastStatus?.raw;
      if (raw == null) return '';
      try {
        return jsonEncode(
          Map<String, Object?>.from(raw)..remove('server_time'),
        );
      } catch (_) {
        return 'status#${identityHashCode(_lastStatus)}';
      }
    }

    final conflict = writerConflict;
    return jsonEncode([
      _state.state,
      _state.canEnter,
      _localAllowed,
      _personalAllowed,
      personalChecked,
      _personalStatus.name,
      _sharingStartup?.name,
      nextCloudAttempt?.toIso8601String(),
      _state.reasons,
      _passedMode,
      appMode,
      _checked,
      _checking,
      _notice,
      _manifestError,
      writerConnectionDelayed,
      writerSuperseded,
      reconnectPreparationFailed ? _reconnectPreparationError : null,
      _takingOver,
      if (conflict != null)
        [
          conflict.deviceLabel,
          conflict.platform,
          conflict.sourceApp,
          conflict.createdAt,
          conflict.targetToken,
        ]
      else
        null,
      _authGen,
      _clientWaiting,
      _revokeAccountMismatch,
      _revokeAccountName,
      _auth.startupRecoveryNeedsLogin,
      _auth.fixedPreparationFailure?.code,
      status(),
    ]);
  }

  void _onAuthChanged() {
    final currentStore = _storeSlot;
    if (_disposed) return;
    final authState = _auth.state.value;
    final phase = authState.phase;
    final was = _authPhase;
    _authPhase = phase;
    // 로그인 진행 중 단계(브라우저 대기·교환·계정 확인)는 기존 세션이 그대로라 건드리지 않는다(설정의 "계정 변경" 중 튕기지 않게).
    final settled =
        phase == CommunityAccountPhase.connected ||
        phase == CommunityAccountPhase.disconnected ||
        phase == CommunityAccountPhase.reauthRequired;
    final verified = _auth.verifiedGateSession;
    if (!settled || verified?.phase != phase) {
      _notifyIfChanged();
      return;
    }
    final stamp = authState.settledSessionStamp;
    final firstRestore = _settledAuthPhase == null && verified!.restored;
    final sameSession = phase == _settledAuthPhase &&
        (_settledSessionStamp == null || stamp == null || stamp == _settledSessionStamp);
    _settledAuthPhase = phase;
    _settledSessionStamp = stamp;
    final resumeWait = _authWaitWasObserved && sameSession && verified!.restored;
    _authWaitWasObserved = false;
    if (firstRestore || resumeWait) {
      // Startup restored the same persisted scope. A login invalidation is
      // reserved for an actual identity change, not first publication.
      unawaited(refreshNow(silent: true));
      return;
    }
    if (sameSession) {
      _notifyIfChanged();
      return;
    }
    // 이 기기에서 카카오 로그인을 직접 마쳤다(브라우저·교환·계정 확인 단계를 거쳐 연결됨) — 앱 시작 때 세션 복원과 구분한다.
    if (phase == CommunityAccountPhase.connected &&
        authState.claimDeviceOnConnect != false &&
        (was == CommunityAccountPhase.awaitingBrowser ||
            was == CommunityAccountPhase.exchanging ||
            was == CommunityAccountPhase.confirmRequired)) {
      // 설정 단계 보고(4-2): 카카오 로그인 끝.
      unawaited(
        SetupProgressReporter.report(stage: 'kakao_ok', mode: setupMode),
      );
    }
    _changingOfficialAccount = false;
    _hardLocalBlock = null;
    _authGen++;
    final deactivation = _invalidate(
      phase == CommunityAccountPhase.connected ? 'login' : 'logout',
      sharingOnly: isStandalone,
    );
    if (phase == CommunityAccountPhase.reauthRequired) {
      final generation = _authGen;
      late final Future<void> update;
      update = deactivation.then((_) async {
        if (!_disposed &&
            generation == _authGen &&
            (!isStandalone || authState.claimDeviceOnConnect != false)) {
          await _refreshAfterPending(silent: true);
        }
      }).whenComplete(() {
        if (identical(_reauthGateUpdate, update)) _reauthGateUpdate = null;
      });
      _reauthGateUpdate = update;
      unawaited(update);
      return;
    }
    unawaited(deactivation);
    // A login while a withdrawal is pending finishes it (the session may have been lost meanwhile).
    if (phase == CommunityAccountPhase.connected && currentStore != null) {
      final store = currentStore;
      unawaited(() async {
        try {
          if (await CommunityReset.pending(store) != null) {
            await CommunityReset.attempt(
              store,
              auth: _auth,
              client: accountClient,
              force: true,
            );
            if (!_disposed) unawaited(refreshNow(silent: true));
          }
        } catch (_) {}
      }());
    }
    // The sharing screen checks the binding and drives the fresh check after
    // consent. Let it finish before attempting an ordinary writer registration.
    if (isStandalone && authState.claimDeviceOnConnect == false) return;
    // 진행 중인 확인이 있으면(이전 세션) 그것이 끝난 뒤 새 세션으로 다시 확인한다 — refreshNow 는 진행 중이면 같은 결과를 돌려준다.
    final pending = _inFlight;
    if (pending != null) {
      unawaited(
        pending.whenComplete(() {
          if (!_disposed) unawaited(refreshNow(silent: true));
        }),
      );
    } else {
      unawaited(refreshNow(silent: true));
    }
  }

  static const String connectionStorageKey = 'community_connection_v1';

  final CommunityAuthConfig _config;
  final CommunityAuthService? _authOverride;
  CommunityStore? _storeSlot;
  final FlutterSecureStorage _secureStorage;
  final TakeoverProofAcquirer? _takeoverProofForTest;
  final http.Client? _httpClient;
  final CommunityAccountClient? _accountClientOverride;
  final String Function()? _configStatusOverride;
  final String Function()? _appModeOverride;
  final Future<String?> Function()? _officialAccountId;
  final Future<void> Function()? _checkAccountChangeComplete;
  final String Function()? _deviceLabelOverride;
  final String Function()? _platformNameOverride;
  final String Function()? _projectNamespaceOverride;
  final Future<String> Function(String? kakaoId)? _checkDataOwnerOverride;

  CommunityAuthService get _auth =>
      _authOverride ?? CommunityAuthService.instance;

  /// FLOW calls this after it binds the sharing scope used by auth bootstrap.
  Future<void> restoreStartupAuthentication() => _auth.load();

  GateState _state = const GateState(
    state: 'verification_required',
    canEnter: false,
  );
  GateState get state => _state;

  /// 통과는 그때의 실행 모드에만 유효하다. Client·데모에서 통과한 뒤 실제 Standalone 으로 바꾸면 그 기기 DB 의 주인을
  /// 확인하지 않았으므로 다시 확인할 때까지 들어가지 않는다([onAppModeChanged]).
  bool get canEnter => _state.canEnter && _passedMode == appMode;

  // Local use during outages is limited to the last verified owner and seven days.
  bool _localAllowed = false;
  String? _hardLocalBlock;

  /// 개인 사용 허용(공식 계정·로컬 주인·DB 범위 — 서버 동의·세션과 무관).
  /// 서버 확인·공유 상태와 별도로 로컬 판정만으로 갱신한다.
  bool _personalAllowed = false;
  PersonalAccessStatus _personalStatus = PersonalAccessStatus.locked;
  (String, int?, int)? _personalCheckStamp;
  (String, int?, int) get _personalScope =>
      (appMode, _datasetGeneration?.call(), StandaloneAuthService.credentialGeneration);
  bool get personalChecked => _personalCheckStamp == _personalScope;

  bool get personalAllowed => _personalAllowed;
  PersonalAccessStatus get personalStatus => _personalStatus;
  String get personalMessage => personalAccessMessage(_personalStatus);

  /// 개인 접근을 로컬 판정으로 갱신한다(네트워크 0). 실패하면 허용하지 않는다.
  Future<bool> refreshPersonal() async {
    final scope = _personalScope;
    bool current() => !_disposed && _personalScope == scope;
    try {
      final result = await checkPersonalAccess(
        officialAccountId: () async => _officialAccountId?.call(),
      );
      if (!current()) return false;
      _personalAllowed = result.allowed;
      _personalStatus = result.status;
    } catch (_) {
      if (!current()) return false;
      _personalAllowed = false;
      _personalStatus = PersonalAccessStatus.locked;
    }
    _personalCheckStamp = scope;
    _notifyIfChanged();
    return _personalAllowed;
  }

  /// 공유를 위해 서버(206)를 물어도 되는가. 선택·과거 동의 기록이 없으면 false —
  /// 미선택 폰의 206 요청·공유 worker 예약·native 제어 시작을 막는다.
  /// 현재 연결된 세션이 있으면 true다(연동했다는 증거 — 서버에 새로 만드는 것이
  /// 아니라 지금 상태를 읽는다. 토큰이 없으면 읽지 않고 돌아온다).
  /// 로컬 읽기가 실패하면 "확인 못 함"([MayQueryResult.unknown])으로 드러낸다.
  /// false로 합치지 않는다(P2-5). 확인 못 함이면 서버를 묻지 않고 다음 확인에
  /// 맡긴다 — 연동 안 함으로 바꾸지 않는다.
  Future<MayQueryResult> mayQuerySharingResult() async {
    final currentStore = _storeSlot;
    try {
      final override = _mayQuerySharingOverride;
      if (override != null) {
        return (await override()) ? MayQueryResult.yes : MayQueryResult.no;
      }
      if (sessionStatus() != 'none') return MayQueryResult.yes;
      final ok = await SharingStatusService(
        priorConsentEvidence: () => sharingConsentEvidence(
          store: currentStore,
          dbOwner: LocalDbService.dbOwner,
          sessionFingerprint: () => _auth.sessionFingerprint(),
        ),
      ).mayQueryServer();
      return ok ? MayQueryResult.yes : MayQueryResult.no;
    } catch (_) {
      return MayQueryResult.unknown;
    }
  }

  /// [mayQuerySharingResult]의 예전 모양. 확인 못 함은 묻지 않음으로 닫는다.
  Future<bool> mayQuerySharing() async =>
      (await mayQuerySharingResult()) == MayQueryResult.yes;

  bool get canBrowse =>
      !UpdateRequirement.isLocked &&
      ClientNotice.current.value?['level'] != 'required' &&
      !(appMode == 'standalone' &&
          switch (_personalStatus) {
            PersonalAccessStatus.accountChangePending ||
            PersonalAccessStatus.ownerQuarantined ||
            PersonalAccessStatus.ownerEmpty => true,
            _ => false,
          }) &&
      (canEnter ||
          _personalAllowed ||
          // Client(퇴역 모드): PC 자료는 서버 게이트+유예로만 본다. 기존 동작 유지.
          (appMode == 'server' && _localAllowed));
  bool _localGraceExpired = false;
  bool get localGraceExpired => _localGraceExpired;
  bool get rateLimited => CloudAvailability.shared?.rateLimited ?? false;
  bool get serverWaitActive =>
      CloudAvailability.shared?.nextAttemptAt?.isAfter(DateTime.now()) ?? false;
  DateTime? _localCloudRetryAt;
  DateTime? get nextCloudAttempt {
    final server = CloudAvailability.shared?.nextAttemptAt;
    return server != null && server.isAfter(DateTime.now())
        ? server
        : _localCloudRetryAt;
  }

  Future<int> pendingUploads() async {
    final currentStore = _storeSlot;
    final store = currentStore;
    final account = await _auth.sessionFingerprint();
    if (store == null || account == null) return 0;
    // A cloud outage deactivates context but retains its last verified scope.
    // Read that scope only for display; it never authorizes an upload.
    // 표시용 단순 조회라 배타 쓰기 잠금(transaction)을 잡지 않는다 — 쓰기 경합을
    // 만들던 원인이다(이슈 157).
    final contexts = await store.db.query(
      'context',
      where: 'id=1 AND contributor_fingerprint=?',
      whereArgs: [account],
    );
    if (contexts.isEmpty) return 0;
    final ctx = contexts.single;
    if (ctx['dataset_key'] == null || ctx['consent_grant_id'] == null) {
      return 0;
    }
    final owner = await _auth.sessionUserId();
    final datasetKey = ctx['dataset_key'];
    // V3가 활성화된 계정·자료 범위에서는 지도 공유 카드와 같은 V3 대기 건수를
    // 센다. 구판 outbox(latestUploadFrom)만 세면 화면마다 건수가 달라진다(이슈 157).
    if (owner != null &&
        datasetKey is String &&
        await store.meta('v3_activation:$owner/$datasetKey') != null) {
      final backlog = await readNormalUploadBacklog(
        db: store.db,
        namespace:
            _projectNamespaceOverride?.call() ??
            projectNamespace(_config.supabaseUrl),
        local: await store.localDatasetId(),
        context: ctx,
        owner: owner,
      );
      return backlog.pending;
    }
    final unsettled = await legacyTerminalOutboxExclusion(store.db);
    final rows = await store.db.rawQuery(
      'SELECT COUNT(*) AS n$latestUploadFrom'
      ' AND j.ack_status IS NULL'
      " AND o.state IN ('pending','retry_wait','in_flight','auth_required','blocked','dead_letter')"
      '$unsettled',
      [
        await store.meta('local_dataset_id'),
        _projectNamespaceOverride?.call() ??
            projectNamespace(_config.supabaseUrl),
        ctx['dataset_key'],
        account,
        ctx['consent_grant_id'],
      ],
    );
    return (rows.single['n'] as num).toInt();
  }

  Future<bool> _prepareLocalUse({bool consentDenied = false}) async {
    final currentStore = _storeSlot;
    _localAllowed = false;
    _localGraceExpired = false;
    // Client 도 같은 회원의 실제 마지막 확인 후 7일 유예를 받는다(PC 가 명시적으로 거절할 때만 잠금).
    if (consentDenied) return false;
    if (sessionStatus() != 'valid' || _hardLocalBlock != null) return false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (_writerSuperseded ||
        prefs.getBool(UserActionNotifier.prefsWriterSuperseded) == true) {
      return false;
    }
    if ((await UpdateRequirement.load(prefs)).locked ||
        ClientNotice.current.value?['level'] == 'required' ||
        (currentStore != null &&
            await AccessEvidence(currentStore, prefs).rejection() != null)) {
      return false;
    }
    final member = await _auth.sessionKakaoId();
    final account = await _auth.sessionFingerprint();
    if (member == null || account == null) return false;
    final cachedState = AccessEvidence.decode(
      prefs.getString(gateCacheKey),
    )?['state'];
    if (cachedState is String &&
        (explicitAccessDenial(cachedState) ||
            cachedState.startsWith('invalidated:'))) {
      return false;
    }
    final knownProof = AccessEvidence.decode(
      prefs.getString(processingIdentityKey),
    );
    if (knownProof != null &&
        knownProof['access_revision'] !=
            (prefs.getString(accessRevisionKey) ?? '0')) {
      return false;
    }
    final history = currentStore == null
        ? null
        : await ConsentHistory(currentStore).latest(account);
    if (const {
      'suspended',
      'kakao_required',
      'kakao_reauth_required',
      'official_account_mismatch',
      'official_account_taken',
      'official_account_change_required',
      'db_owner_mismatch',
    }.contains(history?['result'])) {
      _hardLocalBlock = history!['result'] as String;
      return false;
    }
    String? dataset;
    if (isWriter) {
      // This path must NEVER stamp a missing owner to make an outage pass.
      final ownerOk = _checkDataOwnerOverride != null
          ? await _checkDataOwnerOverride(member) == 'ok'
          : await LocalDbService.dbOwner() == member;
      if (!ownerOk) return false;
      await _checkAccountChangeComplete?.call();
      final official = await _officialAccountId?.call();
      if (official == null || official.trim().isEmpty) return false;
      dataset = datasetKeyForOfficialId(official);
      final previousContext = await currentStore?.context();
      if (previousContext?['contributor_fingerprint'] == account &&
          previousContext?['dataset_key'] != null &&
          previousContext?['dataset_key'] != dataset) {
        return false;
      }
      final known = history?['status'];
      final binding = known is Map ? known['official_account'] : null;
      if (binding is Map &&
          binding['dataset_key'] != null &&
          binding['dataset_key'] != dataset) {
        return false;
      }
      if (currentStore != null) {
        await ConsentHistory(
          currentStore,
        ).pauseCapture(account, dataset, consentDenied: consentDenied);
      }
    }
    // Upgrade seed: histories written before `last_g1` existed keep their last verified time (the
    // owner/dataset were just checked above), so an offline first start after the update is not G3.
    var graceHistory = history;
    if (!isWriter) {
      // Client: 데이터셋 키가 없다. 기록된 마지막 확인의 데이터셋(없으면 null)과 비교한다.
      final last = history?['last_g1'];
      dataset = last is Map ? last['dataset'] as String? : null;
    }
    if (currentStore != null && history?['last_g1'] == null) {
      graceHistory =
          await ConsentHistory(currentStore).seedLastG1(account, member, dataset) ??
          history;
    }
    final lastChecked =
        graceHistory?['last_success_at'] ??
        (graceHistory?['last_g1'] is Map
            ? (graceHistory!['last_g1'] as Map)['at']
            : null);
    _localGraceExpired =
        lastChecked is num &&
        DateTime.now().millisecondsSinceEpoch - lastChecked >
            localAccessLifetime.inMilliseconds;
    if (!ConsentHistory.graceValid(
      graceHistory,
      member,
      dataset,
      DateTime.now(),
    )) {
      return false;
    }
    if (currentStore != null &&
        !await AccessEvidence(
          currentStore,
          prefs,
        ).historyMatchesLocalDataset(graceHistory)) {
      return false;
    }
    _localAllowed = true;
    if (currentStore != null) {
      final binding = await AccessBinding.current(
        currentStore,
        prefs,
        auth: _auth,
        namespace:
            _projectNamespaceOverride?.call() ??
            projectNamespace(_config.supabaseUrl),
        dbOwner: _checkDataOwnerOverride == null
            ? null
            : () async =>
                  await _checkDataOwnerOverride(member) == 'ok' ? member : null,
      );
      final last = graceHistory?['last_g1'];
      if (binding != null && last is Map && last['at'] is num) {
        final evidence = AccessEvidence(currentStore, prefs);
        await evidence.confirm(
          binding,
          await evidence.begin(),
          DateTime.fromMillisecondsSinceEpoch((last['at'] as num).toInt()),
          current: () async => !_disposed && sessionStatus() == 'valid',
          migration: true,
          adoptLegacyQueue: await evidence.canAdoptLegacyQueue(
            binding,
            graceHistory,
            DateTime.now(),
          ),
        );
      }
    }
    return true;
  }

  static const String _consentRecordPendingKey = 'consent_record_pending_v1';

  /// 동의 저장이 서버에서 받아들여진 직후, 이 기기에서 사용자가 직접 동의했다는 기록을 남긴다
  /// (`ConsentHistory.acceptedExplicitly`: 로컬 철회 표시를 풀고, 같은 동의가 이미 있던 계정의 소급 공유를 이어 준다).
  /// "기록해야 한다"를 먼저 DB에 남기므로, 기록이 실패하거나 앱이 죽어도 다음 확인이 다시 남긴다
  /// ([_flushConsentRecord]). 실패하면 예외를 그대로 낸다 — 화면이 사실대로 알린다.
  Future<void> recordConsentAccepted() async {
    final currentStore = _storeSlot;
    // 끝까지 가기 전에는 "못 남김"이다(지문을 못 읽거나 의도를 못 남겨도 포함).
    // D210: null은 부재가 아니다 — 계정을 읽지 못하면 조용히 성공하지 않고
    // 보호 쪽(대기)으로 실패한다. 호출자는 예외를 보고 다음 확인에 맡긴다.
    // 저장소 자체가 없으면 남길 곳이 없어 성공으로 둔다(서버가 정본).
    _consentRecordLost = true;
    final account = await _auth.sessionFingerprint();
    if (account == null || account.isEmpty) {
      throw StateError('동의 기록을 남길 수 없습니다.');
    }
    final store = currentStore;
    if (store == null) {
      _consentRecordLost = false;
      return;
    }
    await store.setMeta(_consentRecordPendingKey, account);
    await ConsentHistory(store).acceptedExplicitly(account);
    await _clearConsentRecordPending(store);
    _consentRecordLost = false;
  }

  bool _consentRecordLost = false;

  /// 동의 기록이 아직 남지 않았다(저장 직후 실패했고 아직 다시 남기지 못함).
  bool get consentRecordOutstanding =>
      _consentRecordLost || _state.reasons.contains('consent_record_pending');

  Future<void> _clearConsentRecordPending(CommunityStore store) =>
      store.transaction(
        (tx) => tx.delete(
          'meta',
          where: 'key=?',
          whereArgs: [_consentRecordPendingKey],
        ),
      );

  /// 남기지 못한 동의 기록이 있으면 다시 남긴다. 계정이 바뀌었으면 그 기록은 버린다. 남기지 못하면 false —
  /// 이 경우 게이트는 열리지 않고 다음 확인 때 다시 시도한다(기록 없이 들어가면 철회 표시가 남거나 소급 공유가 빠진다).
  /// D210: 영속 의도(pending 행)가 없어도 메모리에 못 남김이 남아 있으면 같은 계정으로 지금 남긴다.
  Future<bool> _flushConsentRecord(String account) async {
    final currentStore = _storeSlot;
    final store = currentStore;
    if (store == null) return true;
    try {
      final pending = await store.meta(_consentRecordPendingKey);
      final target = pending ?? (_consentRecordLost ? account : null);
      if (target == null) return true;
      if (target != account) {
        await _clearConsentRecordPending(store);
        return true;
      }
      await ConsentHistory(store).acceptedExplicitly(account);
      await _clearConsentRecordPending(store);
      _consentRecordLost = false;
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> recordLocalRevocation({CommunityAccountClient? client}) async {
    final currentStore = _storeSlot;
    final account = await _auth.sessionFingerprint();
    if (currentStore == null || account == null) {
      throw StateError('동의 철회 상태를 저장할 수 없습니다.');
    }
    // capture origin의 철회 revision을 먼저 올린다(P2-8). 실패하면 철회를
    // 중단한다 — revision 없이 철회를 진행하면 철회 직후 수집분이 옛 grant로
    // 공유 journal에 들어갈 수 있다.
    await bumpSharingRevocation(store: currentStore);
    await CommunityReset.begin(
      currentStore,
      _lastStatus?.consentGrantId,
      auth: _auth,
      client: client ?? accountClient,
    );
    invalidate('consent_revoked');
    await _prepareLocalUse(consentDenied: true);
    _apply(const GateState(state: 'revoke_pending', canEnter: false));
    _notice = '철회하는 중이에요. 서버에서 확인되면 끝나요. 앱은 계속 쓸 수 있어요.';
    await _deactivate('consent_revoked', consentEnded: true);
    _notifyIfChanged();
  }

  Future<void> retryRevocation({CommunityAccountClient? client}) async {
    final currentStore = _storeSlot;
    if (currentStore == null) return;
    final hadPending = await CommunityReset.pending(currentStore) != null;
    final done = await CommunityReset.attempt(
      currentStore,
      auth: _auth,
      client: client ?? accountClient,
      force: true,
    );
    // 철회가 끝났으면(서버 확인) 로컬 선택 표시를 지운다(D216과 같은 규칙).
    // 지우지 않으면 세션이 없어도 선택 표시로 서버를 계속 묻는다.
    if (done && hadPending && await CommunityReset.pending(currentStore) == null) {
      await _clearSharingSelectionMarks();
    }
    await refreshNow();
  }

  /// 공유 선택 표시(선택·과거 유효 동의)를 지운다. D216 정리와 철회 완료가 쓴다.
  /// 실패는 다음 확인에 맡긴다(조용히 넘어가지 않고 재시도 쪽으로 둔다 —
  /// 호출자는 refreshNow로 다시 확인한다).
  Future<void> _clearSharingSelectionMarks() async {
    try {
      await _clearSharingSelectionMarksStrict();
    } catch (_) {}
  }

  /// 같은 일을 하되 실패를 올린다. 지우지 못한 채 다음 단계로 가면 안 되는 호출자가 쓴다.
  Future<void> _clearSharingSelectionMarksStrict() async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.remove(AppPrefsKeys.sharingSelected) ||
        !await prefs.remove(AppPrefsKeys.sharingHadValidConsent)) {
      throw StateError('sharing_selection_mark_not_cleared');
    }
  }

  /// D216: 서버가 "동의 없음"을 확정한 뒤, 로컬에 동의 흔적이 전혀 없는 묵은
  /// 세션이면 그 세션을 정리하고 로컬 선택 표시를 지운다. 그 뒤로는 지도 탭
  /// 버튼을 누르기 전까지 206 요청 0이다(새 흐름에 "206 로그인만 하고 동의 안 함"
  /// 상태는 없다). 서버 장애·판정 실패는 동의 없음으로 치지 않는다(여기 오지 않음).
  /// 저장 직후·기록 대기·명시적 동의 이력·철회 진행 중인 계정은 손대지 않는다
  /// (신규 동의 흐름·재시도 보호). 이번 실행에서 새로 로그인한 세션도 손대지 않는다.
  ///
  /// 실제로 정리했으면 true, 가드에 걸려 아무것도 지우지 않았으면 false.
  /// 호출부는 true일 때만 `preserveUnshared`로 문맥을 닫아, 미공유 폰에 빈 비활성
  /// `gate:consent_required` 문맥 행을 새로 만들지 않는다(재시작 교착 방지).
  ///
  /// 서버가 이번에 확정한 동의 상태([statusConsentState])가 'none'일 때만 온다.
  /// 기존 기여자(동의문 갱신 outdated·철회 등)는 여기서 세션을 지우면 안 되므로,
  /// 이전 이력([priorHistory])과 최신 이력 어느 하나라도 동의 흔적이 있으면
  /// 정리하지 않는다.
  Future<bool> _releaseDormantSessionIfUnconsented(
    String? account, {
    required String? statusConsentState,
    Map<String, Object?>? priorHistory,
  }) async {
    final currentStore = _storeSlot;
    try {
      // 심층 방어: "동의 없음" 확정이 아니면 절대 세션을 정리하지 않는다.
      if (statusConsentState != 'none') return false;
      if (account == null || account.isEmpty) return false;
      if (_consentRecordLost) return false;
      final store = currentStore;
      if (store == null) return false;
      if (await store.meta(_consentRecordPendingKey) != null) return false;
      // 사전 공유 문맥(기여자 지문·grant 등)이 남아 있으면 세션·표시만 지우면
      // 문맥과 어긋난다. 그런 폰은 순수 미동의 묵은 세션이 아니므로 손대지 않는다.
      if (_hasPriorSharingContext(await store.context())) return false;
      final latest = await ConsentHistory(store).latest(account);
      for (final history in [priorHistory, latest]) {
        if (history == null) continue;
        if (history['accepted_explicitly'] == true) return false;
        if (history['consent_state'] == 'active') return false;
        if (history['grant_id'] != null) return false;
        if (history['last_g1'] != null) return false;
        if (history['last_success_at'] != null) return false;
        if (history['local_revoke'] == true) return false;
      }
      // 이번 실행에서 새로 로그인한 세션은 공유 설정 진행 중일 수 있어 손대지 않는다.
      // 시계 오차·같은 실행 내 로그인을 위해 5분 여유를 둔다(늦어도 다음 확인에 정리됨).
      final connectedAt = await _auth.sessionConnectedAt();
      final connected = connectedAt == null
          ? null
          : DateTime.tryParse(connectedAt);
      if (connected != null &&
          !connected.isBefore(_bornAt.subtract(const Duration(minutes: 5)))) {
        return false;
      }
      await _auth.disconnect();
      await _clearSharingSelectionMarks();
      return true;
    } catch (_) {
      // 정리 실패는 다음 확인에 맡긴다. 개인 사용은 막지 않는다.
      return false;
    }
  }

  /// D290: 카카오 연결을 끊은 사람은 공유를 그만둔 사람으로 본다. 서버가 이 계정이
  /// 연결 끊기·탈퇴로 지워졌다(지우는 중)고 **확실히** 알려 줬을 때만 부른다. 로그인
  /// 만료 등 다른 이유로 세션이 끝난 사람에게는 부르지 않는다(공유 유지, 다시 로그인 안내).
  /// 부르는 곳은 [_applyKakaoUnlink] 하나다([confirmed] 는 서버가 "예"라고 답한 그 세션).
  ///
  /// 순서가 뜻이 있다.
  /// 1. 로컬 정리(계정 변경 줄 **밖**, 다시 해도 같은 결과):
  ///    - 수집 중인 공유 기록이 옛 동의로 들어가지 않게 철회 revision 을 올린다.
  ///    - 공유 선택 표시(선택·과거 유효 동의)를 지운다. 못 지우면 여기서 멈춘다.
  ///    - 공유 확인 안내(상단 줄·알림)를 지운다.
  ///    - [softReset]: 이 세션 지문에 "이 기기에서 철회" 기록, 기다리던 철회 마무리,
  ///      문맥·쓰기 연결·원본 채우기·업로드 대기 정리, 백그라운드 공유 작업 취소.
  ///    이 정리는 작업 세대를 올리고 문맥을 지우므로 계정 변경 줄 안에서 하면 그 줄의
  ///    확인(`AccountChangeGuard.check`)이 늘 실패한다. 그래서 줄 밖에서 먼저 한다.
  /// 2. 세션 끊기(줄 안): [CommunityAuthService.retireKakaoUnlinkedSession] 이 저장 세션이
  ///    [confirmed] 의 것일 때만 지운다. 로그인이 진행 중이거나 세션이 바뀌었으면 던진다.
  ///    그때 1은 이미 끝났고 다음 확인이 다시 온다(세션이 바뀌었으면 칸을 버린다).
  /// 개인 신고와 그 주인 기록은 건드리지 않는다. 다시 공유하려면 지도 탭에서 처음부터 시작한다.
  Future<void> stopSharingAfterKakaoUnlink(KakaoUnlinkProbe confirmed) async {
    final currentStore = _storeSlot;
    if (currentStore == null) throw StateError('kakao_unlink_requires_store');
    await bumpSharingRevocation(store: currentStore);
    await _clearSharingSelectionMarksStrict();
    await UserActionNotifier.setAccessAction(null);
    await softReset(
      'kakao_unlinked',
      endSession: () => _auth.retireKakaoUnlinkedSession(confirmed),
    );
    // 상태는 softReset 이 둔 새 설치와 같은 값(세션 없음 → kakao_required)이다.
    _notice = null;
    _checked = true;
    _notifyIfChanged();
  }

  /// "아니오"·400 뒤에 "마지막으로 물은 때"를 적는 곳(커뮤니티 DB meta). 답을 저장하지 않는다.
  static const kakaoUnlinkAskedKey = 'kakao_unlink_asked';

  /// "아니오"를 받은 뒤 같은 세션으로 다시 묻기까지의 간격.
  static const kakaoUnlinkAskAgain = Duration(hours: 24);

  @visibleForTesting
  DateTime Function() kakaoUnlinkNow = DateTime.now;

  bool _kakaoUnlinkNoticePending = false;

  /// 카카오 끊김으로 공유를 껐다는 안내를 아직 띄우지 않았다.
  bool get kakaoUnlinkNoticePending => _kakaoUnlinkNoticePending;

  /// 화면이 안내를 띄우기 직전에 부른다. true 는 한 번만 나온다.
  Future<bool> takeKakaoUnlinkNotice() async {
    final take = await _auth.takeKakaoUnlinkNotice();
    if (_kakaoUnlinkNoticePending) {
      _kakaoUnlinkNoticePending = false;
      if (!_disposed) notifyListeners();
    }
    return take;
  }

  String _kakaoUnlinkAskScope(String userId, String? loginInstance) => sha256
      .convert(utf8.encode('kakao-unlink-ask|v1|$userId|${loginInstance ?? ''}'))
      .toString()
      .substring(0, 16);

  /// 이 세션으로 지금 물어도 되는가(최근에 "아니오"·400 을 받았으면 하루 뒤).
  Future<bool> _kakaoUnlinkAskDue(
    CommunityStore store,
    String userId,
    String? loginInstance,
  ) async {
    final raw = await store.meta(kakaoUnlinkAskedKey);
    if (raw == null) return true;
    try {
      final json = jsonDecode(raw) as Map;
      final at = (json['at'] as num).toInt();
      final now = kakaoUnlinkNow().millisecondsSinceEpoch;
      return json['scope'] != _kakaoUnlinkAskScope(userId, loginInstance) ||
          at > now ||
          now - at >= kakaoUnlinkAskAgain.inMilliseconds;
    } catch (_) {
      return true;
    }
  }

  Future<void> _kakaoUnlinkAsked(
    CommunityStore store,
    String userId,
    String? loginInstance,
  ) => store.setMeta(
    kakaoUnlinkAskedKey,
    jsonEncode({
      'scope': _kakaoUnlinkAskScope(userId, loginInstance),
      'at': kakaoUnlinkNow().millisecondsSinceEpoch,
    }),
  );

  /// 신호 함수가 기다리라고 한 때(429·503 의 Retry-After)까지의 시각(커뮤니티 DB meta, ms).
  static const kakaoUnlinkRetryAtKey = 'kakao_unlink_retry_at';

  KakaoUnlinkCheckFault? _kakaoUnlinkFault;

  /// 마지막 묻기가 앱 안쪽 실패로 끝났으면 그 실패(서버의 답이 아니다). 다음에 답을 받으면 null.
  KakaoUnlinkCheckFault? get kakaoUnlinkFault => _kakaoUnlinkFault;

  /// 지금 물어도 되는가: 서버 전체 대기(점검·요청 과다) 중이거나 신호 함수가 기다리라고
  /// 한 시간 안이면 묻지 않는다. 칸은 그대로다(답 없음과 같다).
  Future<bool> _kakaoUnlinkMayAskNow(
    CommunityStore? store,
    String proof,
  ) async {
    _kakaoUnlinkHeldBy = null;
    if (await CloudAvailability.shared?.coolingDown() ?? false) {
      _kakaoUnlinkHeldBy = 'cloudWait';
    } else {
      final stored = int.tryParse(
        await store?.meta(kakaoUnlinkRetryAtKey) ?? '',
      );
      final now = kakaoUnlinkNow().millisecondsSinceEpoch;
      if ((_kakaoUnlinkRetryAtWithoutStore ?? 0) > now || (stored ?? 0) > now) {
        _kakaoUnlinkHeldBy = 'retryWait';
      }
    }
    final held = _kakaoUnlinkHeldBy;
    if (held == null) return true;
    _kakaoUnlinkDiag(proof, held);
    return false;
  }

  String? _kakaoUnlinkHeldBy;
  int? _kakaoUnlinkRetryAtWithoutStore;

  /// 마지막 확인이 대기 때문에 묻지 않았으면 그 이유: `cloudWait`(서버 전체 대기) 또는
  /// `retryWait`(신호 함수가 기다리라고 한 시간). 물었으면 null.
  String? get kakaoUnlinkHeldBy => _kakaoUnlinkHeldBy;

  /// 한 번 묻는다. 앱 안쪽 실패([KakaoUnlinkCheckFault])는 "답 없음"으로 바꾸지 않고
  /// 따로 기록해 드러낸다. 그래도 끊김의 근거가 아니므로 null(끄지 않음·칸 유지)이다.
  Future<KakaoUnlinkAnswer?> _kakaoUnlinkAskOnce(
    CommunityStore? store,
    String proof,
    Future<KakaoUnlinkReply> Function() ask,
  ) async {
    final KakaoUnlinkReply reply;
    try {
      reply = await ask();
    } on KakaoUnlinkCheckFault catch (fault) {
      _kakaoUnlinkFault = fault;
      _kakaoUnlinkDiag(proof, fault.kind);
      return null;
    }
    _kakaoUnlinkFault = null;
    final wait = reply.retryAfterSeconds;
    if (wait != null && wait > 0) {
      final until =
          kakaoUnlinkNow().millisecondsSinceEpoch + (wait * 1000).ceil();
      if (store == null) {
        _kakaoUnlinkRetryAtWithoutStore = until;
      } else {
        await store.setMeta(kakaoUnlinkRetryAtKey, '$until');
      }
    }
    _kakaoUnlinkDiag(proof, reply.answer.name);
    return reply.answer;
  }

  void _kakaoUnlinkDiag(String proof, String result) => RuntimeDiagnostics.emit(
    RuntimeDiagEvent.authRecovery,
    RuntimeDiagStage.result,
    target: proof,
    code: result,
  );

  Future<RestartUnlinkCheck> checkKakaoUnlinkForSharingRestart() async {
    final check = _KakaoUnlinkAsk(forRestart: true);
    try {
      await _kakaoUnlinkStep(check);
    } catch (_) {
      if (check.result != RestartUnlinkCheck.unlinked) rethrow;
      // The confirmed server answer bars restart even if handling it waits.
      _kakaoUnlinkDiag('kakao_unlink_apply', 'restart_wait');
    }
    return check.result;
  }

  ({_KakaoUnlinkAsk check, Future<bool> result})? _unlinkFlight;

  Future<bool> _kakaoUnlinkStep(_KakaoUnlinkAsk once) async {
    final running = _unlinkFlight;
    if (running != null) {
      final stop = await running.result;
      if (once.forRestart &&
          !running.check.forRestart &&
          !running.check.asked &&
          running.check.result == RestartUnlinkCheck.notChecked &&
          _storeSlot == null) {
        return _kakaoUnlinkStep(once);
      }
      once.asked = once.asked || running.check.asked;
      once.result = running.check.result;
      return stop;
    }
    final flight = (check: once, result: _runKakaoUnlinkStep(once));
    _unlinkFlight = flight;
    try {
      return await flight.result;
    } finally {
      _unlinkFlight = null;
    }
  }

  static RestartUnlinkCheck _unlinkResult(KakaoUnlinkAnswer? answer) =>
      switch (answer) {
        KakaoUnlinkAnswer.unlinked => RestartUnlinkCheck.unlinked,
        KakaoUnlinkAnswer.notUnlinked => RestartUnlinkCheck.linked,
        KakaoUnlinkAnswer.cannotAsk ||
        KakaoUnlinkAnswer.badRequest => RestartUnlinkCheck.notChecked,
        KakaoUnlinkAnswer.noAnswer || null => RestartUnlinkCheck.unknown,
      };

  /// D290: 한 확인에서 한 번, 카카오 끊김을 묻고 "예"면 적용한다.
  ///
  /// 돌려주는 값이 true 면 이 확인은 여기서 끝낸다(적용했거나 적용이 멈춰 다음 확인에
  /// 이어 간다 — 어느 쪽이든 이 확인이 읽어 둔 세션 상태는 더는 맞지 않는다).
  /// 서버의 "예"(200 `unlinked:true`)가 아니면 공유를 건드리지 않는다.
  Future<bool> _runKakaoUnlinkStep(_KakaoUnlinkAsk once) async {
    final KakaoUnlinkProbe? stored;
    final ({KakaoUnlinkSession? session, bool loginBusy}) view;
    try {
      stored = await _auth.readKakaoUnlinkProbe();
      view = await _auth.kakaoUnlinkSessionView();
    } on AuthFenceWait {
      once.result = RestartUnlinkCheck.unknown;
      // 저장소를 읽지 못했다. 칸이 없다고 치지 않고 이번에는 아무것도 하지 않는다.
      return false;
    }
    final session = view.session;
    var probe = stored;
    if (probe != null) {
      final same =
          session != null &&
          probe.matches(session.userId, session.loginInstance);
      switch (probe.stage) {
        case KakaoUnlinkStage.notice:
          // 안내 전에 이미 다시 로그인한 사람에게는 띄우지 않는다.
          if (session != null) {
            await _auth.clearKakaoUnlinkProbe(probe);
          } else if (!_kakaoUnlinkNoticePending) {
            _kakaoUnlinkNoticePending = true;
            if (!_disposed) notifyListeners();
          }
          if (session == null) once.result = RestartUnlinkCheck.unlinked;
          return false;
        case KakaoUnlinkStage.ask:
          // 물어볼 토큰의 세션이 지금 세션이 아니다(새 로그인·연결 해제): 버린다.
          if (!same) {
            await _auth.clearKakaoUnlinkProbe(probe);
            probe = null;
          }
        case KakaoUnlinkStage.confirmed:
          // 세션이 없으면(끊기까지 끝난 뒤 꺼졌다) 마무리를 이어 간다.
          if (session != null && !same) {
            await _auth.clearKakaoUnlinkProbe(probe);
            probe = null;
          }
      }
    }
    if (probe != null && probe.stage == KakaoUnlinkStage.confirmed) {
      once.result = RestartUnlinkCheck.unlinked;
      return _applyKakaoUnlink(probe);
    }
    // 공유 재시작 판정은 저장소가 멈춰 있어도 보안 저장소의 증명으로 끊김을 확인한다.
    final askStore = _storeSlot;
    if (once.asked ||
        (askStore == null && !once.forRestart) ||
        (once.forRestart && view.loginBusy) ||
        appMode != 'standalone' ||
        configStatus() != 'ok') {
      return false;
    }
    if (probe != null) {
      // (가) 토큰이 남아 있다.
      if (askStore != null &&
          !await _kakaoUnlinkAskDue(
            askStore,
            probe.userId,
            probe.loginInstance,
          )) {
        return false;
      }
      if (!await _kakaoUnlinkMayAskNow(askStore, 'kakao_unlink_token')) {
        return false;
      }
      once.asked = true;
      final token = probe.accessToken!;
      final answer = await _kakaoUnlinkAskOnce(
        askStore,
        'kakao_unlink_token',
        () => _client().kakaoUnlinkCheck(accessToken: token),
      );
      once.result = _unlinkResult(answer);
      switch (answer) {
        case KakaoUnlinkAnswer.unlinked:
          return _applyKakaoUnlink(
            await _auth.confirmKakaoUnlink(probe.userId, probe.loginInstance),
          );
        case KakaoUnlinkAnswer.notUnlinked:
          // "지금은 없음". 토큰 칸은 닫고, 연결 비밀이 있으면 하루 뒤 그 길로 다시 묻는다.
          if (askStore != null) {
            await _kakaoUnlinkAsked(
              askStore,
              probe.userId,
              probe.loginInstance,
            );
          }
          await _auth.clearKakaoUnlinkProbe(probe);
        case KakaoUnlinkAnswer.cannotAsk:
          await _auth.clearKakaoUnlinkProbe(probe);
        case KakaoUnlinkAnswer.badRequest:
          // 앱이 요청을 잘못 만들었다. 칸은 두고(고친 앱이 다시 묻는다) 되풀이하지 않는다.
          if (askStore != null) {
            await _kakaoUnlinkAsked(
              askStore,
              probe.userId,
              probe.loginInstance,
            );
          }
        case KakaoUnlinkAnswer.noAnswer:
        case null:
          break;
      }
      return false;
    }
    // (ㄷ) 토큰을 이미 지운 폰: 저장 세션의 사용자 id + 이 서버에 등록한 쓰기 연결 비밀.
    if (session == null || !session.reauthRequired || session.userId.isEmpty) {
      return false;
    }
    final connection = await _readStoredConnection();
    final secret = connection?['connection_secret'];
    final namespace =
        _projectNamespaceOverride?.call() ??
        projectNamespace(_config.supabaseUrl);
    if (secret is! String ||
        secret.isEmpty ||
        connection?['project_namespace'] != namespace) {
      return false;
    }
    // 저장 값이 손상돼 증명이 될 수 없는 모양이면 보내지 않는다. 닫아 두지도 않는다 —
    // 값이 바뀌면(새 연결 등록·새 로그인) 다음 확인이 다시 본다.
    if (!KakaoUnlinkSignal.connectionProofSendable(
      userId: session.userId,
      connectionSecret: secret,
    )) {
      _kakaoUnlinkDiag('kakao_unlink_connection', 'cannotAsk');
      return false;
    }
    if (askStore != null &&
        !await _kakaoUnlinkAskDue(
          askStore,
          session.userId,
          session.loginInstance,
        )) {
      return false;
    }
    if (!await _kakaoUnlinkMayAskNow(askStore, 'kakao_unlink_connection')) {
      return false;
    }
    once.asked = true;
    final answer = await _kakaoUnlinkAskOnce(
      askStore,
      'kakao_unlink_connection',
      () => _client().kakaoUnlinkCheck(
        userId: session.userId,
        connectionSecret: secret,
      ),
    );
    once.result = _unlinkResult(answer);
    switch (answer) {
      case KakaoUnlinkAnswer.unlinked:
        return _applyKakaoUnlink(
          await _auth.confirmKakaoUnlink(session.userId, session.loginInstance),
        );
      case KakaoUnlinkAnswer.notUnlinked:
      case KakaoUnlinkAnswer.cannotAsk:
      case KakaoUnlinkAnswer.badRequest:
        // 답을 저장하지 않는다. 물은 때만 적고 하루 뒤 다시 묻는다.
        if (askStore != null) {
          await _kakaoUnlinkAsked(
            askStore,
            session.userId,
            session.loginInstance,
          );
        }
      case KakaoUnlinkAnswer.noAnswer:
      case null:
        break;
    }
    return false;
  }

  /// 서버가 끊김을 확인한 세션([confirmed])에 그 답을 적용한다. true: 이 확인을 끝낸다.
  ///
  /// 적용 앞에서 다시 본다: 저장 세션이 [confirmed] 의 것이 아니면 답을 버리고(칸 삭제)
  /// 아무것도 끄지 않는다. 로그인이 진행 중이면 칸을 둔 채 기다린다. 적용이 멈추면
  /// (줄이 바쁨·그 사이 로그인 시작) 칸이 `confirmed` 로 남아 다음 확인이 이어 간다.
  /// 그 밖의 실패(DB·저장소)는 삼키지 않고 올린다 — 칸은 남는다.
  Future<bool> _applyKakaoUnlink(KakaoUnlinkProbe confirmed) async {
    if (_storeSlot == null) return false;
    try {
      final ended = await _auth.runKakaoUnlinkApply(() async {
        final view = await _auth.kakaoUnlinkSessionView();
        final session = view.session;
        if (session != null &&
            !confirmed.matches(session.userId, session.loginInstance)) {
          await _auth.clearKakaoUnlinkProbe(confirmed);
          return false;
        }
        if (view.loginBusy) return false;
        await stopSharingAfterKakaoUnlink(confirmed);
        await _auth.markKakaoUnlinkNotice(confirmed);
        return true;
      });
      if (ended) {
        _kakaoUnlinkDiag('kakao_unlink_apply', 'applied');
        _kakaoUnlinkNoticePending = true;
        if (!_disposed) notifyListeners();
      }
      return ended;
    } on AuthFenceWait catch (wait) {
      _kakaoUnlinkDiag('kakao_unlink_apply', wait.code);
      return true;
    }
  }

  /// Server-confirmed withdrawal/account removal. Personal reports and owner stay locked in place.
  /// [keepSession]: the session is a new login made after the last G1 was confirmed (the
  /// disconnect webhook already removed the old one). Keep it and go straight to the consent screen (G4).
  Future<void> softReset(
    String reason, {
    bool keepSession = false,
    Future<void> Function()? endSession,
  }) async {
    final currentStore = _storeSlot;
    _authGen++;
    _localAllowed = false;
    _writerConflict = null;
    _writerConnectionFailure = null;
    _checkedWriterScope = null;
    _blockedWriterScope = null;
    if (currentStore != null) {
      final account = await _auth.sessionFingerprint();
      if (account != null) {
        await ConsentHistory(currentStore).event(
          account,
          'consent_required',
          'remote-reset',
          grant: _lastStatus?.consentGrantId,
          localRevoke: true,
        );
      }
      await CommunityReset.complete(
        currentStore,
        auth: _auth,
        storage: _secureStorage,
        keepSession: keepSession,
        endSession: endSession,
      );
    } else {
      await _clearWriterRegistrationBlock(_authGen, appMode);
      if (!keepSession) await _auth.disconnect();
    }
    _lastStatus = null;
    _verifiedAt = null;
    _invalidated = true;
    _apply(
      GateState(
        state: keepSession ? 'consent_required' : 'kakao_required',
        canEnter: false,
      ),
    );
    _notifyIfChanged();
  }

  String? _passedMode;

  /// 초기 검사가 끝났는가. 검사 중에는 로딩 셸만 보인다(기존 신고 화면 flash 금지).
  bool _checked = false;
  bool get isChecked => _checked;

  bool _checking = false;
  bool get isChecking => _checking;

  CommunityAccountStatus? _lastStatus;
  CommunityAccountStatus? get lastStatus => _lastStatus;
  DateTime? _verifiedAt;
  bool _invalidated = true;

  String? _notice;
  String? get notice => _notice;

  /// Shown when this check was not even sent because another check of this app is already asking the
  /// server (the app's own wait, no server answer): the server did not fail.
  static const localCheckNotice = '공유 동의 상태를 확인하고 있어요. 잠시 뒤 다시 확인해 주세요.';

  /// The current unavailable state comes from the app's own wait for another check, not from the server
  /// (review notifbackoff-84a66082 P2): the banner must not call it a server failure.
  bool get localCheckPending => notice == localCheckNotice && !serverWaitActive;

  bool _writerSuperseded = false;
  bool _writerSupersededLoaded = false;
  bool _reconfirmationHoldsWriterActions = false;
  String? _reconnectPreparationError;
  bool get reconnectPreparationFailed =>
      !_reconfirmationHoldsWriterActions && _reconnectPreparationError != null;
  static const reconnectPreparationMessage =
      '다시 연결할 준비를 마치지 못했어요. 신고는 그대로 있어요. 잠시 뒤 다시 눌러 주세요.';
  int? _resumeWriterGeneration;

  Future<void> _loadWriterSuperseded() async {
    final currentStore = _storeSlot;
    // Unbound/onboarding gates have no upload store or cached writer to restore.
    if (_writerSupersededLoaded || currentStore == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      // An upload rejection may have arrived while the stored state was loading.
      if (_writerSupersededLoaded) return;
      _writerSuperseded =
          prefs.getBool(UserActionNotifier.prefsWriterSuperseded) ?? false;
      _writerSupersededLoaded = true;
    } catch (_) {
      // This is display-only state. The authoritative connection check still runs.
    }
  }

  bool get writerSuperseded =>
      !_reconfirmationHoldsWriterActions && _writerSuperseded;
  bool _takingOver = false;
  RetainedWriterReconnect? _registeredRetainedWriter;
  String? _registeredRetainedWriterGrant;
  bool get takingOver => _takingOver;

  void _setWriterSuperseded(bool value) {
    if (_writerSuperseded == value) return;
    _writerSupersededLoaded = true;
    _writerSuperseded = value;
    unawaited(UserActionNotifier.setWriterSuperseded(value));
  }

  Future<void> _clearConfirmedWriterSuperseded(
    int generation,
    String mode,
  ) async {
    if (_writerSuperseded) {
      _writerSuperseded = false;
      await UserActionNotifier.setWriterSuperseded(false);
      return;
    }
    // A background engine can update preferences after our initial load. Read
    // once per successful activation, and write only when a stale true remains.
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      _assertCurrent(generation, mode);
      // Never overwrite a new foreground rejection received during that read.
      if (_writerSuperseded) return;
      if (prefs.getBool(UserActionNotifier.prefsWriterSuperseded) == true) {
        await UserActionNotifier.setWriterSuperseded(false);
      }
    } on _GateScopeChanged {
      rethrow;
    } catch (_) {
      // Display preference failures must not deactivate a verified connection.
    }
  }

  WriterConflict? _writerConflict;
  WriterConflict? get writerConflict =>
      _reconfirmationHoldsWriterActions ? null : _writerConflict;
  String? _checkedWriterScope;
  String? _blockedWriterScope;

  // The dialog can outlive the check that opened it. Save only its current
  // decision. A registration conflict is already persisted before it is shown.
  Future<void> declineWriterTransfer(int generation) async {
    final scope = _checkedWriterScope;
    final mode = appMode;
    await _inFlight;
    if (_disposed ||
        generation != _authGen ||
        mode != appMode ||
        scope == null ||
        scope != _checkedWriterScope ||
        (_writerConflict == null && !_writerSuperseded)) {
      return;
    }
    try {
      await _rememberWriterRegistrationBlock(scope, generation, mode);
    } on _GateScopeChanged {
      // The next scope has its own status check and transfer choice.
      return;
    }
  }

  String? _manifestError;
  String? get manifestError => _manifestError;

  _WriterConnectionFailure? _writerConnectionFailure;
  String? get writerConnectionFailureCode => _writerConnectionFailure?.code;

  bool get writerConnectionDelayed =>
      _writerConnectionFailure?.transient == true;

  /// 쓰기 연결이 일시 오류가 아닌 이유로 막혔으면 그 code(예: `official_account_required`,
  /// `writer_conflict`). 동의가 유효해도(`canEnter`) 이 값이 있으면 업로드는 진행되지 않는다.
  String? get writerConnectionBlockCode {
    final failure = _writerConnectionFailure;
    if (failure == null || failure.transient) return null;
    return failure.code;
  }

  Timer? _pollTimer;
  Future<GateState>? _inFlight;
  bool _inFlightBypassesCache = false;
  final DateTime Function() _statusClock;
  /// The clock injected by a test, or `null` in production. Reconfirmation
  /// evidence freshness must stay on the status reader's monotonic
  /// [Stopwatch] unless a test explicitly supplies a clock, so this is
  /// forwarded unchanged instead of the non-null [_statusClock] that still
  /// drives snapshot wall-clock comparisons.
  final DateTime Function()? _injectedStatusClock;
  bool _firstPassFired = false;

  /// Test seam: `null` proves the production gate never forwards a wall clock
  /// to the reconfirmation status reader.
  @visibleForTesting
  DateTime Function()? get reconfirmationClockForTest => _injectedStatusClock;
  final List<FutureOr<void> Function()> _onFirstPassed = [];

  /// 게이트가 ok 로 처음 바뀔 때 1회 실행 (`ReportProvider.onGatePassed` 연결).
  void addOnFirstPassed(FutureOr<void> Function() cb) => _onFirstPassed.add(cb);

  /// 'standalone' | 'server'(Client) | 'demo'(Standalone 데모 — 화면은 Standalone 이지만 writer 가 아니다)
  /// | 'unselected'(첫 실행에서 아직 모드를 고르지 않음 — 동의 단계로 가지 않는다, CLIENT-RULES 7절).
  String get appMode => _appModeOverride?.call() ?? 'standalone';

  /// 설정 단계 보고(4-2)의 `mode` 값.
  String get setupMode => switch (appMode) {
    'server' => 'client',
    'demo' => 'demo',
    'unselected' => 'unselected',
    _ => 'standalone',
  };
  bool get isStandalone => appMode != 'server';

  /// 이 기기가 공유 writer 인가. 데모·Client 는 연결 등록·업로드를 하지 않는다.
  bool get isWriter => appMode == 'standalone';

  String configStatus() {
    final override = _configStatusOverride?.call();
    if (override != null) return override;
    if (_config.isConfigured) return 'ok';
    final problem = _config.problem ?? '';
    if (problem.contains('비밀') || problem.contains('service_role')) {
      return 'secret_detected';
    }
    return 'missing';
  }

  String sessionStatus({CommunityAccountPhase? savedPhase}) {
    switch (savedPhase ?? _auth.state.value.phase) {
      case CommunityAccountPhase.disconnected:
      case CommunityAccountPhase.unconfigured:
        return 'none';
      case CommunityAccountPhase.reauthRequired:
        return 'reauth_required';
      case CommunityAccountPhase.connected:
      case CommunityAccountPhase.awaitingBrowser:
      case CommunityAccountPhase.exchanging:
      case CommunityAccountPhase.confirmRequired:
      // 준비 중(인증 설치 대기)은 세션 만료가 아니다: 저장된 세션을 그대로 두고 만료로 판정하지 않는다.
      case CommunityAccountPhase.preparing:
        return 'valid';
    }
  }

  /// 동의 저장·철회·연결 전환 화면이 쓰는 커뮤니티 계정 API 클라이언트(게이트와 같은 설정·주입값).
  CommunityAccountClient get accountClient => _client();

  CommunityAccountClient _client() {
    final override = _accountClientOverride;
    if (override != null) return override;
    return CommunityAccountClient(
      statusReads: StatusReadCache.shared,
      supabaseUrl: _config.supabaseUrl,
      publishableKey: _config.publishableKey,
      client: _httpClient,
    );
  }

  void startPolling() {
    if (appMode == 'demo') return;
    _pollTimer ??= Timer.periodic(const Duration(minutes: 5), (_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        unawaited(_readServerLock());
        unawaited(refreshNow(silent: true));
      }
    });
  }

  void stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(retrySharingStartup?.call());
      unawaited(_readServerLock());
      unawaited(refreshNow(silent: true));
    }
  }

  /// 로컬 철회·로그아웃·401/403 수신 뒤 status 를 다시 받기 전까지 진입 불가.
  void invalidate(String reason) => unawaited(_invalidate(reason));

  Future<void> _invalidate(
    String reason, {
    bool sharingOnly = false,
    bool deactivateContext = true,
  }) {
    StatusReadCache.shared.invalidate();
    if (!sharingOnly) _personalAllowed = false;
    if (reason == 'writer_superseded' || reason == 'connection_superseded') {
      _invalidated = true;
      _setWriterSuperseded(true);
      final deactivation = _deactivate('writer:$reason');
      _notifyIfChanged();
      return deactivation;
    }
    _localAllowed = false;
    _invalidated = true;
    _passedMode = null;
    final next = evaluateGate(
      config: configStatus(),
      session: sessionStatus(),
      status: _lastStatus?.toGateInput(),
      ageSeconds: _ageSeconds(),
      invalidated: true,
    );
    if (!deactivateContext) {
      // A local settings save invalidates the in-memory check while retaining
      // the durable gate cache and its denial for other engines.
      _state = next;
      return Future<void>.value();
    }
    _apply(next);
    return _deactivate(reason);
  }

  /// 실행 모드(Standalone·데모·Client)가 바뀌었을 수 있을 때(`ReportProvider` 변경 알림). 바뀌었으면 검사 중 화면을 보이고 다시 확인한다.
  void onAppModeChanged({
    int? reauthenticatedGeneration,
    Future<void> Function()? onPersonalReauthenticated,
  }) {
    final modeChanged = _observedAppMode != appMode;
    _observedAppMode = appMode;
    // Client 계정 잠금은 그 모드·서버 범위의 판정이다: 모드가 바뀌면 버리고, 서버 주소·키가 바뀌었으면 버린다(R1-5).
    if (modeChanged) _forgetClientAccountLock();
    unawaited(_revalidateClientAccountLock());
    if (modeChanged && appMode != 'demo') startPolling();
    final generation = _datasetGeneration?.call();
    final previousGeneration = _observedDatasetGeneration;
    final changed = generation != previousGeneration;
    _observedDatasetGeneration = generation;
    if ((changed || modeChanged) && _auth.fixedPreparationFailure != null) {
      _auth.invalidatePreparation();
    }
    if (changed) _changingOfficialAccount = false;
    if (!modeChanged && changed && generation == reauthenticatedGeneration &&
        previousGeneration != null && generation == previousGeneration + 1) {
      _authGen++;
      _captureOriginConfirmation = null;
      unawaited(_invalidate('same_official_account',
          sharingOnly: true, deactivateContext: false));
      final savedGeneration = _authGen;
      bool stillCurrent() =>
          !_disposed && isStandalone &&
          _authGen == savedGeneration &&
          generation == _datasetGeneration?.call();
      unawaited(refreshPersonal().then((allowed) async {
        if (allowed && !_disposed && isStandalone &&
            generation == _observedDatasetGeneration &&
            generation == _datasetGeneration?.call()) {
          await onPersonalReauthenticated?.call();
        }
        if (allowed && stillCurrent() &&
            await mayQuerySharingResult() == MayQueryResult.yes) {
          await _refreshAfterPending(silent: true, stillCurrent: stillCurrent);
        }
      }));
      return;
    }
    final passed = _passedMode;
    if (!changed && !modeChanged && (passed == null || passed == appMode)) {
      return;
    }
    _checked = false;
    _authGen++; // 이전 공식 계정으로 시작한 비동기 writer 확인도 무효화한다.
    invalidate(changed ? 'dataset_change' : 'mode_change');
    notifyListeners();
    final pending = _inFlight;
    if (pending == null) {
      unawaited(refreshNow());
    } else {
      unawaited(
        pending.whenComplete(() {
          if (!_disposed) unawaited(refreshNow());
        }),
      );
    }
  }

  CaptureOriginConfirmation? _captureOriginConfirmation;

  bool get hasConfirmedCaptureWriter => _captureOriginConfirmation != null;

  Future<CaptureOriginRecordResult> recordConfirmedCaptureOrigin(
    CommunityStore store,
    ShareUploadScope scope, {
    CaptureConsentAttempt? consent,
    bool Function()? flowCurrent,
  }) async {
    final proof = _captureOriginConfirmation;
    if (proof == null ||
        !identical(store, _storeSlot) ||
        proof.owner != scope.ownerId ||
        proof.binding.namespace != scope.projectNamespace ||
        proof.binding.local != scope.localDatasetId ||
        proof.binding.dataset != scope.datasetKey) {
      return CaptureOriginRecordResult.refused;
    }
    return recordLocalCaptureOrigin(
      store: store,
      confirmation: proof,
      grantId: scope.consentGrantId,
      consent: consent,
      flowCurrent: flowCurrent,
    );
  }

  Future<FirstShareConfirmation?> rememberFirstShareFromStatus(
    CommunityStore store,
    ShareUploadScope scope,
  ) async {
    final status = _lastStatus;
    final generation = _authGen;
    final mode = appMode;
    if (!identical(store, _storeSlot) ||
        !canEnter ||
        status?.consentGrantId != scope.consentGrantId) {
      return null;
    }
    final session = await _auth.externalAuthSession();
    final official = await _officialAccountId?.call();
    final login = session?.loginInstance;
    if (session?.usable != true ||
        session?.ownerId != scope.ownerId ||
        login == null ||
        official == null ||
        datasetKeyForOfficialId(official) != scope.datasetKey ||
        scope.projectNamespace !=
            (_projectNamespaceOverride?.call() ??
                projectNamespace(_config.supabaseUrl))) {
      return null;
    }
    final proof = _captureOriginConfirmation;
    final connection = proof?.binding.context['connection_id'];
    final epoch = proof?.binding.context['writer_epoch'];
    return FirstShareConfirmation.remember(
      store,
      scope,
      login: login,
      writer: connection is String && epoch is int
          ? (connection: connection, epoch: epoch)
          : null,
      current: () =>
          !_disposed &&
          generation == _authGen &&
          mode == appMode &&
          identical(status, _lastStatus),
    );
  }

  /// A restored start may use only the current session's confirmed writer.
  Future<ShareUploadScope?> recoverFirstShare(
    CommunityStore store,
    FirstShareConfirmation pending,
  ) async {
    if (!identical(store, _storeSlot)) return null;
    final session = await _auth.externalAuthSession();
    if (session?.usable != true || session?.loginInstance != pending.login) {
      return null;
    }
    if (!(await requireFreshSharing()).canEnter) return null;
    if (!hasConfirmedCaptureWriter && !await refreshAfterChange()) return null;
    final proof = _captureOriginConfirmation;
    final grant = _lastStatus?.consentGrantId;
    if (proof == null || grant == null || !canEnter) return null;
    final binding = proof.binding;
    final scope = ShareUploadScope(
      projectNamespace: binding.namespace,
      ownerId: proof.owner,
      datasetKey: binding.dataset,
      localDatasetId: binding.local,
      consentGrantId: grant,
    );
    if (!pending.matches(scope, binding.login, binding.database)) return null;
    final result = await recordLocalCaptureOrigin(
      store: store,
      confirmation: proof,
      grantId: grant,
      firstShare: pending,
    );
    return result == CaptureOriginRecordResult.refused ? null : scope;
  }

  Future<GateState> requireFresh({
    Duration maxAge = communityGateFreshMaxAge,
  }) => _requireFresh(maxAge: maxAge);

  Future<GateState> _requireFresh({
    required Duration maxAge,
    bool allowRefresh = true,
    bool bypassCache = false,
  }) async {
    if (_awaitingSavedSession) return _holdUnpublishedSession();
    final currentStore = _storeSlot;
    if (currentStore != null &&
        await AccessEvidence(
              currentStore,
              await SharedPreferences.getInstance(),
            ).rejection() !=
            null) {
      _invalidated = true;
      _localAllowed = false;
    }
    final statusUnknown = currentStore != null &&
        await hasPendingStatusVerification(currentStore.db);
    final age = _ageSeconds();
    if (!statusUnknown && _passedMode == appMode &&
        !_invalidated &&
        _lastStatus != null &&
        age != null &&
        age <= maxAge.inMicroseconds / 1000000) {
      return _state;
    }
    // A normal upload can be loading the shared status or holding the
    // ownership publication lock. A refresh may need that very read/lock.
    // Leave the current unit before starting or joining any gate refresh.
    if (!allowRefresh ||
        CloudAvailability.operationWriteExecutor != null ||
        AuthExecutionContext.current != null ||
        SharingStatusService.insideUploadLease) {
      throw const AuthFreshSharingRequired();
    }
    final result = bypassCache
        ? await _startRefresh(bypassCache: true)
        : await refreshNow();
    if (result.canEnter &&
        currentStore != null &&
        await hasPendingStatusVerification(currentStore.db)) {
      return GateState(
        state: 'verification_required',
        canEnter: false,
        reasons: [_writerConnectionFailure?.code ?? 'writer_proof_missing'],
      );
    }
    // 네트워크 실패는 _refresh에서 즉시 차단한다. 성공 결과도 새 작업의 maxAge를 넘으면 사용하지 않는다.
    final verifiedAge = _ageSeconds();
    if (result.canEnter &&
        (verifiedAge == null || verifiedAge > maxAge.inMicroseconds / 1000000)) {
      return GateState(
        state: 'verification_required',
        canEnter: false,
        reasons: const ['status_stale'],
        verifiedAgeSeconds: verifiedAge,
      );
    }
    return result;
  }

  double? _ageSeconds() {
    final v = _verifiedAt;
    if (v == null) return null;
    final age = _statusClock().difference(v).inMicroseconds / 1000000;
    return age < 0 ? null : age;
  }

  Timer? _retryTimer;
  bool _changingOfficialAccount = false;
  static const cloudUnavailableMessage = '서버에 연결할 수 없어요. 잠시 뒤 다시 이용해 주세요';

  Future<GateState> retryCloud() {
    // 대기 중 수동 재시도는 캐시를 돌려줘도 예약된 자동 확인을 유지한다.
    return refreshNow();
  }

  /// 서버 거부(동의 없음·철회·정지)로 공유가 끊기면 예약·대기열만 중단한다.
  /// 개인 사용은 계속된다. 철회 revision 올리기는 재시도 + 로컬 철회 기록으로
  /// 닫는다 — 실패를 삼키면 철회 뒤 공유 journal이 만들어질 수 있다(P2-5).
  void _cancelSharingOnDenial(String nextState) {
    final currentStore = _storeSlot;
    if (_state.canEnter &&
        const {'consent_required', 'revoke_pending', 'suspended'}.contains(
          nextState,
        )) {
      unawaited(CommunityUploadHooks.cancelBackgroundJobsNow());
      final store = currentStore;
      if (store != null) {
        unawaited(_bumpRevocationGuarded(store));
      }
    }
  }

  /// 철회 revision 올리기. 3번까지 다시 시도한다(깨진 관측 근거 행은 더 이상 실패 원인이
  /// 아니다 — bumpSharingRevocation이 더 큰 revision으로 남긴다). 그래도 안 되면(DB 쓰기
  /// 실패) 같은 계정의 로컬 철회 기록(ConsentHistory)을 남긴다. 이 기록은 "전에 유효 동의가
  /// 있었다"는 근거를 끄는 것이고, 폰에 기록된 관측 근거(capture origin)는 revision이 실제로
  /// 오를 때까지 원 grant로 남는다(P3-11: 공유 생성을 다 막는다고 주장하지 않는다). 다음
  /// 서버 확인이 다시 올린다. 마지막 기록마저 실패하면 원 오류를 진단에 남긴다.
  Future<void> _bumpRevocationGuarded(CommunityStore store) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        await bumpSharingRevocation(store: store);
        return;
      } catch (_) {
        if (attempt < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    }
    try {
      final account = await _auth.sessionFingerprint();
      if (account != null && account.isNotEmpty) {
        await ConsentHistory(store).event(
          account,
          'consent_required',
          'revocation-bump-failed',
          localRevoke: true,
        );
      }
    } catch (error) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: 'revocation_bump_failed',
        error: error,
      );
    }
  }

  /// [fromSyntheticCooldown]: 이번 호출의 원인이 로컬 `cloud_cooldown` 합성 503(다른 isolate가
  /// probe lease를 쥐고 있어 실제 서버에 묻지도 못한 응답)이면 true. 그 경우 쿨다운을 새로 쓰지
  /// 않는다 — 결함 1: 마감이 막 지난 순간 포그라운드 재시도 타이머와 WorkManager 복구가 함께
  /// 깨어나면, lease를 못 잡은 쪽이 `ensureCooldown()`으로 새 마감을 써 버려서(연속 실패로 집계도
  /// 되어 점증까지 겹친다) probe가 성공해도 `current == isoUtc(at)` 비교가 어긋나 마감을 못 지우고
  /// 회복이 5분 이상 늦어졌다. 합성 응답은 "서버가 실패했다"는 새 신호가 아니므로 무시한다.
  Future<void> _cloudUnavailable(
    int generation,
    String mode, {
    bool fromSyntheticCooldown = false,
    AccessAttempt? statusAttempt,
  }) async {
    final currentStore = _storeSlot;
    _assertCurrent(generation, mode);
    // 로컬 `cloud_cooldown` 합성 503(다른 isolate가 probe lease를 쥠)은 실제 네트워크
    // 실패가 아니므로, 짧은 간격으로 다시 확인한다. 30초를 그대로 두면 업데이트 직후
    // 동의 확인 띠가 쓸데없이 오래 남는다(이슈 157).
    final retryDelay = fromSyntheticCooldown && !serverWaitActive
        ? const Duration(seconds: 3)
        : const Duration(seconds: 30);
    if (currentStore != null && isStandalone && statusAttempt != null) {
      final evidence = AccessEvidence(currentStore, await SharedPreferences.getInstance());
      final AccessAttempt? held;
      try {
        held = await evidence.markStatusUnknown(
          statusAttempt,
          probeWait: fromSyntheticCooldown,
          stillCurrent: () => !_disposed && generation == _authGen &&
              mode == appMode && identical(currentStore, _storeSlot),
        );
      } catch (_) {
        _assertCurrent(generation, mode);
        _invalidated = true;
        _apply(const GateState(state: 'verification_required', canEnter: false));
        _notifyIfChanged();
        rethrow;
      }
      if (held == null) {
        // Another attempt won the compare-and-set. Do not overwrite its
        // durable result or continue exposing this gate's stale verdict.
        _assertCurrent(generation, mode);
        _invalidated = true;
        _checked = true;
        _apply(const GateState(state: 'verification_required', canEnter: false));
        _notifyIfChanged();
        if (await hasPendingStatusVerification(currentStore.db)) {
          _localCloudRetryAt ??= DateTime.now().add(retryDelay);
          await _scheduleCloudRetry(generation, mode);
        }
        return;
      }
    }
    var localAccountOk = false;
    try {
      localAccountOk = await _prepareLocalUse();
    } catch (_) {
      _localAllowed = false;
    }
    final account = await _auth.sessionFingerprint();
    if (currentStore != null && account != null) {
      await ConsentHistory(
        currentStore,
      ).event(account, 'unknown', 'cloud-check-failed');
    }
    // Ordinary network/500 failures schedule only this gate's retry. The
    // shared deadline is reserved for an actual 429/503 server instruction.
    _localCloudRetryAt = DateTime.now().add(retryDelay);
    _assertCurrent(generation, mode);
    _invalidated = true;
    _notice = fromSyntheticCooldown && !serverWaitActive
        ? localCheckNotice
        : _localGraceExpired
        ? '7일 넘게 공유 동의를 확인하지 못했어요. 인터넷에 연결한 뒤 다시 확인을 눌러 주세요.'
        : cloudUnavailableMessage;
    _apply(
      GateState(
        state: _hardLocalBlock ?? 'cloud_unavailable',
        canEnter: false,
        reasons: localAccountOk ? const [] : const ['local_account_unverified'],
      ),
    );
    _checked = true;
    _notifyIfChanged();
    await _scheduleCloudRetry(generation, mode);
  }

  Future<void> _scheduleCloudRetry(int generation, String mode) async {
    _assertCurrent(generation, mode);
    if (isWriter && nextCloudAttempt != null) {
      await schedule.scheduleCloudRecovery(nextCloudAttempt!);
    }
    _assertCurrent(generation, mode);
    _retryTimer?.cancel();
    final delay = computeCloudRetryDelay(
      now: DateTime.now(),
      nextCloudAttempt: nextCloudAttempt,
    );
    _retryTimer = Timer(delay, () {
      if (!_disposed && generation == _authGen && mode == appMode) {
        unawaited(refreshNow(silent: true));
      }
    });
  }

  Future<bool> readOfficialAccountNeedsReset(String username) async {
    final generation = _authGen;
    final mode = appMode;
    final token = await _auth.readCurrentAccessToken();
    final connection = (await _readStoredConnection())?['connection_id'];
    if (token == null || connection is! String || connection.isEmpty) {
      throw const AuthFenceWait('official_account_unverified');
    }
    _assertCurrent(generation, mode);
    final status = await _client().status(
      accessToken: token, connectionId: connection, liveConnectionProof: true,
    );
    _assertCurrent(generation, mode);
    await UpdateRequirement.applyStatus(status.raw);
    _assertCurrent(generation, mode);
    return _statusRequiresReset(status, username);
  }

  bool _statusRequiresReset(CommunityAccountStatus status, String username) {
    if (status.hasOfficialAccount && !status.officialAccountValid) {
      throw const CommunityAccountError(
        code: 'invalid_response',
        message: '서버의 계정 정보를 확인하지 못했어요. 다시 시도해 주세요.',
      );
    }
    return status.officialDatasetKey != null &&
        status.officialDatasetKey != datasetKeyForOfficialId(username);
  }

  /// 로그인한 후보 ID를 새 설정으로 저장하기 전 확인한다. 아직 connections를 만들지 않는다.
  Future<bool> officialAccountNeedsReset(String username) async {
    final generation = _authGen;
    final mode = appMode;
    final token = await _auth.getAccessToken();
    if (token == null) {
      // Retirement publishes the phase before its gate listener finishes
      // writing consent history. The caller re-reads that history on auth error.
      await _reauthGateUpdate;
      throw const CommunityAccountError(
        code: 'auth_required',
        message: '카카오 인증을 먼저 마쳐 주세요.',
      );
    }
    try {
      final client = _client();
      CommunityAccountStatus status;
      try {
        status = await client.status(accessToken: token);
      } on CommunityAccountError catch (e) {
        if (!e.isAuth) rethrow;
        _assertCurrent(generation, mode);
        final renewed = await _auth.getAccessTokenResult(rejected: token);
        final next = renewed.accessToken;
        if (renewed.status != CommunityTokenStatus.ok ||
            next == null ||
            next.isEmpty ||
            next == token) {
          if (renewed.status == CommunityTokenStatus.reauthRequired) {
            await _reauthGateUpdate;
          }
          rethrow;
        }
        _assertCurrent(generation, mode);
        status = await client.status(accessToken: next);
      }
      _assertCurrent(generation, mode);
      await UpdateRequirement.applyStatus(status.raw);
      _assertCurrent(generation, mode);
      return _statusRequiresReset(status, username);
    } on CommunityAccountError catch (e) {
      if (e.serviceUnavailable) {
        await _cloudUnavailable(
          generation,
          mode,
          fromSyntheticCooldown: e.code == 'cloud_cooldown',
        );
      }
      rethrow;
    }
  }

  /// 경고·백업·영속 차단 표시를 기록한 뒤에만 호출한다.
  Future<void> releaseOfficialAccount({AccountChangeGuard? guard}) async {
    try {
      if (guard == null) {
        await _releaseOfficialAccount();
      } else {
        await _releaseOfficialAccountGuarded(guard);
      }
    } on CommunityAccountError catch (e) {
      _notice = e.message;
      _apply(
        const GateState(
          state: 'official_account_change_required',
          canEnter: false,
        ),
      );
      _notifyIfChanged();
      rethrow;
    }
  }

  Future<void> _releaseOfficialAccountGuarded(AccountChangeGuard guard) async {
    final currentStore = _storeSlot;
    if (!identical(guard.store, currentStore)) {
      throw const AccountChangeFailure('gate_store');
    }
    await guard.check();
    _changingOfficialAccount = true;
    _authGen++;
    final generation = _authGen;
    final mode = appMode;
    guard.addMemoryCheck(() => _assertCurrent(generation, mode));
    _invalidated = true;
    _localAllowed = false;
    _passedMode = null;
    _apply(
      const GateState(
        state: 'official_account_change_required',
        canEnter: false,
      ),
    );
    await guard.write('gate_deactivate', guard.deactivate);
    _checked = true;
    _notifyIfChanged();
    final token = await _auth.getAccessToken(); // May refresh; no community tx.
    await guard.check();
    if (token == null) {
      throw const CommunityAccountError(
        code: 'auth_required',
        message: '카카오 인증을 먼저 마쳐 주세요.',
      );
    }
    final outcome = await CommunityUploadHooks.requestDeletion(() async {
      final result = await _client().deleteContributions(accessToken: token);
      await guard.check();
      if (!result.officialAccountReleased) {
        throw const CommunityAccountError(
          code: 'release_unconfirmed',
          message: '계정 연결 해제를 확인하지 못했어요. 다시 시도해 주세요.',
        );
      }
    }, guard: guard);
    await guard.check();
    if (outcome != 'done' && outcome != 'local_pending') {
      throw CommunityAccountError(
        code: 'release_unconfirmed',
        message: deletionOutcomeMessage(outcome),
      );
    }
    final cleaned = await CommunityUploadHooks.contributionsDeletedNow();
    await guard.check();
    if (!cleaned) {
      throw const CommunityAccountError(
        code: 'release_local_pending',
        message: '공유한 자료 정리를 마치지 못했어요. 다시 시도해 주세요.',
      );
    }
    // Serial secure-storage mutation, guarded on both sides but outside SQLite.
    await _connectionOperation(() async {
      await guard.check();
      _assertCurrent(generation, mode);
      await _secureStorage.delete(key: connectionStorageKey);
      await guard.check();
      _assertCurrent(generation, mode);
    });
    await guard.write('gate_connection', guard.connectionCleared);
    // Do not call invalidate(): its unawaited _deactivate would be an
    // undeclared context mutation after the receipt was checked.
    _apply(
      const GateState(
        state: 'official_account_change_required',
        canEnter: false,
      ),
    );
    _notifyIfChanged();
    await guard.check();
  }

  Future<void> _releaseOfficialAccount() async {
    _changingOfficialAccount = true;
    _authGen++;
    final generation = _authGen;
    final mode = appMode;
    _invalidated = true;
    _apply(
      const GateState(
        state: 'official_account_change_required',
        canEnter: false,
      ),
    );
    await _deactivate('official_account_change');
    _checked = true;
    _notifyIfChanged();
    final token = await _auth.getAccessToken();
    _assertCurrent(generation, mode);
    if (token == null) {
      throw const CommunityAccountError(
        code: 'auth_required',
        message: '카카오 인증을 먼저 마쳐 주세요.',
      );
    }
    final outcome = await CommunityUploadHooks.requestDeletion(() async {
      final result = await _client().deleteContributions(accessToken: token);
      _assertCurrent(generation, mode);
      if (!result.officialAccountReleased) {
        throw const CommunityAccountError(
          code: 'release_unconfirmed',
          message: '계정 연결 해제를 확인하지 못했어요. 앱을 업데이트한 뒤 다시 시도해 주세요.',
        );
      }
    });
    _assertCurrent(generation, mode);
    if (outcome != 'done' && outcome != 'local_pending') {
      throw CommunityAccountError(
        code: 'release_unconfirmed',
        message: deletionOutcomeMessage(outcome),
      );
    }
    if (!await handleContributionsDeleted()) {
      throw const CommunityAccountError(
        code: 'release_local_pending',
        message: '공유한 자료 정리를 마치지 못했어요. 다시 시도해 주세요.',
      );
    }
    _apply(
      const GateState(
        state: 'official_account_change_required',
        canEnter: false,
      ),
    );
    _notifyIfChanged();
  }

  Future<ReconfirmationResult> continueReconfirmation(ReconfirmationRecord record) async {
    final store = _storeSlot;
    return store == null
        ? const ReconfirmationResult(ReconfirmationOutcome.wait)
            .report(ReconfirmationStage.continuePreparation)
        : CommunityWiring.resumeReconfirmation(store: store, auth: _auth, record: record);
  }

  /// Continue the original approval before creating a new sharing intent.
  /// A missing or damaged approval never opens the ordinary writer gate.
  Future<ReconfirmationResult?> continuePendingReconfirmation() async {
    final store = _storeSlot;
    final generation = _authGen;
    bool current() =>
        !_disposed &&
        isStandalone &&
        identical(store, _storeSlot) &&
        generation == _authGen;
    if (store == null || !current()) return null;
    const stage = ReconfirmationStage.continuePreparation;
    try {
      if (!await _reconfirmationPending(store)) return null;
      final record = await retainedReconfirmation(store);
      if (!current()) {
        return const ReconfirmationResult(ReconfirmationOutcome.changed).report(stage);
      }
      return record == null
          ? const ReconfirmationResult(ReconfirmationOutcome.pending).report(stage)
          : await continueReconfirmation(record);
    } on FormatException catch (error) {
      return ReconfirmationResult.fromFailure(error).report(stage, error: error);
    }
  }

  /// Returns true when the only pending reconfirmation hold is a completed
  /// D422 writer waiting to reclaim (`writer_superseded`) or renew an outdated
  /// consent policy (`gate:consent_required`/`gate:consent_outdated`).
  Future<bool> prepareRetainedWriterRecovery() async {
    final store = _storeSlot;
    final generation = _authGen;
    if (_disposed || store == null || !isStandalone) return false;
    final admission = await SharingWorkAdmission.read(
      store,
      foreground: true,
      startSameAccountSharing: true,
    );
    if (_disposed || !identical(store, _storeSlot) || generation != _authGen) {
      return false;
    }
    if (admission?.retainedWriter != null) {
      _reconfirmationHoldsWriterActions = false;
      _setWriterSuperseded(true);
      _notifyIfChanged();
      return true;
    }
    if (admission?.retainedConsentRenewal != null) {
      _reconfirmationHoldsWriterActions = false;
      _notifyIfChanged();
      return true;
    }
    return false;
  }

  bool get mayReviewPendingOfficialChange =>
      !_disposed && isStandalone && !_changingOfficialAccount;

  Future<bool> _reconfirmationPending(
    CommunityStore? store, {bool startSharing = false}
  ) async {
    if (_disposed || store == null || !isStandalone) return false;
    final admission = await SharingWorkAdmission.read(
      store, foreground: true, startSameAccountSharing: startSharing,
    );
    return admission == null ||
        (admission.retainedWriter != null &&
            admission.retainedWriter != _registeredRetainedWriter);
  }

  Future<GateState> refreshNow({bool silent = false}) {
    if (_sharingStartup != null && _sharingStartup != SharingStartupPhase.ready &&
        (!hasStore || SharingScope.service == null)) {
      return refreshPersonal().then((_) => _holdUnpublishedSession());
    }
    if (_awaitingSavedSession &&
        _auth.state.value.phase == CommunityAccountPhase.preparing &&
        _auth.fixedPreparationFailure == null) {
      unawaited(_auth.recheckPreparation());
    }
    return _startRefresh(silent: silent);
  }

  Future<GateState> _startRefresh({
    bool silent = false,
    String? retryWriterScope,
    bool startSharing = false,
    bool bypassCache = false,
  }) async {
    AuthCommitFence.requireOutsideSql();
    final pending = _inFlight;
    if (pending != null) {
      final alreadyLive = _inFlightBypassesCache;
      final result = await pending;
      if (!bypassCache || alreadyLive || _disposed || !result.canEnter) {
        return result;
      }
      return _startRefresh(
        silent: silent,
        retryWriterScope: retryWriterScope,
        startSharing: startSharing,
        bypassCache: true,
      );
    }

    Future<GateState> refresh() => _refresh(
      silent: silent,
      retryWriterScope: retryWriterScope,
      startSharing: startSharing,
      bypassCache: bypassCache,
    );
    // A normal V3 write checks the gate before opening SQL. A fresh account
    // check owns its status/probe work independently of that upload's unit.
    final started = CloudAvailability.operationWriteExecutor == null
        ? refresh()
        : AuthExecutionContext.runOutsideUnit(
            () => CloudAvailability.withoutWriteExecutor(refresh),
          );
    _inFlightBypassesCache = bypassCache;
    return _inFlight = started.whenComplete(() {
      _inFlight = null;
      _inFlightBypassesCache = false;
    });
  }

  /// 서버 상태를 바꾸는 요청(동의 저장 등)이 성공한 **뒤** 상태를 읽는다. 진행 중이던 확인은 저장 전에
  /// 시작했을 수 있어 그 결과에 합류하지 않고, 끝나길 기다린 뒤 새로 읽는다. 서버가 지시한 대기 중이면
  /// 읽지 않는다. 돌려주는 값: 저장 뒤에 시작한 읽기가 실제로 서버 응답을 받았는가.
  Future<bool> refreshAfterChange() => _refreshAfterPending();

  /// The user is starting sharing and can confirm a registration conflict.
  Future<bool> refreshForSharingStart() async {
    AuthCommitFence.requireOutsideSql();
    // A waiter for the same flight can have started another ordinary check.
    // Keep waiting until this request can start its own check synchronously.
    var pending = _inFlight;
    while (pending != null) {
      try {
        await pending;
      } catch (_) {}
      pending = _inFlight;
    }
    final before = _statusReadCount;
    await _startRefresh(startSharing: true);
    return _statusReadCount > before;
  }

  /// 진행 중인 확인에 합류하지 않고, 그 확인이 끝난 뒤 새 확인을 한다. 앞 확인의 결과·오류는
  /// 그 확인을 부른 쪽이 받는다(여기서는 끝나기만 기다린다).
  Future<bool> _refreshAfterPending({
    bool silent = false, bool startSharing = false,
    bool Function()? stillCurrent,
  }) async {
    AuthCommitFence.requireOutsideSql();
    final pending = _inFlight;
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    }
    if (stillCurrent?.call() == false) return false;
    final before = _statusReadCount;
    if (startSharing) {
      await _startRefresh(silent: silent, startSharing: true);
    } else {
      await refreshNow(silent: silent);
    }
    return _statusReadCount > before;
  }

  int _statusReadCount = 0;
  static const _waitingForSavedSession = GateState(
    state: 'verification_required',
    canEnter: false,
    reasons: ['auth_preparation_pending'],
  );
  bool _authWaitWasObserved = false;

  GateState _holdUnpublishedSession() {
    _authWaitWasObserved = true;
    return _waitingForSavedSession;
  }

  bool get _awaitingSavedSession =>
      appMode != 'demo' && appMode != 'unselected' &&
      configStatus() == 'ok' && _auth.verifiedGateSession == null;

  // The adoption reader recognizes these three pre-login placeholder reasons.
  static const _neutralContextReasons = {
    'mode_unselected',
    'demo_mode',
    'gate:kakao_required',
  };

  static bool _isEmptyInactiveContext(Map<String, Object?> row) =>
      row['state'] == 'inactive' &&
      row.containsKey('verified_at') &&
      row['verified_at'] == null &&
      contextFields.every((field) => row.containsKey(field) && row[field] == null);

  static bool _hasPriorSharingContext(Map<String, Object?>? row) =>
      row != null &&
      !(_isEmptyInactiveContext(row) &&
          const {
            ..._neutralContextReasons,
            'mode_change',
            'dataset_change',
            'database_exchange',
            'database_exchange_recovery',
          }.contains(row['inactive_reason']));

  Future<bool> _hasPriorSharedAccountChange(CommunityStore? store) async {
    if (store == null) return false;
    final raw = await store.meta(sharedScopeChangeRecordKey);
    if (raw == null) return false;
    if (!isWriter ||
        await store.meta(officialAccountChangeCompletionKey) != null) {
      return true;
    }
    final official = await _officialAccountId?.call();
    return !isPersonalOnlyOfficialChangeReceipt(
      raw,
      expectedTargetDigest: official == null || official.trim().isEmpty
          ? null
          : officialChangeTargetDigest(official),
    );
  }

  Future<GateState> _refresh({
    bool silent = false,
    String? retryWriterScope,
    bool startSharing = false,
    bool bypassCache = false,
  }) async {
    if (_disposed) return _state;
    _captureOriginConfirmation = null;
    final currentStore = _storeSlot;
    final authGen = _authGen;
    final checkedMode = appMode;
    // 데모는 UI에서 직접 허용한다. 커뮤니티 게이트는 닫아 두어 작업·업로드
    // 권한으로 오용되지 않게 하고 토큰 갱신·클라우드·계정 대조를 전혀 하지 않는다.
    if (checkedMode == 'demo') {
      stopPolling();
      _passedMode = null;
      _lastStatus = null;
      _verifiedAt = null;
      _invalidated = true;
      _notice = null;
      _apply(const GateState(state: 'demo_mode', canEnter: false));
      await _deactivate('demo_mode');
      _checked = true;
      _notifyIfChanged();
      return _state;
    }
    // 첫 실행에서 모드를 아직 고르지 않았다: 어느 모드의 동의인지 모르므로 동의·연결 확인을 하지 않는다.
    if (checkedMode == 'unselected') {
      _passedMode = null;
      _invalidated = true;
      _notice = null;
      _apply(const GateState(state: 'mode_unselected', canEnter: false));
      await _deactivate('mode_unselected');
      _checked = true;
      _notifyIfChanged();
      return _state;
    }
    if (_changingOfficialAccount) return _state;
    // 개인 접근은 로컬 판정(네트워크 0). 서버 확인과 무관하게 항상 갱신한다.
    await refreshPersonal();
    var lastCompleted = GateRefreshCheckpoint.personal;
    try {
      _assertCurrent(authGen, checkedMode);
      if (_awaitingSavedSession) return _holdUnpublishedSession();
      if (_auth.verifiedGateSession?.storageOnly == true) {
        // A strict absence with an unfinished native startup is enough to
        // render a new unselected phone. It never authorizes a denial write.
        if (_hasPriorSharingContext(await currentStore?.context()) ||
            await currentStore?.meta('auth_transition_preparation') != null ||
            await _hasPriorSharedAccountChange(currentStore) ||
            await mayQuerySharingResult() != MayQueryResult.no) {
          return _holdUnpublishedSession();
        }
        _assertCurrent(authGen, checkedMode);
        _state = evaluateGate(config: configStatus(), session: 'none');
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      if (!silent) {
        _checking = true;
        _notifyIfChanged();
      }
      GateState holdSharing({
        String? rejection, bool allowWriterReconnect = false,
      }) {
        _assertCurrent(authGen, checkedMode);
        _reconfirmationHoldsWriterActions = !allowWriterReconnect;
        _localAllowed = false;
        _invalidated = true;
        _apply(
          rejection == null
              ? const GateState(state: 'verification_required', canEnter: false)
              : gateStateForAccessRejection(rejection),
        );
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      Future<GateState?> holdCompletedWriterReconnect() async {
        if (currentStore == null) return null;
        final reconnect = await SharingWorkAdmission.read(
          currentStore, foreground: true, startSameAccountSharing: true,
        );
        _assertCurrent(authGen, checkedMode);
        if (reconnect?.retainedWriter != null) {
          _setWriterSuperseded(true);
          return holdSharing(allowWriterReconnect: true);
        }
        if (reconnect?.retainedConsentRenewal != null) {
          return holdSharing(rejection: 'consent_required');
        }
        return null;
      }

      final reconfirmationPending = await _reconfirmationPending(
        currentStore, startSharing: startSharing,
      );
      _assertCurrent(authGen, checkedMode);
      if (reconfirmationPending) _reconfirmationHoldsWriterActions = true;
      await _loadWriterSuperseded();
      _assertCurrent(authGen, checkedMode);
      if (reconfirmationPending) {
        final retainedHold = await holdCompletedWriterReconnect();
        if (retainedHold != null) return retainedHold;
        if (currentStore != null &&
            await mayQuerySharingResult() == MayQueryResult.yes) {
          bool currentRecovery() => !_disposed && !_changingOfficialAccount &&
              authGen == _authGen && checkedMode == appMode &&
              identical(currentStore, _storeSlot);
          final recovered = await recoverRetainedCloudWriter(
            currentStore,
            auth: _auth,
            live: currentRecovery,
            now: _injectedStatusClock,
          ) ?? await recoverOfficialSaveWriter(
            currentStore,
            auth: _auth,
            live: currentRecovery,
            now: _injectedStatusClock,
          );
          _assertCurrent(authGen, checkedMode);
          if (recovered?.status case final restored?) {
            _reconfirmationHoldsWriterActions = false;
            _writerConnectionFailure = null;
            _acceptPostBindWriter(null, restored, checkedMode);
            return _state;
          }
          if (recovered?.retry == true) {
            _localCloudRetryAt = DateTime.now().add(const Duration(seconds: 30));
            await _scheduleCloudRetry(authGen, checkedMode);
          }
        }
        return holdSharing();
      }
      _assertCurrent(authGen, checkedMode);
      _reconfirmationHoldsWriterActions = false;
      final config = configStatus();
      final phase = _auth.state.value.phase;
      final loginInProgress =
          phase == CommunityAccountPhase.awaitingBrowser ||
          phase == CommunityAccountPhase.exchanging ||
          phase == CommunityAccountPhase.confirmRequired;
      // 최초 로그인 후보는 아직 저장 세션이 아니다. 계정 변경 중이면 기존
      // 저장 세션으로 평소와 똑같이 신원·동의·정지 여부를 확인한다.
      CommunityAccountPhase? confirmedPhase = _auth.verifiedGateSession?.phase;
      if (config == 'ok' && confirmedPhase == null) return _holdUnpublishedSession();
      if (config == 'ok') {
        // A worker may have changed the stored session after the publication.
        // Check both a connection and an absence before deriving a denial.
        try {
          final saved = await _auth.savedSessionPhase();
          if (!loginInProgress && saved != confirmedPhase) {
            await _auth.load();
          }
          confirmedPhase = loginInProgress ? saved : _auth.verifiedGateSession?.phase;
        } on AuthFenceWait {
          return _holdUnpublishedSession();
        }
      }
      if (config == 'ok' && confirmedPhase == null) return _holdUnpublishedSession();
      if (loginInProgress && confirmedPhase == CommunityAccountPhase.disconnected) {
        return _holdUnpublishedSession();
      }
      final session = sessionStatus(savedPhase: confirmedPhase);
      _assertCurrent(authGen, checkedMode);
      // D290: 철회 대기보다 앞에서 묻는다(대기 중인 사람도 끊겼으면 여기서 끝난다).
      final unlinkAsk = _KakaoUnlinkAsk();
      if (await _kakaoUnlinkStep(unlinkAsk)) {
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      _assertCurrent(authGen, checkedMode);
      if (session != 'valid' && await _holdRevokePending()) return _state;
      // A withdrawal whose account was deleted on the server cannot finish
      // with that account; the same Kakao member signed in again ends it here
      // (before this check's access attempt), instead of being told forever to
      // sign in with the withdrawing account. Another member is unchanged.
      if (session == 'valid' && currentStore != null) {
        await CommunityReset.finishIfRejoined(currentStore, auth: _auth);
        _assertCurrent(authGen, checkedMode);
      }
      if (config != 'ok' || session != 'valid') {
        if (config == 'ok' && _awaitingSavedSession) return _holdUnpublishedSession();
        final next = evaluateGate(config: config, session: session);
        _apply(next);
        if (session == 'none' && currentStore != null &&
            await currentStore.context() == null &&
            await mayQuerySharingResult() == MayQueryResult.no) {
          _checked = true;
          _notifyIfChanged();
          return _state;
        }
        _assertCurrent(authGen, checkedMode);
        await _deactivate('gate:${next.state}');
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      // 공유를 선택하지 않은 폰은 서버 상태·정책·진단을 묻지 않는다 —
      // 206 요청·공유 worker 예약·native 제어 시작 금지. 여기까지는 HTTP 0이다.
      // 판정을 읽지 못하면(unknown) 묻지 않고 다음 확인에 맡긴다.
      // 연동 안 함으로 바꾸지 않는다(P2-5).
      lastCompleted = GateRefreshCheckpoint.session;
      final evidence = currentStore == null
          ? null
          : AccessEvidence(currentStore, await SharedPreferences.getInstance());
      final accessAttempt = await evidence?.begin();
      final mayQuery = await mayQuerySharingResult();
      if (mayQuery == MayQueryResult.unknown) {
        await _cloudUnavailable(authGen, checkedMode, statusAttempt: accessAttempt);
        return _state;
      }
      if (mayQuery == MayQueryResult.no) {
        _invalidated = true;
        _lastStatus = null;
        _verifiedAt = null;
        _notice = null;
        _apply(const GateState(state: 'sharing_unselected', canEnter: false));
        await _deactivate('sharing_unselected');
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      if (await CloudAvailability.shared?.coolingDown() ?? false) {
        _assertCurrent(authGen, checkedMode);
        RuntimeDiagnostics.backgroundCheck('status_cooldown', actualHttp: false);
        // 방금 확인한 로그인·동의는 연결 요청의 재시도 대기 때문에 무효로 바꾸지 않는다.
        if (writerConnectionDelayed &&
            canEnter &&
            !_invalidated &&
            (_ageSeconds() ?? double.infinity) <=
                communityGateCacheTtl.inSeconds) {
          return _state;
        }
        await _cloudUnavailable(
          authGen, checkedMode,
          statusAttempt: accessAttempt, fromSyntheticCooldown: true,
        );
        return _state;
      }
      lastCompleted = GateRefreshCheckpoint.sharingSelection;
      final firstToken = await _auth.getAccessToken();
      if (firstToken == null || firstToken.isEmpty) {
        // 이번 확인의 갱신이 방금 invalid grant 로 끝났으면 물어볼 칸이 지금 생겼다.
        // 위에서 이미 물었으면 다시 묻지 않는다(한 확인에 한 번).
        if (await _kakaoUnlinkStep(unlinkAsk)) {
          _checked = true;
          _notifyIfChanged();
          return _state;
        }
        // A withdrawal in progress outranks a lost session/token: the onboarding screen must keep
        // saying "철회 처리 중" (with the Kakao login that finishes it), not the generic expiry.
        if (await _holdRevokePending()) return _state;
        final currentPhase = _auth.verifiedGateSession?.phase;
        if (currentPhase == null) return _holdUnpublishedSession();
        _assertCurrent(authGen, checkedMode);
        final currentSession = sessionStatus(savedPhase: currentPhase);
        if (currentSession == 'valid') {
          await _cloudUnavailable(authGen, checkedMode, statusAttempt: accessAttempt);
          return _state;
        }
        final next = evaluateGate(
          config: config,
          session: currentSession,
        );
        _apply(next);
        await _deactivate('gate:${next.state}');
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      lastCompleted = GateRefreshCheckpoint.token;
      var token = firstToken;
      final storedConnection = await _readStoredConnection();
      final ownership = currentStore == null
          ? null
          : await OwnershipUploadGate.forStore(
              currentStore,
              readIdentity: ProductAuthSessionReader(_auth).readIdentity,
              current: () async =>
                  !_disposed && authGen == _authGen && checkedMode == appMode,
              clock: _statusClock,
            );

      final workAdmission = currentStore == null || !isStandalone
          ? null
          : await SharingWorkAdmission.read(
              currentStore, foreground: true, startSameAccountSharing: startSharing,
            );
      if (isStandalone && currentStore != null &&
          (workAdmission == null ||
              (workAdmission.retainedWriter != null &&
                  workAdmission.retainedWriter != _registeredRetainedWriter))) {
        return holdSharing();
      }
      Future<void> checkAdmission(DatabaseExecutor db) async {
        if (currentStore != null && accessAttempt != null &&
            !statusVerificationMatches(
              accessAttempt.statusGeneration,
              await currentStore.meta(statusVerificationKey, db),
            )) {
          RuntimeDiagnostics.backgroundCheck('status_stale');
          holdSharing();
          throw _GateScopeChanged();
        }
        if (workAdmission == null) return;
        final check = await workAdmission.checkForeground(db);
        if (!check.current) {
          holdSharing(rejection: check.rejection);
          throw _GateScopeChanged();
        }
      }
      Future<void> checkAccessAttempt() async {
        final stale =
            accessAttempt != null &&
            !await evidence!.attemptCurrent(accessAttempt);
        if (currentStore != null) await checkAdmission(currentStore.db);
        _assertCurrent(authGen, checkedMode);
        if (stale) {
          final rejection = await evidence.rejection();
          final sharingHeld = await _reconfirmationPending(currentStore, startSharing: startSharing);
          holdSharing(rejection: sharingHeld ? null : rejection);
          throw _GateScopeChanged();
        }
      }

      lastCompleted = GateRefreshCheckpoint.localEvidence;
      final connectionId = storedConnection?['connection_id'] as String?;
      final liveConnectionProof = isStandalone && connectionId?.isNotEmpty == true;
      late DateTime statusReceivedAt;
      late final CommunityAccountStatus status;
      Future<CommunityAccountStatus> readStatus(String accessToken) =>
          _client().status(
            accessToken: accessToken,
            connectionId: connectionId,
            liveConnectionProof: liveConnectionProof,
            bypassCache: bypassCache,
            now: _statusClock,
            onReceived: (at) => statusReceivedAt = at,
          );
      try {
        try {
          status = await readStatus(token);
        } on CommunityAccountError catch (e) {
          if (!e.isAuth) rethrow;
          // The server did not accept this access token although it has not
          // expired here (e.g. its session was deleted with the account,
          // D282-1). Hand it back to the session owner: a real refresh either
          // gives a new token (asked once more, never again in this check) or
          // ends in "log in again" (refresh_token_not_found -> reauth), which
          // the login screens show. Without this the session kept looking
          // connected until the token expired, while every request failed.
          final renewed = await _auth.getAccessTokenResult(rejected: token);
          _assertCurrent(authGen, checkedMode);
          final next = renewed.accessToken;
          if (renewed.status != CommunityTokenStatus.ok ||
              next == null ||
              next.isEmpty ||
              next == token) {
            rethrow;
          }
          token = next;
          status = await readStatus(next);
        }
      } on CommunityAccountError catch (e) {
        _assertCurrent(authGen, checkedMode);
        if (currentStore != null) await checkAdmission(currentStore.db);
        if (e.serviceUnavailable) {
          final syntheticCooldown = e.code == 'cloud_cooldown';
          if (!syntheticCooldown &&
              CloudAvailability.shared != null &&
              !await CloudAvailability.shared!.coolingDown()) {
            await CloudAvailability.shared!.failed(
              retryAfterSeconds: e.retryAfterSeconds,
              statusCode: e.httpStatus,
            );
          }
          await _cloudUnavailable(
            authGen,
            checkedMode,
            fromSyntheticCooldown: syntheticCooldown,
            statusAttempt: accessAttempt,
          );
        } else {
          _notice = e.message;
          final denied = e.isAuth
              ? 'kakao_reauth_required'
              : e.code == 'contributor_suspended'
              ? 'suspended'
              : e.code;
          if (e.httpStatus == 403 || explicitAccessDenial(denied)) {
            _localAllowed = false;
            _cancelSharingOnDenial(denied);
            if (denied == 'consent_required') {
              await _prepareLocalUse(consentDenied: true);
            }
            final known = explicitAccessDenial(denied)
                ? denied
                : 'needs_foreground';
            _assertCurrent(authGen, checkedMode);
            _apply(GateState(state: known, canEnter: false));
            await _deactivate(
              'gate:$known',
              consentEnded: const {
                'consent_required',
                'consent_revoked',
                'consent_outdated',
              }.contains(known),
            );
          } else {
            invalidate('status:${e.code}');
          }
          _checked = true;
          _notifyIfChanged();
        }
        return _state;
      }
      lastCompleted = GateRefreshCheckpoint.status;
      if (!isCurrentResponse(
        {'generation': authGen, 'mode': checkedMode, 'user_id': null},
        {
          'generation': _authGen,
          'mode': appMode,
          'user_id': null,
          'session': sessionStatus(),
        },
      )) {
        // 이 확인을 시작한 뒤 로그인 상태가 바뀌었다(로그아웃·계정 변경) — 이전 세션의 응답으로 게이트를 열지 않는다(client-rules §4).
        // 새 세션의 확인은 _onAuthChanged 가 이어서 한다.
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      _retryTimer?.cancel();
      _localCloudRetryAt = null;
      if (currentStore != null && await CommunityReset.pending(currentStore) != null) {
        _localAllowed = false;
        await _refreshRevokeAccount();
        _apply(const GateState(state: 'revoke_pending', canEnter: false));
        _notice = '철회하는 중이에요. 자동으로 다시 시도해요.';
        CommunityReset.resumePending(
          currentStore,
          auth: _auth,
          client: accountClient,
        );
        await _deactivate('consent_revoked', consentEnded: true);
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      await checkAccessAttempt();
      // A 200 whose identity block is missing or not a boolean is "cannot verify" (G3), never a
      // reason to reset or to open.
      final rawGate = status.raw['gate'];
      if (rawGate is! Map || rawGate['kakao'] is! bool) {
        await _cloudUnavailable(authGen, checkedMode, statusAttempt: accessAttempt);
        return _state;
      }
      if (ownership != null) {
        try {
          await ownership.acceptStatus(
            status.raw,
            () => _client().ownershipSnapshot(accessToken: token),
          );
        } on FormatException {
          /* Preserve restriction; do not invent a full login/local-sync lock. */
        }
      }
      _lastStatus = status;
      _statusReadCount++;
      if (currentStore != null) {
        await saveIngestStatus(currentStore, status.raw);
        _assertCurrent(authGen, checkedMode);
        // The status is the authority: a missing key is the same as null (notice and 426 mark cleared).
        await ClientNotice.save(currentStore, status.raw['client_notice']);
        // 업로드 일시 중지(5절): `ingest.paused` 가 있으면 그 값이 정본(없으면 저장값 유지).
        await UploadPause.applyStatus(currentStore, status.raw);
      }
      // 필수 버전(6절): 정상 응답에서만 잠그고 푼다(키 없음·해석 불가는 마지막 판정 유지).
      await UpdateRequirement.applyStatus(status.raw);
      _assertCurrent(authGen, checkedMode);
      if (UpdateRequirement.isLocked ||
          ClientNotice.current.value?['level'] == 'required') {
        _localAllowed = false;
        _apply(const GateState(state: 'update_required', canEnter: false));
        await _deactivate('update_required');
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      lastCompleted = GateRefreshCheckpoint.policy;
      _verifiedAt = statusReceivedAt;
      _invalidated = false;
      _notice = null;
      final next = evaluateGate(
        config: config,
        session: session,
        status: status.toGateInput(),
        ageSeconds: 0,
      );
      if (next.canEnter) {
        _hardLocalBlock = null;
        // 서버가 유효 동의를 확인했다 — "전에 유효 동의가 있었음"으로 기록한다.
        // 세션이 끊겨도 서버 재확인 대상으로 남는다(전부 ok migration 아님).
        // 실패는 삼키지 않고 다음 확인에 맡긴다(P3-5: 미처리 비동기 오류 금지).
        try {
          await SharingScope.service?.markHadValidConsent();
        } catch (_) {}
      }
      final account = await _auth.sessionFingerprint();
      final member = await _auth.sessionKakaoId();
      final prior = currentStore != null && account != null
          ? await ConsentHistory(currentStore).latest(account)
          : null;
      final verified = prior?['last_g1'];
      final hadG1 =
          verified is Map && member != null && verified['member'] == member;
      // Decision table (gate_policy.dart / gate-vectors): suspension (G9) is judged before any reset,
      // and a reset only follows a G1 this device saw. The reset consumes that evidence, so a later
      // revoked/none answer for the same account is the consent screen (G4), not another reset.
      if (gatePolicy(gateVector(status.raw, hadG1)) == 'soft_reset') {
        if (appMode == 'server') {
          await _clientOwnReset(account);
          return _state;
        }
        // Read before the reset clears last_g1: a login newer than the one that confirmed G1 stays.
        final g1Session = verified is Map ? verified['session'] : null;
        final nowSession = await _auth.sessionConnectedAt();
        await softReset(
          'account_removed',
          keepSession:
              g1Session is String &&
              nowSession != null &&
              g1Session != nowSession,
        );
        return _state;
      }
      // Client(7절): PC 서버의 게이트를 한 번 묻고, 계정이 다르다고 확인되면 동의 단계보다 먼저 잠근다
      // (엉뚱한 계정의 동의를 바꾸지 않게). 닿지 못함·형식 이상·지문 없음은 새로 잠그지 않는다.
      var clientVerdict = ServerConsentVerdict.unknown;
      if (appMode == 'server') {
        final check = await _clientServerCheck();
        _assertCurrent(authGen, checkedMode);
        clientVerdict = check.verdict;
        await _applyClientAccount(check.result, status.fingerprint);
        _assertCurrent(authGen, checkedMode);
        unawaited(_reportClientCheck(check.result, status));
        if (_clientAccountLock != null) {
          _localAllowed = false;
          _clientWaiting = false;
          _apply(
            const GateState(state: 'client_account_mismatch', canEnter: false),
          );
          await _deactivate('client_account_mismatch');
          _checked = true;
          _notifyIfChanged();
          return _state;
        }
      }
      if (currentStore != null &&
          account != null &&
          !await _flushConsentRecord(account)) {
        _assertCurrent(authGen, checkedMode);
        _localAllowed = false;
        _notice = null;
        _apply(
          const GateState(
            state: 'verification_required',
            canEnter: false,
            reasons: ['consent_record_pending'],
          ),
        );
        await _deactivate('gate:verification_required');
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      if (currentStore != null && account != null) {
        await ConsentHistory(currentStore).event(
          account,
          next.state,
          'server-status',
          admission: workAdmission,
          status: status.raw,
          grant: status.consentGrantId,
        );
        if (next.canEnter &&
            await ConsentHistory(
              currentStore,
            ).uploadBlocked(account, status.consentGrantId)) {
          await _prepareLocalUse(consentDenied: true);
          _assertCurrent(authGen, checkedMode);
          _apply(const GateState(state: 'consent_required', canEnter: false));
          await _deactivate('consent_revoked', consentEnded: true);
          _checked = true;
          _notifyIfChanged();
          return _state;
        }
      }
      if (!next.canEnter) {
        _localAllowed = false;
        _cancelSharingOnDenial(next.state);
        var releasedDormant = false;
        if (next.state == 'consent_required') {
          _assertCurrent(authGen, checkedMode);
          await _clearWriterRegistrationBlock(authGen, checkedMode);
          try {
            await _prepareLocalUse(consentDenied: true);
          } catch (_) {}
          // D216: 서버가 "동의 없음"을 확정했을 때만 묵은 미동의 세션을 정리한다.
          // 동의 흔적이 있는 기존 기여자(outdated 등)는 여기서 세션을 지우지 않는다.
          if (status.consentState == 'none') {
            releasedDormant = await _releaseDormantSessionIfUnconsented(
              account,
              statusConsentState: status.consentState,
              priorHistory: prior,
            );
          }
        }
        _apply(next);
        await _deactivate(
          'gate:${explicitAccessDenial(next.state) ? next.state : 'needs_foreground'}',
          preserveUnshared: releasedDormant,
        );
        _checked = true;
        _notifyIfChanged();
        return _state;
      }
      if (status.hasOfficialAccount && !status.officialAccountValid) {
        await _cloudUnavailable(authGen, checkedMode, statusAttempt: accessAttempt);
        return _state;
      }
      // Client에는 공식 로그인 설정이 없다. 연결된 PC가 자기 설정과 대조한다.
      var recoveredOutbox = 0;
      if (isWriter) {
        lastCompleted = GateRefreshCheckpoint.consent;
        final officialId = await _officialAccountId?.call();
        _assertCurrent(authGen, checkedMode);
        if (officialId != null &&
            officialId.trim().isNotEmpty &&
            status.officialDatasetKey != null &&
            status.officialDatasetKey != datasetKeyForOfficialId(officialId)) {
          _apply(
            const GateState(
              state: 'official_account_mismatch',
              canEnter: false,
            ),
          );
          _notice = officialAccountErrorMessage('official_account_mismatch');
          await _deactivate('official_account_mismatch');
          _checked = true;
          _notifyIfChanged();
          return _state;
        }
        // 카카오 로그인·동의가 끝나도, 이 기기의 신고 자료가 다른 카카오 계정 것이면 들어가지 않는다(자료를 지우거나 로그아웃할 때까지).
        // 다른 계정의 자료가 남아 있으면 writer 연결도 만들지 않는다(PC services/community_gate.py _check_owner 와 같은 규칙).
        final owner = await _checkOwner();
        _assertCurrent(authGen, checkedMode);
        if (owner != 'ok') {
          await _blockDataOwner(owner);
          return _state;
        }
        try {
          await _checkAccountChangeComplete?.call();
        } on ForeignDatabaseException {
          _assertCurrent(authGen, checkedMode);
          _apply(
            const GateState(
              state: 'official_account_change_required',
              canEnter: false,
            ),
          );
          await _deactivate('official_account_change_required');
          _checked = true;
          _notifyIfChanged();
          return _state;
        }
        lastCompleted = GateRefreshCheckpoint.owner;
        await checkAccessAttempt();
        if (workAdmission?.retainedWriter case final reconnect?) {
          final expectedGrant = _registeredRetainedWriterGrant ?? reconnect.grant;
          if (storedConnection?['dataset_key'] != reconnect.dataset ||
              account != reconnect.fingerprint ||
              status.fingerprint != reconnect.fingerprint ||
              !hasCurrentConsent(status.raw) ||
              !status.confirmsActiveWriter(
                connectionId: storedConnection?['connection_id'],
                dataset: reconnect.dataset,
                writerEpoch: storedConnection?['writer_epoch'],
                ownerFingerprint: account,
                consentGrant: expectedGrant,
                policyVersion: status.consentPolicyVersion,
                policyHash: status.grantConsentTextSha256,
              )) {
            return holdSharing(allowWriterReconnect: true);
          }
        }
        if (workAdmission?.retainedConsentRenewal case final renewal?) {
          if (account != renewal.fingerprint ||
              status.fingerprint != renewal.fingerprint ||
              status.officialDatasetKey != renewal.dataset ||
              !hasCurrentConsent(status.raw)) {
            return holdSharing(rejection: 'consent_required');
          }
        }
        final active = bypassCache ? await currentStore?.activeContext() : null;
        final activeOfficialId = bypassCache
            ? await _officialAccountId?.call()
            : null;
        bool matchesActiveConnection(Map<String, Object?>? stored) =>
            active != null &&
            stored != null &&
            stored['connection_id'] == active['connection_id'] &&
            stored['writer_epoch'] == active['writer_epoch'] &&
            stored['dataset_key'] == active['dataset_key'];

        final sameActiveWriter = active != null &&
            matchesActiveConnection(storedConnection) &&
            activeOfficialId != null &&
            activeOfficialId.trim().isNotEmpty &&
            datasetKeyForOfficialId(activeOfficialId) == active['dataset_key'] &&
            active['contributor_fingerprint'] == account &&
            active['source_app'] == 'safetyreport-mobile' &&
            active['source_mode'] == (isStandalone ? 'standalone' : 'client') &&
            !_writerSuperseded &&
            status.confirmsActiveWriter(
              connectionId: active['connection_id'],
              dataset: active['dataset_key'],
              writerEpoch: active['writer_epoch'],
              ownerFingerprint: active['contributor_fingerprint'],
              consentGrant: active['consent_grant_id'],
              policyVersion: active['policy_version'],
              policyHash: active['consent_text_sha256'],
            ) &&
            await currentStore?.meta(reconnectOutboxKey) == null;
        _assertCurrent(authGen, checkedMode);
        // An upload status refresh can reuse the already-verified active
        // connection. Binding/recovery still runs for any changed scope.
        final blocked = await _ensureWriterConnection(
          status,
          token,
          storedConnection,
          authGen,
          checkedMode,
          retryWriterScope: retryWriterScope,
          startSharing: startSharing,
          refreshManifest: !sameActiveWriter,
        );
        _writerConnectionFailure = blocked;
        lastCompleted = GateRefreshCheckpoint.writer;
        if (blocked == null) {
          _assertCurrent(authGen, checkedMode);
          final currentOwner = await _checkOwner();
          _assertCurrent(authGen, checkedMode);
          if (currentOwner != 'ok') {
            await _blockDataOwner(currentOwner);
            return _state;
          }
          await checkAccessAttempt();
          final reuseContext = sameActiveWriter &&
              matchesActiveConnection(await _readStoredConnection());
          _assertCurrent(authGen, checkedMode);
          if (!reuseContext) {
            recoveredOutbox = await _activateContext(
              status,
              authGen,
              checkedMode,
              observedConnection: storedConnection,
              verifyRecoverySql: checkAdmission,
            );
          }
        } else {
          await _deactivate('writer:${blocked.code}');
          if (blocked.transient) {
            _localCloudRetryAt = DateTime.now().add(
              const Duration(seconds: 30),
            );
            await _scheduleCloudRetry(authGen, checkedMode);
          }
          if (blocked.code == 'official_account_mismatch' ||
              blocked.code == 'official_account_taken') {
            _apply(GateState(state: blocked.code, canEnter: false));
            _checked = true;
            _notifyIfChanged();
            return _state;
          }
          if (owner == 'empty' && !blocked.transient) {
            await _blockDataOwner(owner, deactivate: false);
            return _state;
          }
        }
      } else {
        // Client: 폰은 writer 가 아니다(업로드·자정 없음). 서버가 자기 게이트로 올린다. 데모도 writer 가 아니다.
        _clientWaiting = false;
        if (appMode == 'server') {
          // Only an explicit PC refusal locks. An unreachable PC (network, timeout, 5xx, no answer)
          // keeps the previous Client behaviour and shows "server check pending" only. A PC whose
          // community setup is missing (503) is not a lock either: only the notice is shown.
          if (clientVerdict == ServerConsentVerdict.refused) {
            _lockClient();
            _checked = true;
            return _state;
          }
          _clientWaiting =
              clientVerdict == ServerConsentVerdict.unknown &&
              !_clientServerUnconfigured;
        }
        await _deactivate(appMode == 'demo' ? 'demo_mode' : 'client_mode');
      }
      _assertCurrent(authGen, checkedMode);
      if (!writerConnectionDelayed &&
          (await CloudAvailability.shared?.coolingDown() ?? false)) {
        await _cloudUnavailable(authGen, checkedMode, statusAttempt: accessAttempt);
        return _state;
      }
      lastCompleted = GateRefreshCheckpoint.context;
      _localAllowed = false;
      await checkAccessAttempt();
      if (currentStore != null && account != null && member != null) {
        final official = isWriter ? await _officialAccountId?.call() : null;
        await ConsentHistory(currentStore).markG1(
          account,
          member,
          official == null ? null : datasetKeyForOfficialId(official),
          admission: workAdmission,
          session: await _auth.sessionConnectedAt(),
          successfulAt: _verifiedAt,
          expectedAccessRevision: accessAttempt?.denial,
          expectedNativeRevision: accessAttempt?.nativeRevision,
        );
        if (evidence != null &&
            accessAttempt != null &&
            isWriter &&
            !writerConnectionDelayed) {
          final prefs = await SharedPreferences.getInstance();
          final binding = await AccessBinding.current(
            currentStore,
            prefs,
            auth: _auth,
            namespace:
                _projectNamespaceOverride?.call() ??
                projectNamespace(_config.supabaseUrl),
            dbOwner: _checkDataOwnerOverride == null
                ? null
                : () async => await _checkDataOwnerOverride(member) == 'ok'
                      ? member
                      : null,
          );
          if (binding != null) {
            final uploadVerified = status.confirmsActiveWriter(
              connectionId: binding.context['connection_id'],
              dataset: binding.dataset,
              writerEpoch: binding.context['writer_epoch'],
              ownerFingerprint: binding.owner,
              consentGrant: binding.context['consent_grant_id'],
              policyVersion: binding.context['policy_version'],
              policyHash: binding.context['consent_text_sha256'],
            );
            final confirmed = await evidence.confirm(
              binding,
              accessAttempt,
              _verifiedAt!,
              verifySql: checkAdmission,
              current: () async {
                _assertCurrent(authGen, checkedMode);
                return await _auth.sessionFingerprint() == account;
              },
              adoptLegacyQueue: await evidence.canAdoptLegacyQueue(
                binding,
                prior,
                _verifiedAt!,
              ),
              uploadVerified: uploadVerified,
              reconfirmationId: uploadVerified
                  ? (workAdmission?.retainedWriter != null &&
                            workAdmission?.retainedWriter ==
                                _registeredRetainedWriter
                        ? _registeredRetainedWriter?.confirmationId
                        : workAdmission?.retainedConsentRenewal?.confirmationId)
                  : null,
              liveStatus: liveConnectionProof,
            );
            // An ordinary account verdict can keep personal access open.
            // Only published writer proof can settle the send barrier.
            if (!confirmed) {
              if (uploadVerified ||
                  !statusVerificationPending(accessAttempt.statusGeneration)) {
                return _state;
              }
              await checkAccessAttempt();
            }
            final owner = binding.sessionOwnerId;
            final grant = binding.context['consent_grant_id'];
            if (uploadVerified &&
                owner != null &&
                grant is String &&
                grant == status.consentGrantId) {
              final proof = CaptureOriginConfirmation(
                binding: binding,
                attempt: accessAttempt,
                owner: owner,
                current: () async {
                  if (authGen != _authGen ||
                      checkedMode != appMode ||
                      !identical(currentStore, _storeSlot)) {
                    return false;
                  }
                  final live = await _auth.externalAuthSession();
                  return live?.usable == true &&
                      live?.ownerId == owner &&
                      live?.loginInstance == binding.login &&
                      authGen == _authGen &&
                      checkedMode == appMode;
                },
              );
              _captureOriginConfirmation = proof;
              final sameAccount = workAdmission?.closesAccountChangeHold == true;
              final advanceRetainedGrant =
                  (workAdmission?.retainedWriter != null &&
                      workAdmission?.retainedWriter ==
                          _registeredRetainedWriter &&
                      _registeredRetainedWriterGrant == grant &&
                      grant != workAdmission!.retainedWriter!.grant) ||
                  (workAdmission?.retainedConsentRenewal != null &&
                      grant != workAdmission!.retainedConsentRenewal!.grant);
              final advanceRetainedWriter =
                  workAdmission?.retainedWriter != null &&
                  workAdmission!.retainedWriter == _registeredRetainedWriter &&
                  _registeredRetainedWriterGrant == grant &&
                  grant == workAdmission.retainedWriter!.grant &&
                  grant != workAdmission.retainedWriter!.originalGrant;
              final ordinaryWriterAdvance =
                  confirmed &&
                  workAdmission?.allowsOrdinaryWriterOriginAdvance == true;
              if (!sameAccount || startSharing || ordinaryWriterAdvance) {
                try {
                  var firstResult = CaptureOriginRecordResult.refused;
                  if (!sameAccount || startSharing) {
                    firstResult = await recordLocalCaptureOrigin(
                      store: currentStore,
                      confirmation: proof,
                      grantId: grant,
                      legacyOnly:
                          !sameAccount &&
                          !advanceRetainedGrant &&
                          !advanceRetainedWriter,
                      replaceUnboundOrigin: sameAccount,
                      allowGrantAdvance: advanceRetainedGrant,
                      allowWriterAdvance: advanceRetainedWriter,
                    );
                  }
                  if (firstResult != CaptureOriginRecordResult.promoted &&
                      firstResult != CaptureOriginRecordResult.inserted &&
                      ordinaryWriterAdvance &&
                      !advanceRetainedGrant &&
                      !advanceRetainedWriter) {
                    // This device has no D422 ReconfirmationRecord. The legacy
                    // writers above refuse to move an ordinary origin, so the
                    // live-confirmed writer advances it without touching the
                    // grant, revision or other origin fields.
                    await recordLocalCaptureOrigin(
                      store: currentStore,
                      confirmation: proof,
                      grantId: grant,
                      allowWriterAdvance: true,
                    );
                  }
                } catch (error) {
                  RuntimeDiagnostics.emit(
                    RuntimeDiagEvent.channel,
                    RuntimeDiagStage.error,
                    code: 'sharing_recovery_blocked',
                    error: error,
                  );
                }
              }
            }
            if (confirmed) await UserActionNotifier.setAccessAction(null);
          }
        }
      }
      lastCompleted = GateRefreshCheckpoint.accessEvidence;
      if (currentStore != null) await ConsentHistory(currentStore).clearCapture();
      if (await _reconfirmationPending(
        currentStore,
        startSharing: startSharing &&
            workAdmission?.retainedWriter == null &&
            workAdmission?.retainedConsentRenewal == null,
      )) {
        return await holdCompletedWriterReconnect() ?? holdSharing();
      }
      _assertCurrent(authGen, checkedMode);
      _apply(next);
      _passedMode = checkedMode;
      lastCompleted = GateRefreshCheckpoint.state;
      if (_writerSuperseded) {
        await persistForBackground();
        await UserActionNotifier.setWriterSuperseded(true);
      }
      if (recoveredOutbox > 0) CommunityUploadHooks.wakeUploadNow('recovery');
      _checked = true;
      final store = currentStore;
      if (store != null && await deletionState(store: store) == 'unconfirmed') {
        _notice = deletionRetryNoticeText;
      }
      _notifyIfChanged();
      if (!_firstPassFired) {
        _firstPassFired = true;
        for (final cb in _onFirstPassed) {
          try {
            await cb();
          } catch (_) {}
        }
      }
      if (_resumeWriterGeneration == authGen &&
          _writerConnectionFailure == null &&
          !_writerSuperseded &&
          canEnter) {
        _resumeWriterGeneration = null;
        _resumeWriterAfterCheck(authGen, checkedMode);
      }
      return _state;
    } on _GateScopeChanged {
      return _state;
    } catch (e) {
      if (_disposed || authGen != _authGen || checkedMode != appMode) {
        return _state;
      }
      // An unexpected failure used to escape refreshNow and leave the previous (often initial) state on
      // screen: the retry button looked dead and the generic "server" text stayed although the server
      // answered (2026-11-08 fold). A passed gate is not closed by this; a blocked one says what failed.
      RuntimeDiagnostics.localDb('gate_refresh', e, lastCompleted: lastCompleted);
      if (!_state.canEnter) {
        _apply(
          GateState(
            state: 'verification_required',
            canEnter: false,
            reasons: [
              e is DatabaseStorageBusy || e is DatabaseException
                  ? 'local_db_unavailable'
                  : 'local_check_failed',
            ],
          ),
        );
      }
      _checked = true;
      _notifyIfChanged();
      return _state;
    } finally {
      if (!silent) {
        _checking = false;
        _notifyIfChanged();
      }
    }
  }

  bool _revokeAccountMismatch = false;
  String? _revokeAccountName;

  /// 철회 대기 중 철회하던 계정이 아닌 다른 카카오 계정으로 로그인했는가(그 계정으로는 철회를 마칠 수 없다 —
  /// 조용히 잠기지 않도록 화면이 안내와 로그아웃을 보인다. PC 와 같음).
  bool get revokeAccountMismatch => _revokeAccountMismatch;

  /// 철회 중인 계정의 표시 이름(철회를 시작할 때 적어 둔 값, 없으면 null).
  String? get revokeAccountName => _revokeAccountName;

  Future<void> _refreshRevokeAccount() async {
    final currentStore = _storeSlot;
    _revokeAccountMismatch = false;
    _revokeAccountName = null;
    try {
      final item = currentStore == null ? null : await CommunityReset.pending(currentStore);
      if (item == null || sessionStatus() != 'valid') return;
      final account = await _auth.sessionFingerprint();
      if (account != null && account != item['account']) {
        _revokeAccountMismatch = true;
        _revokeAccountName = item['display_name'] as String?;
      }
    } catch (_) {}
  }

  /// While a withdrawal is pending the gate stays `revoke_pending` whatever the session looks like.
  Future<bool> _holdRevokePending() async {
    final currentStore = _storeSlot;
    final store = currentStore;
    if (store == null || await CommunityReset.pending(store) == null) {
      return false;
    }
    _localAllowed = false;
    await _refreshRevokeAccount();
    _apply(const GateState(state: 'revoke_pending', canEnter: false));
    _notice = '철회하는 중이에요. 자동으로 다시 시도해요.';
    CommunityReset.resumePending(store, auth: _auth, client: accountClient);
    await _deactivate('consent_revoked', consentEnded: true);
    _checked = true;
    _notifyIfChanged();
    return true;
  }

  Future<({ServerConsentVerdict verdict, CommunityGateLinkResult? result})>
  _clientServerCheck() async {
    const unknown = (verdict: ServerConsentVerdict.unknown, result: null);
    final override = _serverGateOverride;
    if (override != null) {
      try {
        final result = await override();
        return (verdict: ClientServerConsent.verdict(result), result: result);
      } catch (_) {
        return unknown;
      }
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      return await ClientServerConsent.check(prefs);
    } catch (_) {
      return unknown;
    }
  }

  /// Client 계정 불일치 잠금(7절). 잠금은 PC 주소·키 범위로 저장해 재시작해도 유지한다(해제는 같은 계정 확인 또는
  /// 서버 계정 정보가 사라졌을 때만). 값이 있으면 잠금 중이며, 서버 표시 이름(없으면 빈 문자열)을 담는다.
  String? _clientAccountLock;

  /// 메모리 잠금이 판정된 범위(PC 주소·키 지문, 휴대폰 카카오 계정 지문). 범위가 바뀌면 다시 읽는다(R1-5).
  String? _clientAccountLockServer;
  String? _clientAccountLockPhone;
  bool _clientServerUnconfigured = false;
  bool _clientServerNeedsOnboarding = false;
  static const clientAccountLockKey = 'community_client_account_lock_v1';

  /// Client: 휴대폰과 서버의 카카오 계정이 다르다고 확인되어 잠겼는가. Client 모드에서만 의미가 있다.
  bool get clientAccountLocked =>
      appMode == 'server' && _clientAccountLock != null;

  /// 모드·서버 주소·계정이 바뀌면 메모리 잠금을 버린다(다음 판정이 그 범위의 저장값을 다시 읽는다, R1-5).
  void _forgetClientAccountLock() {
    _clientAccountLock = null;
    _clientAccountLockServer = null;
    _clientAccountLockPhone = null;
  }

  /// 저장된 PC 주소·키가 메모리 잠금의 범위와 다르면 잠금을 버린다(설정에서 서버를 바꾼 뒤 새 서버에 닿지 못해도
  /// 비교한 적 없는 서버에 잠금이 남지 않게).
  Future<void> _revalidateClientAccountLock() async {
    if (_clientAccountLock == null) return;
    final scope = await _clientLockScope();
    if (_disposed || _clientAccountLock == null) return;
    if (appMode == 'server' && scope == _clientAccountLockServer) return;
    _forgetClientAccountLock();
    notifyListeners();
  }

  /// 잠금 화면에 보일 서버 쪽 카카오 표시 이름(모르면 null).
  String? get clientAccountServerName =>
      (_clientAccountLock?.isEmpty ?? true) ? null : _clientAccountLock;

  /// Client: 서버가 커뮤니티 설정을 마치지 않았다(503 community_disabled·community_unconfigured). 잠그지 않고 안내만.
  bool get clientServerUnconfigured => _clientServerUnconfigured;

  /// Client: 서버가 카카오 로그인 전이라 "온보딩 필요"로 거절했다(잠금 화면에서 서버 계정 카드로 보낸다).
  bool get clientServerNeedsOnboarding => _clientServerNeedsOnboarding;

  Future<String?> _clientLockScope() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return ClientServerConsent.fingerprint(
        prefs.getString(AppPrefsKeys.baseUrl) ?? '',
        prefs.getString(AppPrefsKeys.apiKey) ?? '',
      );
    } catch (_) {
      return null;
    }
  }

  Future<String?> _readClientAccountLock(
    String? scope,
    String? phoneFingerprint,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final raw = prefs.getString(clientAccountLockKey);
      final value = raw == null ? null : jsonDecode(raw);
      if (value is! Map || value['scope'] != scope) {
        return null;
      }
      // 다른 휴대폰 카카오 계정으로 잠근 기록은 이 계정의 잠금이 아니다(그 계정은 다시 비교한다).
      final phone = value['phone'];
      if (phone is String && phone != phoneFingerprint) return null;
      final name = value['server_name'];
      return name is String ? name : '';
    } catch (_) {
      return null;
    }
  }

  Future<void> _applyClientAccount(
    CommunityGateLinkResult? result,
    String? phoneFingerprint,
  ) async {
    final code = result?.code;
    _clientServerUnconfigured =
        result != null &&
        !result.isOk &&
        (code == 'community_disabled' || code == 'community_unconfigured');
    _clientServerNeedsOnboarding = result?.needsOnboarding ?? false;
    final scope = await _clientLockScope();
    if (_clientAccountLock == null ||
        _clientAccountLockServer != scope ||
        _clientAccountLockPhone != phoneFingerprint) {
      _clientAccountLock = await _readClientAccountLock(
        scope,
        phoneFingerprint,
      );
      _clientAccountLockServer = scope;
      _clientAccountLockPhone = phoneFingerprint;
    }
    final data = result?.isOk == true ? result!.data : null;
    final decision = clientAccountVerdict(
      data?.cast<String, Object?>(),
      phoneFingerprint,
    );
    if (decision == 'keep') return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (decision == 'unlock') {
        _clientAccountLock = null;
        await prefs.remove(clientAccountLockKey);
        return;
      }
      final account = data!['account'] as Map;
      final name = account['display_name'];
      _clientAccountLock = name is String ? name : '';
      await prefs.setString(
        clientAccountLockKey,
        jsonEncode({
          'scope': scope,
          'phone': phoneFingerprint,
          'server_name': _clientAccountLock,
        }),
      );
    } catch (_) {}
  }

  /// 설정 단계 보고(4-2) `client_server_checked`: 정확히 6키, 지문·이름은 보내지 않는다.
  Future<void> _reportClientCheck(
    CommunityGateLinkResult? result,
    CommunityAccountStatus phone,
  ) async {
    try {
      // 응답을 받았는가(HTTP 상태가 있는 답). 연결 실패·시간 초과·호환성 확인 실패는 false 이고 나머지는 null.
      final reachable =
          result != null &&
          (result.isOk || (!result.offline && result.httpStatus != null));
      Map<String, Object?> client;
      if (!reachable) {
        client = {
          'server_reachable': false,
          'server_version': null,
          'server_community_supported': null,
          'server_logged_in': null,
          'server_consent_active': null,
          'account_match': null,
        };
      } else {
        final data = result.data;
        final consent = data?['consent'];
        final account = data?['account'];
        final serverFp = account is Map ? account['fingerprint'] : null;
        client = {
          'server_reachable': true,
          // PC 게이트 응답에는 버전이 없다 — 버전을 따로 묻지 않는다(추가 요청 없음).
          'server_version': null,
          'server_community_supported': !_clientServerUnconfigured,
          'server_logged_in': result.needsOnboarding
              ? false
              : data?['kakao'] is bool
              ? data!['kakao'] as bool
              : null,
          'server_consent_active': consent is Map && consent['state'] is String
              ? consent['state'] == 'active'
              : null,
          'account_match':
              isAccountFingerprint(serverFp) &&
                  isAccountFingerprint(phone.fingerprint)
              ? serverFp == phone.fingerprint
              : null,
        };
      }
      await SetupProgressReporter.report(
        stage: 'client_server_checked',
        mode: setupMode,
        client: client,
      );
    } catch (_) {}
  }

  /// Client only: the connected PC could not be asked (shown as "server check pending", never a lock).
  bool get clientServerCheckPending => _clientWaiting;

  /// Client only: a later PC probe (version recheck) failed to reach the PC. Shows the same
  /// non-blocking "waiting" note; the next gate refresh re-asks and clears it.
  void markClientServerUnreachable() {
    if (_disposed || appMode != 'server' || _clientWaiting) return;
    _clientWaiting = true;
    _notifyIfChanged();
  }

  String? _ownerError;

  /// 서버 연결 전 읽기 전용 검사. 빈 주인은 연결 성공 뒤에만 기록한다.
  Future<String> _checkOwner() async {
    _ownerError = null;
    String? kakaoId;
    try {
      kakaoId = await _auth.currentKakaoId();
    } on CommunityKakaoIdUnavailable catch (e) {
      _ownerError = e.code;
    } catch (_) {
      _ownerError = 'auth_unavailable';
    }
    if (kakaoId == null || kakaoId.isEmpty) {
      _ownerError ??= 'kakao_id_missing';
      return 'unknown';
    }
    try {
      return await (_checkDataOwnerOverride ?? LocalDbService.checkOwner)(
        kakaoId,
      );
    } catch (e) {
      _ownerError = 'local_db_unavailable';
      RuntimeDiagnostics.localDb('gate_owner', e);
      return 'unknown';
    }
  }

  Future<void> _blockDataOwner(String owner, {bool deactivate = true}) async {
    final blocked = owner == 'mismatch' || owner == 'quarantined'
        ? GateState(
            state: 'db_owner_mismatch',
            canEnter: false,
            reasons: [
              owner == 'quarantined'
                  ? 'data_owner_quarantined'
                  : 'db_owner_mismatch',
            ],
          )
        : GateState(
            state: 'verification_required',
            canEnter: false,
            reasons: ['data_owner_unverified', ?_ownerError],
          );
    _localAllowed = false;
    _apply(blocked);
    if (deactivate) await _deactivate('gate:${blocked.state}');
    _checked = true;
    _notifyIfChanged();
  }

  /// 백그라운드 업로드(Workmanager)가 읽는 게이트 캐시(`isGateCacheFresh`, T6). ok 가 아니면 즉시 막힌다.
  static const String gateCacheKey = 'community_gate_cache_v1';

  void _apply(GateState next) {
    _state = next;
    final generation = _authGen;
    final mode = appMode;
    _gateCacheTail = _gateCacheTail.then(
      (_) => _writeGateCache(next, generation, mode),
    );
  }

  Future<void> _gateCacheTail = Future<void>.value();

  /// 네이티브 서비스는 시작 즉시 캐시를 읽으므로 기록 완료 뒤 시작한다.
  Future<void> persistForBackground() => _gateCacheTail;
  Future<void> _writeGateCache(
    GateState next,
    int generation,
    String mode,
  ) async {
    final currentStore = _storeSlot;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_disposed ||
          generation != _authGen ||
          mode != appMode ||
          !identical(next, _state)) {
        return;
      }
      final previous = AccessEvidence.decode(prefs.getString(gateCacheKey));
      final identity = AccessEvidence.decode(
        prefs.getString(processingIdentityKey),
      );
      final currentAccount = await _auth.sessionFingerprint();
      final stableOwner =
          identity?['owner'] == currentAccount ||
              previous?['owner'] == currentAccount
          ? currentAccount
          : null;
      Future<void> publish() async {
        await prefs.reload();
        if (_disposed ||
            generation != _authGen ||
            mode != appMode ||
            !identical(next, _state)) {
          return;
        }
        await prefs.setString(
          gateCacheKey,
          jsonEncode({
            // 저장된 거절에서 온 상태인데 그 화면 이름이 접근 거절이 아니면(예:
            // needs_foreground → verification_required) 원문을 남긴다. 화면 이름으로 덮으면
            // 다른 엔진이 읽는 거절 기록이 사라진다. 화면 이름이 거절이면(예: logout →
            // kakao_required) 예전처럼 이름을 쓴다 — 캐시 상태를 이름으로 읽는 곳(D250
            // 판독의 중립 상태 등)이 있다.
            'state':
                next.accessRejectionSource != null &&
                    !explicitAccessDenial(next.state)
                ? next.accessRejectionSource
                : next.state,
            'owner': next.canEnter ? _lastStatus?.fingerprint : stableOwner,
            'last_success_at': next.canEnter
                ? _verifiedAt?.millisecondsSinceEpoch
                : (identity?['last_success_at'] ??
                      previous?['last_success_at']),
            'verified_at':
                (next.canEnter
                        ? (_verifiedAt ?? DateTime.now())
                        : DateTime.now())
                    .millisecondsSinceEpoch,
          }),
        );
      }

      if (currentStore != null) {
        await currentStore.transaction((tx) async {
          if (next.canEnter &&
              await currentStore.meta('access_explicit_denial_v1', tx) != null) {
            return;
          }
          await publish();
        });
      } else {
        await publish();
      }
    } catch (_) {}
  }

  Future<void> _deactivate(
    String reason, {
    bool consentEnded = false,
    bool preserveUnshared = false,
  }) async {
    final currentStore = _storeSlot;
    final generation = _authGen;
    final mode = appMode;
    final state = _state;
    if (_disposed) return;
    if (reason == 'login' && isStandalone && currentStore != null) {
      try {
        if (!currentStore.db.isOpen ||
            await _reconfirmationPending(currentStore)) {
          return;
        }
        _assertCurrent(generation, mode);
        if (!identical(state, _state)) return;
      } on _GateScopeChanged {
        return;
      } catch (error) {
        // Without the retained record, this login cannot safely change context.
        if (!_disposed && currentStore.db.isOpen) {
          RuntimeDiagnostics.localDb('gate_deactivate', error);
        }
        return;
      }
    }
    if (const {
      'login',
      'logout',
      'mode_change',
      'dataset_change',
      'official_account_change',
      'consent_revoked',
    }.contains(reason)) {
      _reconnectPreparationError = null;
    }
    if (!reason.startsWith('writer:')) {
      _manifestError = null;
      _retryTimer?.cancel();
      _writerConflict = null;
      _checkedWriterScope = null;
      _writerConnectionFailure = null;
      if (reason != 'cloud_unavailable') _setWriterSuperseded(false);
    }
    final deny = reason.startsWith('gate:') ? reason.substring(5) : reason;
    final readonlyWriterResult = const {
      'writer:connection_superseded',
      'writer:writer_superseded',
    }.contains(reason);
    // A fresh foreground account/data confirmation still permits reading when
    // another writer owns uploading. Headless blocked/needsForeground and all
    // cached-upload checks remain denied; no cached result activates a writer.
    if (currentStore != null && explicitAccessDenial(deny) && !readonlyWriterResult) {
      try {
        await AccessEvidence(
          currentStore,
          await SharedPreferences.getInstance(),
        ).reject(
          deny,
          preserveUnshared: preserveUnshared,
          stillCurrent: () =>
              !_disposed && generation == _authGen && mode == appMode,
        );
      } catch (_) {
        /* A disposed/closed store must not leak an unawaited failure. */
      }
    }
    if (const {
      'suspended',
      'kakao_required',
      'kakao_reauth_required',
      'official_account_mismatch',
      'official_account_taken',
      'official_account_change_required',
      'db_owner_mismatch',
    }.contains(deny)) {
      _hardLocalBlock = deny;
    }
    try {
      final account = await _auth.sessionFingerprint();
      if (currentStore != null &&
          account != null &&
          const {
            'suspended',
            'kakao_required',
            'kakao_reauth_required',
            'official_account_mismatch',
            'official_account_taken',
            'official_account_change_required',
            'db_owner_mismatch',
            'logout',
          }.contains(deny)) {
        await ConsentHistory(currentStore).event(
          account,
          deny == 'logout' ? 'kakao_required' : deny,
          'local-gate',
        );
        await ConsentHistory(currentStore).clearCapture();
        _localAllowed = false;
      }
      await currentStore?.transaction((tx) async {
        bool current() =>
            !_disposed &&
            generation == _authGen &&
            mode == appMode &&
            identical(state, _state);
        if (!current()) return;
        if (const {
          'mode_unselected',
          'demo_mode',
          'mode_change',
          'dataset_change',
        }.contains(reason)) {
          final existing = await currentStore.context(tx);
          if (!current() ||
              existing == null ||
              ((reason == 'mode_change' || reason == 'dataset_change') &&
                  _isEmptyInactiveContext(existing) &&
                  _neutralContextReasons.contains(existing['inactive_reason']))) {
            return;
          }
        }
        await currentStore.deactivateContext(
          reason,
          executor: tx,
          preserveUnshared: preserveUnshared,
        );
      });
    } catch (_) {}
    if (consentEnded) {
      await _clearWriterRegistrationBlock(generation, mode);
    }
  }

  Future<int> _activateContext(
    CommunityAccountStatus status,
    int generation,
    String mode, {
    Map<String, Object?>? observedConnection,
    ReconfirmationStatus? reconfirmed,
    Future<void> Function(Transaction)? verifyRecoverySql,
    Future<void> Function(Transaction)? onContextWritten,
  }) async {
    final currentStore = _storeSlot;
    final store = currentStore;
    if (store == null) return 0;
    var recovered = 0;
    final stored = await _readStoredConnection();
    _assertCurrent(generation, mode);
    final observedId = observedConnection?['connection_id'];
    final reported = status.connection;
    final reportedId = reported?['connection_id'];
    final confirmedActive =
        observedId is String &&
        observedId.isNotEmpty &&
        reported?['status'] == 'active' &&
        (reportedId == null || reportedId == observedId) &&
        stored?['connection_id'] == observedId &&
        stored?['dataset_key'] == observedConnection?['dataset_key'];
    var step = 'activation_context_write';
    try {
      await store.transaction((tx) async {
        _assertCurrent(generation, mode);
        if (reconfirmed != null &&
            (stored?['connection_id'] != reconfirmed.connection ||
             stored?['dataset_key'] != status.officialDatasetKey ||
             stored?['writer_epoch'] != status.connection?['writer_epoch'])) {
          throw const AuthFenceWait('reconfirmation_changed');
        }
        await verifyRecoverySql?.call(tx);
        await store.setContext({
          'contributor_fingerprint': status.fingerprint,
          'connection_id': stored?['connection_id'],
          'writer_epoch': stored?['writer_epoch'],
          'dataset_key': stored?['dataset_key'],
          'consent_grant_id': status.consentGrantId,
          'policy_version': status.consentPolicyVersion,
          'consent_text_sha256': status.grantConsentTextSha256,
          'source_app': 'safetyreport-mobile',
          'source_mode': isStandalone ? 'standalone' : 'client',
        }, executor: tx);
        await onContextWritten?.call(tx);
      });
      if (reconfirmed != null) return 0;
      step = 'activation_context_read';
      final active = await store.activeContext();
      if (active != null) {
        step = 'activation_reconnect_read';
        await recoverReconnectedOutbox(
          store,
          projectNamespace:
              _projectNamespaceOverride?.call() ??
              projectNamespace(_config.supabaseUrl),
          current: () => _assertCurrent(generation, mode),
          onReplay: () => step = 'activation_reconnect_replay',
        );
        _assertCurrent(generation, mode);
        step = 'activation_verified_outbox';
        final account = await _auth.sessionFingerprint();
        _assertCurrent(generation, mode);
        // This path is reached only after gate/consent and local owner checks.
        // Registration/rebind alone is insufficient: require status to confirm
        // this exact active connection is already bound to the current session.
        if (account != null &&
            status.fingerprint == account &&
            status.officialDatasetKey == active['dataset_key'] &&
            status.officialDatasetKey != null &&
            status.confirmsActiveWriter(
              connectionId: active['connection_id'], dataset: active['dataset_key'],
              writerEpoch: active['writer_epoch'], ownerFingerprint: account,
              consentGrant: active['consent_grant_id'],
              policyVersion: active['policy_version'],
              policyHash: active['consent_text_sha256'],
            )) {
          final local = await store.localDatasetId();
          _assertCurrent(generation, mode);
          recovered = await recoverVerifiedOutbox(
            store,
            projectNamespace:
                _projectNamespaceOverride?.call() ??
                projectNamespace(_config.supabaseUrl),
            verifiedContext: {...active, 'local_dataset_id': local},
            current: () => _assertCurrent(generation, mode),
          );
          _assertCurrent(generation, mode);
        }
        await _clearConfirmedWriterSuperseded(generation, mode);
        _assertCurrent(generation, mode);
      }
      // D206: 동의 따라잡기 시작은 공유 설정·복구 확인·마이그레이션·예약 재개가
      // 맡는다. 게이트 확인은 시작 지점이 아니다 — 여기서 시작하면 같은 grant의
      // 전체 동기화가 두 번 돈다. 서버에 새 grant이 보여도(needsCatchup) 이
      // 경로에서는 job을 만들지 않고, 재동의·복구는 각자의 진입에서 시작한다.
    } on _GateScopeChanged {
      rethrow;
    } catch (error) {
      if (reconfirmed != null) rethrow;
      RuntimeDiagnostics.localDb(step, error);
      _assertCurrent(generation, mode);
      if (confirmedActive) {
        _writerConnectionFailure = const _WriterConnectionFailure(
          'activation_failed',
          transient: true,
        );
        await _deactivate('writer:activation_failed');
        _assertCurrent(generation, mode);
        await _clearConfirmedWriterSuperseded(generation, mode);
      } else if (await store.meta(reconnectOutboxKey) != null) {
        _assertCurrent(generation, mode);
        _writerConnectionFailure = const _WriterConnectionFailure(
          'reconnect_failed',
          transient: true,
        );
        _setWriterSuperseded(true);
        await _deactivate('writer:reconnect_failed');
      } else {
        await _deactivate('activation_failed');
      }
    }
    return recovered;
  }

  /// null = 연결 정상. 실패는 코드와 일시 오류 여부를 함께 돌려주고 context는 끈다.
  /// PC `community_gate._ensure_writer` 와 같은 규칙: 같은 사용자·같은 공식 계정의 저장 연결이 status 에서 active 면
  /// (현재 세션에 묶이지 않았을 때만) rebind, superseded·suspended 면 멈춤(사용자가 전환 선택), 없거나 폐기면 새로 등록.
  Future<_WriterConnectionFailure?> _ensureWriterConnection(
    CommunityAccountStatus status,
    String token,
    Map<String, Object?>? stored,
    int generation,
    String mode, {
    required String? retryWriterScope,
    bool startSharing = false,
    ReconfirmationStatus? reconfirmed,
    bool refreshManifest = true,
  }) async {
    final currentStore = _storeSlot;
    final previousConflict = _writerConflict;
    final previousScope = _checkedWriterScope;
    _writerConflict = null;
    _checkedWriterScope = null;
    _writerConnectionFailure = null;
    _manifestError = null;
    final officialId = await _officialAccountId?.call();
    _assertCurrent(generation, mode);
    if (officialId == null || officialId.trim().isEmpty) {
      return const _WriterConnectionFailure('official_account_required');
    }
    final datasetKey = datasetKeyForOfficialId(officialId);
    final fingerprint = status.fingerprint ?? await _auth.sessionFingerprint();
    _assertCurrent(generation, mode);
    if (fingerprint == null || fingerprint.isEmpty) {
      return const _WriterConnectionFailure('verification_required');
    }
    final scope = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              _projectNamespaceOverride?.call() ??
                  projectNamespace(_config.supabaseUrl),
              fingerprint,
              datasetKey,
              status.consentGrantId,
            ]),
          ),
        )
        .toString();
    _checkedWriterScope = scope;
    if (reconfirmed != null) {
      // A recovery response is scoped to this existing writer. No registration,
      // claim, or rebind fallback is reachable when it stops matching.
      return stored?['connection_id'] == reconfirmed.connection &&
          stored?['dataset_key'] == datasetKey &&
          stored?['writer_epoch'] == status.connection?['writer_epoch'] &&
          status.fingerprint == await _auth.sessionFingerprint()
          ? null
          : const _WriterConnectionFailure('writer_conflict');
    }
    final retry = startSharing || scope == retryWriterScope;
    final block = await _isWriterRegistrationBlocked(scope);
    _assertCurrent(generation, mode);
    // status 는 저장 연결 id 로 요청했고, 그 연결이 이 사용자 것일 때만 connection 을 채운다(계약).
    final conn = (stored != null && stored['dataset_key'] == datasetKey)
        ? status.connection
        : null;
    int? lastAccepted;
    try {
      if (conn != null && conn['status'] == 'active') {
        lastAccepted = (conn['last_accepted_revision'] as num?)?.toInt();
        if (conn['bound_to_current_session'] != true) {
          final storedConnectionId = (stored!['connection_id'] ?? '') as String;
          final storedEpoch = stored['writer_epoch'];
          final rebound = await _client().rebindConnection(
            accessToken: token,
            connectionId: storedConnectionId,
            connectionSecret: (stored['connection_secret'] ?? '') as String,
          );
          _assertCurrent(generation, mode);
          // 재로그인 rebind 는 같은 연결·같은 epoch 를 돌려줘야 한다
          // (contracts/community-ingest-v2/account-api.md: 같은 사용자 재로그인은
          // epoch 유지). 서버가 연결이나 epoch 를 바꿔 돌려주면 저장 연결을
          // 조용히 덮지 않고 거절한다 — 다른 writer 의 연결을 이 기기에
          // 덮어쓰거나, 대기 이벤트를 다른 epoch 로 보내지 않는다.
          if (rebound.connectionId != storedConnectionId ||
              (storedEpoch is int && rebound.writerEpoch != storedEpoch)) {
            return const _WriterConnectionFailure('writer_conflict');
          }
          lastAccepted = rebound.lastAcceptedRevision ?? lastAccepted;
          await _writeStoredConnection(
            connectionId: rebound.connectionId,
            connectionSecret: (stored['connection_secret'] ?? '') as String,
            datasetKey: datasetKey,
            writerEpoch: rebound.writerEpoch,
            generation: generation,
            mode: mode,
          );
        }
      } else if (conn != null &&
          (conn['status'] == 'suspended' ||
              (conn['status'] == 'superseded' &&
                  (!retry || _takingOver)))) {
        _setWriterSuperseded(conn['status'] == 'superseded');
        return _WriterConnectionFailure('connection_${conn['status']}');
      } else {
        if (_takingOver) {
          _writerConflict = previousConflict;
          return const _WriterConnectionFailure('writer_conflict');
        }
        // Status only describes the supplied local connection. A null or
        // revoked local connection does not show whether another writer left.
        if (!retry && block) {
          _writerConflict =
              (scope == previousScope ? previousConflict : null) ??
              const WriterConflict(
                deviceLabel: '',
                platform: '',
                sourceApp: '',
                createdAt: '',
              );
          const failure = _WriterConnectionFailure('writer_conflict');
          _writerConnectionFailure = failure;
          if (_blockedWriterScope == scope) {
            await _rememberWriterRegistrationBlock(scope, generation, mode);
          }
          return failure;
        }
        // 저장 연결 없음·다른 공식 계정·다른 사용자(status 가 null 로 숨김)·폐기됨 → 새 등록.
        // Only explicit confirmation can replace another active writer.
        final reconnecting = conn?['status'] == 'superseded';
        if (reconnecting) {
          _setWriterSuperseded(true);
          if (!await _prepareWriterReconnect(
            stored!,
            status.consentGrantId,
            generation,
            mode,
          )) {
            return const _WriterConnectionFailure(
              'reconnect_preparation_failed',
            );
          }
        }
        final registered = await _registerFresh(
          token,
          datasetKey,
          generation: generation,
          mode: mode,
        );
        if (registered == null) {
          const failure = _WriterConnectionFailure('writer_conflict');
          _writerConnectionFailure = failure;
          await _rememberWriterRegistrationBlock(scope, generation, mode);
          return failure;
        }
        if (reconnecting ||
            (!startSharing &&
                currentStore != null &&
                await currentStore.meta(firstShareConfirmationKey) != null)) {
          _resumeWriterGeneration = generation;
        }
      }
    } on CommunityAccountError catch (e) {
      _assertCurrent(generation, mode);
      if (e.code == 'writer_superseded' || e.code == 'connection_superseded') {
        _setWriterSuperseded(true);
      }
      _notice = e.message;
      return _WriterConnectionFailure(e.code, transient: e.transient);
    }
    _assertCurrent(generation, mode);
    if (block) {
      await _clearWriterRegistrationBlock(generation, mode);
      _assertCurrent(generation, mode);
      if (!_takingOver) _resumeWriterGeneration = generation;
    }
    if (lastAccepted != null && lastAccepted > 0) {
      try {
        await currentStore?.raiseRevisionFloor(lastAccepted);
      } catch (_) {}
    }
    _assertCurrent(generation, mode);
    if (!refreshManifest) return null;
    // 업로드 일시 중지(서버 점검) 중에는 manifest 도 503 이다 — 묻지 않고, 오류 안내도 띄우지 않는다.
    final paused = currentStore != null && await UploadPause.isPaused(currentStore);
    final manifestOk =
        paused || await CommunityUploadHooks.refreshServerCompletedNow();
    _assertCurrent(generation, mode);
    if (!manifestOk) {
      // 수집 시작 전 scope 검사(SyncEngine.ensureManifestFresh)가 다시 시도하고, 실패하면 수집하지 않는다.
      _manifestError = '서버에 공유된 목록을 불러오지 못했어요. 다시 시도해 주세요.';
    }
    return null;
  }

  /// A user can check again without taking the connection from another phone.
  Future<void> retryWriterRegistration() async {
    final generation = _authGen;
    final scope = _checkedWriterScope;
    if (scope == null || _writerConflict == null || _takingOver) return;
    await _inFlight;
    if (await hasPendingTakeover() ||
        _disposed ||
        generation != _authGen ||
        _checkedWriterScope != scope ||
        _writerConflict == null ||
        _takingOver) {
      return;
    }
    await _startRefresh(retryWriterScope: scope);
  }

  Future<bool> _isWriterRegistrationBlocked(String scope) async =>
      _blockedWriterScope == scope ||
      await _secureStorage.read(
            key: CommunityReset.writerRegistrationBlockKey,
          ) ==
          scope;

  Future<void> _clearWriterRegistrationBlock(int generation, String mode) =>
      _connectionOperation(() async {
        if (_disposed || generation != _authGen || mode != appMode) return;
        _blockedWriterScope = null;
        await _secureStorage.delete(
          key: CommunityReset.writerRegistrationBlockKey,
        );
      });

  Future<void> _rememberWriterRegistrationBlock(
    String scope,
    int generation,
    String mode,
  ) => _connectionOperation(() async {
    void assertCurrentScope() {
      _assertCurrent(generation, mode);
      if (scope != _checkedWriterScope) throw _GateScopeChanged();
    }

    const key = CommunityReset.writerRegistrationBlockKey;
    assertCurrentScope();
    final previousScope = _blockedWriterScope;
    _blockedWriterScope = scope;

    var written = false;
    try {
      final persisted = await _secureStorage.read(key: key);
      assertCurrentScope();
      if (persisted == scope) return;
      await _secureStorage.write(key: key, value: scope);
      written = true;
      assertCurrentScope();
    } on _GateScopeChanged {
      if (_blockedWriterScope == scope) _blockedWriterScope = previousScope;
      if (written) await _secureStorage.delete(key: key);
      rethrow;
    }
  });

  /// Sharing requires a writer context in Standalone. Account consent still
  /// serves the existing sign-in and read-only surfaces.
  Future<GateState> uploadFreshness(Duration maxAge, bool refresh) =>
      _requireFreshSharing(maxAge: maxAge, allowRefresh: refresh, bypassCache: true);

  Future<GateState> requireFreshSharing() => _requireFreshSharing();

  Future<GateState> _requireFreshSharing({
    Duration maxAge = communityGateFreshMaxAge,
    bool allowRefresh = true,
    bool bypassCache = false,
  }) async {
    if (isWriter && _writerConflict != null) {
      return const GateState(state: 'writer_conflict', canEnter: false);
    }
    return sharingVerdict(await (allowRefresh && !bypassCache
        ? requireFresh(maxAge: maxAge)
        : _requireFresh(maxAge: maxAge, allowRefresh: allowRefresh,
            bypassCache: bypassCache)));

  }

  Future<GateState> sharingVerdict(GateState verdict) async {
    if (!verdict.canEnter || !isWriter) return verdict;
    final blocked = _writerSuperseded
        ? 'writer_superseded'
        : _writerConnectionFailure?.code;
    if (blocked != null) return GateState(state: blocked, canEnter: false);
    final generation = _authGen;
    final ctx = await _storeSlot?.activeContext();
    if (ctx == null ||
        _disposed ||
        generation != _authGen ||
        !canEnter ||
        _writerSuperseded ||
        _writerConnectionFailure != null) {
      return const GateState(state: 'verification_required', canEnter: false);
    }
    return verdict;
  }

  FutureOr<GateState>? _displaySharing;
  int _displaySharingRevision = 0;

  /// Local projection for settings and the map. UI reads never trigger a
  /// server refresh. The same projection is shared until this gate changes.
  FutureOr<GateState> get deviceSharingVerdict =>
      _displaySharing ??= _readDeviceSharing(_displaySharingRevision);

  FutureOr<GateState> _readDeviceSharing(int revision) {
    const checking = GateState(state: 'verification_required', canEnter: false);
    if (_sharingStartup == SharingStartupPhase.unavailable) {
      return const GateState(state: 'sharing_startup_unavailable', canEnter: false);
    }
    if (_sharingStartup != null && _sharingStartup != SharingStartupPhase.ready) return checking;
    if (isWriter && _auth.startupRecoveryNeedsLogin) {
      return const GateState(state: 'kakao_reauth_required', canEnter: false);
    }
    if (writerSuperseded || writerConflict != null) {
      return GateState(
        state: writerSuperseded ? 'writer_superseded' : 'writer_conflict',
        canEnter: false,
      );
    }
    if (_sharingStartup == SharingStartupPhase.ready &&
        isWriter &&
        _awaitingSavedSession &&
        _auth.fixedPreparationFailure != null) {
      return const GateState(state: sharingRepairRequiredState, canEnter: false);
    }
    final snapshot = state;
    if (!snapshot.canEnter) return snapshot;
    if (_awaitingSavedSession || _invalidated) return checking;
    return () async {
      final store = _storeSlot;
      if (store != null && await hasPendingStatusVerification(store.db)) {
        return checking;
      }
      final verdict = await sharingVerdict(snapshot);
      return revision == _displaySharingRevision && !_disposed ? verdict : checking;
    }();
  }

  /// 새 연결 등록. `writer_conflict` 면 [_writerConflict] 를 세우고 null 반환.
  Future<CommunityConnectionResult?> _registerFresh(
    String token,
    String datasetKey, {
    int? generation,
    String? mode,
  }) async {
    generation ??= _authGen;
    mode ??= appMode;
    try {
      final secret = _newConnectionSecret();
      final deviceLabel =
          _deviceLabelOverride?.call() ?? await CommunityDeviceLabel.read();
      _assertCurrent(generation, mode);
      final result = await _client().registerConnection(
        accessToken: token,
        sourceMode: isStandalone ? 'standalone' : 'client',
        platform: _platformNameOverride?.call() ?? defaultTargetPlatform.name,
        deviceLabel: deviceLabel,
        datasetKey: datasetKey,
        connectionSecret: secret,
      );
      _assertCurrent(generation, mode);
      await _writeStoredConnection(
        connectionId: result.connectionId,
        connectionSecret: secret,
        datasetKey: datasetKey,
        writerEpoch: result.writerEpoch,
        generation: generation,
        mode: mode,
      );
      // 설정 단계 보고(4-2): 연결 등록 — 이 뒤로는 진행 보고(4-1)가 이어받는다.
      unawaited(
        SetupProgressReporter.report(
          stage: 'connection_registered',
          mode: setupMode,
        ),
      );
      return result;
    } on CommunityAccountError catch (e) {
      _assertCurrent(generation, mode);
      if (e.httpStatus == 409 && e.code == 'writer_conflict') {
        _writerConflict = WriterConflict._fromServer(
          e.extra['active_writer'] as Map?,
          e.activeWriterTargetToken,
        );
        return null;
      }
      rethrow;
    }
  }

  Future<bool> _prepareWriterReconnect(
    Map<String, Object?> stored,
    String? grant,
    int generation,
    String mode,
  ) async {
    final currentStore = _storeSlot;
    try {
      final store = currentStore;
      if (store == null) {
        throw const ReconnectPreparationFailure('store_missing');
      }
      await prepareReconnectOutbox(
        store,
        fingerprint: await _auth.sessionFingerprint(),
        consentGrantId: grant,
        stored: stored,
        current: () => _assertCurrent(generation, mode),
      );
      _assertCurrent(generation, mode);
      _reconnectPreparationError = null;
      return true;
    } on _GateScopeChanged {
      rethrow;
    } catch (error) {
      _assertCurrent(generation, mode);
      _reportReconnectPreparationFailure(
        error is ReconnectPreparationFailure
            ? error.code
            : 'local_write_failed',
      );
      return false;
    }
  }

  void _reportReconnectPreparationFailure(String code) {
    _reconnectPreparationError = code;
    debugPrint('SR_RECONNECT prepare_failed ($code)');
    _notifyIfChanged();
  }

  void _resumeWriterAfterCheck(int generation, String mode) {
    final checked = _inFlight;
    unawaited(() async {
      try {
        await checked;
      } catch (_) {
        return;
      }
      if (_disposed ||
          generation != _authGen ||
          mode != appMode ||
          !canEnter ||
          _writerSuperseded ||
          _writerConnectionFailure != null) {
        return;
      }
      await CommunityUploadHooks.registerBackgroundJobsNow();
      if (_disposed || generation != _authGen || mode != appMode) return;
      CommunityUploadHooks.wakeUploadNow('recovery');
    }());
  }

  /// Apply `client_requirement` from a verified 200 status response outside
  /// `_refresh`. Preserves an already-inactive D422 superseded context so an
  /// app update keeps `readRetainedWriterReconnect` intact.
  Future<bool> _applyUpdateRequirementFromStatus(
    CommunityAccountStatus status,
    int generation,
    String mode,
  ) async {
    await UpdateRequirement.applyStatus(status.raw);
    _assertCurrent(generation, mode);
    if (!UpdateRequirement.isLocked) return false;
    _localAllowed = false;
    _apply(const GateState(state: 'update_required', canEnter: false));
    final currentStore = _storeSlot;
    if (currentStore != null &&
        await currentStore.activeContext() != null &&
        !await _reconfirmationPending(currentStore)) {
      await _deactivate('update_required');
    }
    return true;
  }

  /// Resolve the target before asking the user to confirm. A saved conflict
  /// with no token (for example after startup) cannot authorize a new switch.
  Future<WriterConflict?> prepareTakeoverTarget() async {
    final generation = _authGen;
    final mode = appMode;
    try {
      await _inFlight;
      _assertCurrent(generation, mode);
      if (_reconfirmationHoldsWriterActions) return null;
      var conflict = writerConflict;
      CommunityAccountStatus? confirmationStatus;
      if (conflict?.targetToken == null || _lastStatus == null) {
        final token = await _auth.getAccessToken();
        final stored = await _readStoredConnection();
        _assertCurrent(generation, mode);
        if (token == null) return null;
        final status = confirmationStatus = await _client().status(
          accessToken: token,
          connectionId: stored?['connection_id'] as String?,
          bypassCache: true,
        );
        _assertCurrent(generation, mode);
        if (await _applyUpdateRequirementFromStatus(status, generation, mode)) {
          return null;
        }
        if (!hasCurrentConsent(status.raw)) {
          _notice = serverErrorMessage(
            status.consentState == 'revoked'
                ? 'consent_revoked'
                : status.consentState == 'outdated' ||
                      (status.consentState == 'active' &&
                          status.consentPolicyVersion !=
                              status.requiredPolicyVersion)
                ? 'consent_outdated'
                : 'consent_required',
          );
          return null;
        }
        if (status.activeWriterTargetToken == null &&
            !await hasPendingTakeover()) {
          _assertCurrent(generation, mode);
          if (_writerSuperseded && _writerConflict == null) {
            _writerConflict = WriterConflict._fromServer(null, null);
          }
          _notice = _takeoverChangedMessage;
          return null;
        }
        _assertCurrent(generation, mode);
        conflict = _writerConflict = WriterConflict._fromServer(
          status.activeWriter,
          status.activeWriterTargetToken,
        );
      }
      final scope = await _takeoverConfirmationScope();
      _assertCurrent(generation, mode);
      if (_writerConflict?.targetToken != conflict!.targetToken ||
          _reconfirmationHoldsWriterActions) {
        return null;
      }
      return WriterConflict._confirmed(conflict, scope, confirmationStatus);
    } on CommunityAccountError catch (error) {
      if (_takeoverScopeCurrent(generation, mode)) _notice = error.message;
      return null;
    } on _GateScopeChanged {
      return null;
    } finally {
      _notifyIfChanged();
    }
  }

  Future<Object?> _takeoverConfirmationScope() async {
    final store = _storeSlot;
    if (store == null) return null;
    final statusScope = _takeoverStatusScope(_lastStatus);
    return (
      store: store,
      generation: _authGen,
      mode: appMode,
      owner: await _auth.workLogIdentity(),
      official: await _officialAccountId?.call(),
      database: await store.meta('db_incarnation'),
      local: await store.localDatasetId(),
      revocation: await readStoredRevocationRevision(store.db),
      status: statusScope,
    );
  }

  Future<bool> hasPendingTakeover() async {
    final identity = await _auth.workLogIdentity();
    final officialId = await _officialAccountId?.call();
    if (identity == null || officialId == null || officialId.trim().isEmpty) {
      return false;
    }
    return await _readTakeover(
          identity.owner,
          datasetKeyForOfficialId(officialId),
        ) !=
        null;
  }

  Future<Map<String, Object?>?> _readTakeover(
    String owner,
    String dataset,
  ) async {
    final raw = await _secureStorage.read(
      key: '$_takeoverPendingPrefix:$owner',
    );
    if (raw == null) return null;
    final value = jsonDecode(raw) as Map<String, Object?>;
    return value['owner'] == owner && value['dataset_key'] == dataset
        ? value
        : null;
  }

  bool _takeoverScopeCurrent(int generation, String mode) =>
      !_disposed && generation == _authGen && mode == appMode;

  Future<bool> requestTakeover({WriterConflict? expected}) async {
    if (expected == null) {
      final store = _storeSlot;
      if (store == null) return false;
      final admission = await SharingWorkAdmission.read(
        store,
        foreground: true,
        startSameAccountSharing: true,
      );
      if (admission == null ||
          (admission.closesAccountChangeHold &&
              admission.retainedWriter == null)) {
        return false;
      }
      expected = await prepareTakeoverTarget();
      if (expected == null) return false;
    }
    return await requestTakeoverOutcome(expected: expected) ==
        TakeoverOutcome.succeeded;
  }

  /// [onBeforeSend] records local sharing intent. A resumed attempt supplies
  /// the ID recorded on the initial send, so only that intent can be removed.
  Future<TakeoverOutcome> requestTakeoverOutcome({
    required WriterConflict expected,
    Future<bool> Function()? confirmationCurrent,
    Future<String?> Function(String? confirmationId)? onBeforeSend,
  }) async {
    if (_takingOver) return TakeoverOutcome.scopeChanged;
    _takingOver = true;
    notifyListeners();
    final generation = _authGen;
    final mode = appMode;
    try {
      final outcome = await _requestTakeover(
        expected,
        generation,
        mode,
        confirmationCurrent,
        onBeforeSend,
      );
      if (outcome == TakeoverOutcome.scopeChanged &&
          _takeoverScopeCurrent(generation, mode)) {
        _notice = _takeoverChangedMessage;
      }
      return outcome;
    } on _GateScopeChanged {
      if (_takeoverScopeCurrent(generation, mode)) {
        _notice = _takeoverChangedMessage;
      }
      return TakeoverOutcome.scopeChanged;
    } on CommunityAccountError catch (error) {
      if (_takeoverScopeCurrent(generation, mode)) _notice = error.message;
      return TakeoverOutcome.rejectedBeforeCommit;
    } catch (_) {
      if (_takeoverScopeCurrent(generation, mode)) {
        _notice = '이 휴대폰에서 공유를 옮길 준비를 마치지 못했어요. 다시 시도해 주세요.';
      }
      return TakeoverOutcome.rejectedBeforeCommit;
    } finally {
      _registeredRetainedWriter = null;
      _registeredRetainedWriterGrant = null;
      _takingOver = false;
      _notifyIfChanged();
    }
  }

  Future<TakeoverOutcome> _requestTakeover(
    WriterConflict expected,
    int generation,
    String mode,
    Future<bool> Function()? confirmationCurrent,
    Future<String?> Function(String?)? onBeforeSend,
  ) async {
    await _inFlight;
    _assertCurrent(generation, mode);
    final store = _storeSlot;
    if (store == null) return TakeoverOutcome.scopeChanged;
    final sameAccount = await SharingWorkAdmission.read(
      store,
      foreground: true,
      startSameAccountSharing: true,
    );
    if (sameAccount == null) return TakeoverOutcome.scopeChanged;
    final token = await _auth.getAccessToken();
    final identity = await _auth.workLogIdentity();
    final fingerprint = await _auth.sessionFingerprint();
    final officialId = await _officialAccountId?.call();
    final observedScope = _takeoverStatusScope(_lastStatus);
    // A retained writer is held before the normal gate reads status. The
    // explicit target lookup supplies its fresh scope without opening the gate.
    final status = _lastStatus ?? expected._confirmationStatus;
    _assertCurrent(generation, mode);
    if (token == null ||
        identity == null ||
        officialId == null ||
        officialId.trim().isEmpty ||
        status == null ||
        !hasCurrentConsent(status.raw)) {
      return TakeoverOutcome.scopeChanged;
    }
    final dataset = datasetKeyForOfficialId(officialId);
    final reclaiming = sameAccount.retainedWriter;
    final recovering = sameAccount.closesAccountChangeHold;
    if ((reclaiming != null &&
            (reclaiming.dataset != dataset ||
                reclaiming.fingerprint != fingerprint ||
                status.fingerprint != fingerprint)) ||
        ((recovering || reclaiming != null) &&
            status.officialDatasetKey != dataset) ||
        (expected._confirmationScope != null &&
            await _takeoverConfirmationScope() !=
                expected._confirmationScope)) {
      return TakeoverOutcome.scopeChanged;
    }
    final target = expected.targetToken;
    final stored = await _readStoredConnection();
    final consentGrant = status.consentGrantId;
    if (fingerprint == null ||
        consentGrant == null ||
        consentGrant.trim().isEmpty) {
      if (stored != null) {
        _assertCurrent(generation, mode);
        _reportReconnectPreparationFailure(
          fingerprint == null ? 'fingerprint_missing' : 'consent_missing',
        );
      }
      return TakeoverOutcome.rejectedBeforeCommit;
    }
    if (reclaiming != null &&
        (stored?['dataset_key'] != reclaiming.dataset ||
            await ConsentHistory(store).uploadBlocked(
              fingerprint,
              consentGrant,
            ))) {
      return TakeoverOutcome.scopeChanged;
    }
    final localDataset = await store.localDatasetId();
    final incarnation = await store.meta('db_incarnation');
    final revocation = await readStoredRevocationRevision(store.db);

    bool snapshotCurrent() =>
        _takeoverScopeCurrent(generation, mode) &&
        identical(_storeSlot, store) &&
        !_reconfirmationHoldsWriterActions &&
        _writerConflict?.targetToken == target &&
        _takeoverStatusScope(_lastStatus) == observedScope;

    Future<bool> current() async =>
        snapshotCurrent() &&
        await sameAccount.current(store.db) &&
        (reclaiming == null ||
            (await SharingWorkAdmission.read(
                  store,
                  foreground: true,
                  startSameAccountSharing: true,
                ))?.retainedWriter ==
                reclaiming) &&
        await store.localDatasetId() == localDataset &&
        await store.meta('db_incarnation') == incarnation &&
        await store.meta('revoke_pending') == null &&
        await readStoredRevocationRevision(store.db) == revocation &&
        await _auth.workLogIdentity() == identity &&
        await _officialAccountId?.call() == officialId &&
        (await confirmationCurrent?.call() ?? true) &&
        snapshotCurrent();

    final pendingKey = '$_takeoverPendingPrefix:${identity.owner}';
    var attempt = await _readTakeover(identity.owner, dataset);
    final resumed = attempt != null;
    if (!await current()) return TakeoverOutcome.scopeChanged;
    final api = _client();
    if (attempt == null) {
      if (target == null) {
        _notice = _takeoverChangedMessage;
        return TakeoverOutcome.scopeChanged;
      }
      final secret = _newConnectionSecret();
      final label = normalizeTakeoverDeviceLabel(
        _deviceLabelOverride?.call() ?? await CommunityDeviceLabel.read(),
      );
      final binding = <String, Object?>{
        'attempt_id': newUuidV4(),
        'expected_writer_token': target,
        'connection_secret_sha256': hashTakeoverSecret(secret),
        'source_app': takeoverSourceApp,
        'source_mode': isStandalone ? 'standalone' : 'client',
        'platform': _platformNameOverride?.call() ?? defaultTargetPlatform.name,
        'device_label': label,
      };
      final IssuedTakeoverProof proof;
      try {
        final acquire =
            _takeoverProofForTest ??
            ({
              required store,
              required owner,
              required authGeneration,
              required dataset,
              required binding,
              required current,
            }) => acquireTakeoverProof(
              store: store,
              config: _config,
              accessToken: token,
              owner: owner,
              authGeneration: authGeneration,
              dataset: dataset,
              binding: binding,
              current: current,
              client: _httpClient,
            );
        proof = await acquire(
          store: store,
          owner: identity.owner,
          authGeneration: identity.loginEpoch,
          dataset: dataset,
          binding: binding,
          current: current,
        );
      } catch (error) {
        if (!await current() ||
            (error is AttestationExchangeFailure &&
                error.code == 'context_mismatch')) {
          return TakeoverOutcome.scopeChanged;
        }
        if (error is AttestationExchangeFailure &&
            error.code == 'writer_conflict') {
          _writerConflict = WriterConflict._fromServer(null, null);
          await prepareTakeoverTarget();
          _notice = _takeoverChangedMessage;
        } else {
          _notice = takeoverAttestationMessage(takeoverAttestationIssue(error));
        }
        return TakeoverOutcome.rejectedBeforeCommit;
      }
      if (!await current()) return TakeoverOutcome.scopeChanged;
      // Detect a server-side scope change during Play Integrity before touching
      // the local intent. The registration transaction still checks the target.
      final beforeSend = await api.status(
        accessToken: token,
        bypassCache: true,
      );
      if (await _applyUpdateRequirementFromStatus(
        beforeSend,
        generation,
        mode,
      )) {
        return TakeoverOutcome.rejectedBeforeCommit;
      }
      if (!await current()) return TakeoverOutcome.scopeChanged;
      final changedWriter = beforeSend.activeWriterTargetToken != target;
      if (changedWriter ||
          beforeSend.fingerprint != fingerprint ||
          beforeSend.officialDatasetKey != dataset ||
          beforeSend.consentGrantId != consentGrant ||
          _takeoverConsentEpoch(beforeSend) != _takeoverConsentEpoch(status) ||
          beforeSend.requiredPolicyVersion != status.requiredPolicyVersion ||
          beforeSend.consentTextSha256 != status.consentTextSha256 ||
          !hasCurrentConsent(beforeSend.raw)) {
        if (changedWriter) {
          _writerConflict = WriterConflict._fromServer(
            beforeSend.activeWriter,
            beforeSend.activeWriterTargetToken,
          );
        }
        _notice = _takeoverChangedMessage;
        return TakeoverOutcome.scopeChanged;
      }
      attempt = {
        ...binding,
        'owner': identity.owner,
        'dataset_key': dataset,
        'connection_secret': secret,
        'proof_id': proof.proofId,
        'proof_expires_at': proof.expiresAt.toIso8601String(),
        'created_at': DateTime.now().toUtc().toIso8601String(),
      }..remove('connection_secret_sha256');
      await _secureStorage.write(key: pendingKey, value: jsonEncode(attempt));
    }
    final request = attempt;
    var submitted = false;
    var sendingAllowed = true;
    Future<TakeoverOutcome> interrupted(TakeoverOutcome beforeSend) async {
      if (submitted || resumed) {
        if (_takeoverScopeCurrent(generation, mode)) {
          _writerConflict ??= expected;
          _notice = takeoverCheckingMessage;
        }
        return TakeoverOutcome.ambiguousAfterSend;
      }
      await _secureStorage.delete(key: pendingKey);
      if (_takeoverScopeCurrent(generation, mode) &&
          beforeSend == TakeoverOutcome.scopeChanged) {
        _notice = _takeoverChangedMessage;
      }
      return beforeSend;
    }

    try {
      if (!await current()) {
        return await interrupted(TakeoverOutcome.scopeChanged);
      }
      if (onBeforeSend != null) {
        final prior = request['confirmation_id'] as String?;
        final id = await onBeforeSend(prior);
        if (id != null && id != prior) {
          request['confirmation_id'] = id;
          await _secureStorage.write(
            key: pendingKey,
            value: jsonEncode(request),
          );
        }
      }
      if (!await current()) {
        return await interrupted(TakeoverOutcome.scopeChanged);
      }
      if (stored != null &&
          !await _prepareWriterReconnect(
            stored,
            consentGrant,
            generation,
            mode,
          )) {
        _notice = reconnectPreparationMessage;
        return await interrupted(TakeoverOutcome.rejectedBeforeCommit);
      }
      if (!await current()) {
        return await interrupted(TakeoverOutcome.scopeChanged);
      }
      final CommunityConnectionResult receipt;
      try {
        receipt = await api.registerConnection(
          accessToken: token,
          sourceMode: request['source_mode'] as String,
          platform: request['platform'] as String,
          deviceLabel: request['device_label'] as String,
          datasetKey: dataset,
          connectionSecret: request['connection_secret'] as String,
          takeover: true,
          proofId: request['proof_id'] as String,
          attemptId: request['attempt_id'] as String,
          expectedWriterToken: request['expected_writer_token'] as String,
          current: () async =>
              sendingAllowed && await current() && sendingAllowed,
          onSubmitted: () => submitted = true,
        );
      } on CommunityAccountError catch (error) {
        sendingAllowed = false;
        if (!_definiteTakeoverRejection(error)) {
          return await interrupted(
            await current()
                ? TakeoverOutcome.rejectedBeforeCommit
                : TakeoverOutcome.scopeChanged,
          );
        }
        await _secureStorage.delete(key: pendingKey);
        if (!_takeoverScopeCurrent(generation, mode)) {
          return TakeoverOutcome.rejectedBeforeCommit;
        }
        _notice = switch (error.code) {
          'attestation_failed' ||
          'attestation_unavailable' => takeoverAttestationMessage(
            AttestationIssue(
              code: error.code,
              reason:
                  error.extra['reason_code'] as String? ??
                  (error.code == 'attestation_unavailable'
                      ? 'attestation_temporary'
                      : null),
            ),
          ),
          'writer_conflict' => _takeoverChangedMessage,
          _ => error.message,
        };
        if (error.code == 'writer_conflict') {
          _writerConflict = WriterConflict._fromServer(
            error.extra['active_writer'] as Map?,
            error.activeWriterTargetToken,
          );
        }
        if (error.code == 'official_account_mismatch' ||
            error.code == 'official_account_taken') {
          _apply(GateState(state: error.code, canEnter: false));
          await _deactivate(error.code);
        }
        return TakeoverOutcome.rejectedBeforeCommit;
      }
      final confirmed = await api.status(
        accessToken: token,
        connectionId: receipt.connectionId,
        liveConnectionProof: true,
      );
      if (await _applyUpdateRequirementFromStatus(
        confirmed,
        generation,
        mode,
      )) {
        return await interrupted(TakeoverOutcome.rejectedBeforeCommit);
      }
      if (!await current()) {
        return await interrupted(TakeoverOutcome.scopeChanged);
      }
      if (confirmed.writerWasSuperseded) {
        await _secureStorage.delete(key: pendingKey);
        _writerConflict = WriterConflict._fromServer(
          confirmed.activeWriter,
          confirmed.activeWriterTargetToken,
        );
        _setWriterSuperseded(true);
        _notice = serverErrorMessage('writer_superseded');
        return TakeoverOutcome.superseded;
      }
      if (!confirmed.confirmsActiveWriter(
        connectionId: receipt.connectionId,
        dataset: dataset,
        writerEpoch: receipt.writerEpoch,
        ownerFingerprint: fingerprint,
        consentGrant: consentGrant,
        policyVersion: status.requiredPolicyVersion,
        policyHash: status.consentTextSha256,
      )) {
        return await interrupted(TakeoverOutcome.rejectedBeforeCommit);
      }
      await _writeStoredConnection(
        connectionId: receipt.connectionId,
        connectionSecret: request['connection_secret'] as String,
        datasetKey: dataset,
        writerEpoch: receipt.writerEpoch,
        generation: generation,
        mode: mode,
      );
      _writerConflict = null;
      _registeredRetainedWriter = reclaiming;
      _registeredRetainedWriterGrant = reclaiming != null ? consentGrant : null;
      final refreshed = await _refreshAfterPending(
        startSharing: recovering || reclaiming != null,
      );
      _assertCurrent(generation, mode);
      if (_lastStatus?.writerWasSuperseded == true) {
        await _secureStorage.delete(key: pendingKey);
        _writerConflict = WriterConflict._fromServer(
          _lastStatus!.activeWriter,
          _lastStatus!.activeWriterTargetToken,
        );
        _notice = serverErrorMessage('writer_superseded');
        return TakeoverOutcome.superseded;
      }
      if (!refreshed ||
          _writerConnectionFailure != null ||
          _writerSuperseded ||
          !canEnter ||
          (await store.activeContext())?['connection_id'] !=
              receipt.connectionId ||
          (reclaiming != null &&
              await SharingWorkAdmission.read(store) == null)) {
        return await interrupted(TakeoverOutcome.rejectedBeforeCommit);
      }
      _assertCurrent(generation, mode);
      await _secureStorage.delete(key: pendingKey);
      await CommunityUploadHooks.registerBackgroundJobsNow();
      CommunityUploadHooks.wakeUploadNow('recovery');
      return TakeoverOutcome.succeeded;
    } catch (_) {
      if (!submitted && !resumed && _takeoverScopeCurrent(generation, mode)) {
        _notice = '이 휴대폰에서 공유를 옮길 준비를 마치지 못했어요. 다시 시도해 주세요.';
      }
      return await interrupted(TakeoverOutcome.rejectedBeforeCommit);
    } finally {
      sendingAllowed = false;
    }
  }

  Object? _takeoverStatusScope(CommunityAccountStatus? status) => status == null
      ? null
      : (
          status.fingerprint,
          status.officialDatasetKey,
          status.consentGrantId,
          _takeoverConsentEpoch(status),
          status.requiredPolicyVersion,
          status.consentTextSha256,
          status.activeWriterTargetToken,
          hasCurrentConsent(status.raw),
        );

  Object? _takeoverConsentEpoch(CommunityAccountStatus? status) {
    final account = status?.raw['account'];
    return account is Map ? account['consent_epoch'] : null;
  }

  bool _definiteTakeoverRejection(CommunityAccountError error) =>
      switch ((error.httpStatus, error.code)) {
        (
          403,
          'attestation_failed' ||
              'kakao_required' ||
              'contributor_suspended' ||
              'consent_required' ||
              'consent_revoked' ||
              'consent_outdated',
        ) ||
        (
          409,
          'writer_conflict' ||
              'official_account_mismatch' ||
              'official_account_taken',
        ) ||
        (426, 'client_upgrade_required') ||
        (503, 'attestation_unavailable') => true,
        _ => false,
      };

  /// 연결 비밀: 암호학적 난수 32바이트(base64url). 이전 구현은 시각 해시라 추측 가능했다(통합 검수에서 수정).
  String _newConnectionSecret() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  static Future<void>? _connectionWrites;
  static Future<T> _connectionOperation<T>(Future<T> Function() body) {
    final previous = _connectionWrites;
    final result = previous == null
        ? Future<T>.sync(body)
        : previous.then((_) => body());
    late final Future<void> tail;
    void idle() {
      if (identical(_connectionWrites, tail)) _connectionWrites = null;
    }

    tail = result.then<void>(
      (_) => idle(),
      onError: (Object _, StackTrace _) => idle(),
    );
    _connectionWrites = tail;
    return result;
  }

  Future<Map<String, Object?>?> _readStoredConnection() async {
    final pending = _connectionWrites;
    if (pending != null) await pending;
    try {
      final raw = await _secureStorage.read(key: connectionStorageKey);
      if (raw == null || raw.isEmpty) return null;
      final json = jsonDecode(raw);
      if (json is! Map) return null;
      return json.cast<String, Object?>();
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeStoredConnection({
    required String connectionId,
    required String connectionSecret,
    required String datasetKey,
    required int writerEpoch,
    required int generation,
    required String mode,
  }) {
    return _connectionOperation(() async {
      _assertCurrent(generation, mode);
      final ns =
          _projectNamespaceOverride?.call() ??
          projectNamespace(_config.supabaseUrl);
      await _secureStorage.write(
        key: connectionStorageKey,
        value: jsonEncode({
          'v': 1,
          'connection_id': connectionId,
          'connection_secret': connectionSecret,
          'dataset_key': datasetKey,
          'project_namespace': ns,
          'writer_epoch': writerEpoch,
        }),
      );
      if (_disposed || generation != _authGen || mode != appMode) {
        await _secureStorage.delete(key: connectionStorageKey);
        throw _GateScopeChanged();
      }
    });
  }

  Future<void> _clearStoredConnection(int generation, String mode) {
    return _connectionOperation(() async {
      _assertCurrent(generation, mode);
      await _secureStorage.delete(key: connectionStorageKey);
    });
  }

  /// 공유 자료 삭제 성공 뒤: T6 대기 행 차단 + 저장 연결 폐기 + 다음 통과 때 재등록.
  /// 로컬 정리가 끝나 남은 삭제 표시가 없으면 true. 아니면 notice 를 남기고 false(업로드는 표시로 계속 막힘).
  Future<bool> handleContributionsDeleted() async {
    final generation = _authGen;
    final mode = appMode;
    // 적용은 이미 한 번 시도됐을 수 있다(requestDeletion) — 표시가 없으면 아무 일도 하지 않으므로 다시 불러도 안전하다.
    final ok = await CommunityUploadHooks.contributionsDeletedNow();
    if (!ok) {
      // 서버에서는 지웠고 이 폰 정리만 남았다: 원래 글 + 지도 탭 버튼을 가리킨다(D309).
      _notice = deletionCleanupNoticeText;
    }
    if (_disposed || generation != _authGen || mode != appMode) return false;
    await _clearStoredConnection(generation, mode);
    invalidate('contributions_deleted');
    return ok;
  }

  /// 시험용: 진행 중인 확인이 끝날 때까지 기다린다(dispose 뒤 DB 를 닫기 전에 부른다).
  @visibleForTesting
  Future<void> idleForTest() async {
    while (true) {
      final pending = _inFlight;
      if (pending == null) return;
      try {
        await pending;
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _disposed = true;
    stopPolling();
    _auth.state.removeListener(_onAuthChanged);
    CloudAvailability.shared?.removeListener(_cloudChanged);
    ClientServerConsent.changed.removeListener(_clientRefused);
    AccessEvidence.changed.removeListener(_accessChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}

/// [CommunityGate.attachStore]의 결과.
enum GateStoreAttach {
  /// 저장소 없이 만들어진 게이트에 붙였다.
  attached,

  /// 같은 저장소가 이미 붙어 있다(중간에 멈춘 회복을 이어 간다).
  sameStore,

  /// 다른 저장소가 붙어 있어 바꾸지 않았다.
  otherStore,
}
