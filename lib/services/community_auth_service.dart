import '../community/diagnostics/runtime_diagnostics.dart';
import 'app_platform_capabilities.dart';
import '../community/gate/status_read_cache.dart';
import '../community/gate/community_account_client.dart';
import '../community/gate/account_change_contract.dart';
import 'app_storage_scope.dart';
import '../community/auth/auth_commit_fence.dart';
import '../community/auth/auth_control_sharing.dart';
import '../community/auth/official_account_change_completion.dart';
import '../community/auth/same_account_resolution.dart';
import '../community/auth/shared_scope_types.dart';
import 'sync_operation_admission.dart';
import '../community/reconfirmation/reconfirmation_execution.dart';
import '../community/reconfirmation/post_bind_reapproval.dart';
import '../community/v3/normal_observation.dart' show normalContributor;
import '../community/reconfirmation/reconfirmation_record.dart';
import '../community/cloud_availability.dart';
import '../community/ownership/egress_http.dart';
import '../community/ownership/send_coordinator.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show
        ValueNotifier,
        visibleForTesting,
        defaultTargetPlatform,
        TargetPlatform;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../community/auth/auth_control_adapters.dart'
    show ControlRecoveryInstallationWait;
import '../community/auth/recovery/control_recovery_source.dart'
    show
        ControlRecoveryRefused,
        ControlRecoveryWaiting,
        ControlRecoveryWaitKind;
import '../community/community_store.dart';
import '../community/gate/gate_state.dart' show datasetKeyForOfficialId;
import '../community/campaign/control/control_recovery_types.dart';
import '../community/campaign/control/legacy_adoption_intake.dart';
import '../community/campaign/control/legacy_owner_scope.dart';
import '../community/creation_identity_reader.dart';
import '../community/sharing_recovery_texts.dart';
import '../community/sharing_restart_service.dart';
import 'app_prefs_keys.dart';
import 'community_auth_config.dart';
import 'community_auth_link.dart';
import 'community_auth_pkce.dart';
import 'local_owner/direct_kakao_owner.dart';

/// Standalone 커뮤니티 계정 화면 상태.
typedef ReconfirmationAuthProof = ({
  ReconfirmationStatus status,
  DateTime expiresAt,
  Future<bool> Function() sessionCurrent,
});

enum CommunityAccountPhase {
  /// 빌드 설정(`--dart-define`)이 없음 — 로그인 버튼 없음.
  unconfigured,
  disconnected,

  /// 로그인을 시작해 브라우저로 보냄. 복귀 링크를 기다리는 중.
  awaitingBrowser,

  /// 복귀 링크를 받아 코드 교환·계정 확인 중.
  exchanging,

  /// 교환은 끝났고 사용자가 "이 계정으로 연결" 을 눌러야 저장된다.
  confirmRequired,
  connected,

  /// refresh token 이 만료·철회됨 — 다시 로그인해야 한다.
  reauthRequired,

  /// 계정 연결(인증 설치)이 아직 준비되지 않았다(native 복구·저장소 대기 등). 세션은 그대로이며 만료가 아니다:
  /// 재로그인을 요구하지 않고 준비 중 안내만 보인다(U2 S20: 재시작 직후 '로그인 만료' 오표시).
  preparing,
}

/// 저장된(연결된) 계정의 화면용 정보. 토큰·전역 사용자 UUID·이메일은 담지 않는다.
class CommunityAccountInfo {
  final String displayName;
  final DateTime? connectedAt;
  const CommunityAccountInfo({required this.displayName, this.connectedAt});
}

/// 교환 직후, 저장 전 확인할 계정.
class CommunityCandidate {
  final String displayName;
  final bool hasEmail;

  /// 이미 다른 계정이 연결되어 있고, 확인하면 그 연결을 바꾼다.
  final bool isDifferentAccount;

  /// 로그인한 카카오 회원번호(모르면 null) — 화면이 이 기기 신고 자료의 주인과 비교해 "자료가 지워진다"를 알린다.
  final String? kakaoId;
  final String? _sharingAttemptId;

  const CommunityCandidate({
    required this.displayName,
    required this.hasEmail,
    required this.isDifferentAccount,
    this.kakaoId,
    String? sharingAttemptId,
  }) : _sharingAttemptId = sharingAttemptId;
}

class CommunityAuthState {
  final CommunityAccountPhase phase;
  final CommunityAccountInfo? account;
  final CommunityCandidate? candidate;

  /// 마지막 안내 문구(사용자용 한국어, 비밀값 없음). [noticeSerial] 이 바뀔 때 한 번 알린다.
  final String? notice;
  final int noticeSerial;

  /// Stamp from the persisted session, stable across token refresh.
  final String? settledSessionStamp;
  final bool? claimDeviceOnConnect;

  const CommunityAuthState(
    this.phase, {
    this.account,
    this.candidate,
    this.notice,
    this.noticeSerial = 0,
    this.settledSessionStamp,
    this.claimDeviceOnConnect,
  });

  CommunityCandidate? get generalCandidate =>
      phase == CommunityAccountPhase.confirmRequired &&
          candidate?._sharingAttemptId == null
      ? candidate
      : null;
}

enum CommunityPreparationFailure {
  legacyReadMalformed('bootstrap_legacy_read_malformed');

  const CommunityPreparationFailure(this.code);
  final String code;
}

// Keep the public ValueNotifier API; only its own subclass inspects listener
// ownership, avoiding protected ChangeNotifier state outside the notifier.
class _PresentationStateNotifier extends ValueNotifier<CommunityAuthState> {
  _PresentationStateNotifier(super.value);
  bool get observed => hasListeners;
}

/// 복귀 링크 처리 결과(테스트·로그용).
enum CommunityLinkOutcome {
  notOurs,
  ignoredDuplicate,
  ignoredNoPending,
  ignoredExpired,
  cancelled,
  failed,
  confirmRequired,
}

enum CommunityStartOutcome { launched, unconfigured, launchFailed, coolingDown }

enum SharingOwnerLogin {
  reused,
  candidate,
  reauthRequired,
  unavailable,
  rejected,
  wrongOwner,
  stale,
}

final class SharingKakaoIdentityMismatch implements Exception {
  const SharingKakaoIdentityMismatch();
}

/// Unsettled read-only B session. The public sharing candidate/token readers
/// never return this session before the owner change has committed.
final class SharingRecoveryCandidate {
  SharingRecoveryCandidate._(
    this._verified, this._screen, this._scopeCurrent, this._credentialReference,
  );
  final _CandidateSession _verified;
  final bool Function() _screen, _scopeCurrent;
  final String _credentialReference;

  String get kakaoMember => _verified.user.kakaoId!;
}

enum CommunityTokenStatus {
  ok,
  notConfigured,
  notConnected,
  reauthRequired,

  /// 네트워크·5xx 등으로 지금은 유효한 토큰을 못 얻음. 세션은 그대로 둔다.
  temporarilyUnavailable,
}

/// 카카오 회원번호를 지금 확인할 수 없음(네트워크·세션 문제).
/// 카카오 회원번호를 확인하지 못함. [code] 는 PC CommunityAuthError 와 같다:
/// 'auth_unavailable' | 'user_mismatch' | 'kakao_id_missing'.
class CommunityKakaoIdUnavailable implements Exception {
  const CommunityKakaoIdUnavailable([this.code = 'auth_unavailable']);
  final String code;

  @override
  String toString() => 'CommunityKakaoIdUnavailable($code)';
}

class CommunityTokenResult {
  final CommunityTokenStatus status;
  final String? accessToken;
  const CommunityTokenResult(this.status, [this.accessToken]);
}

class CommunityDisconnectResult {
  /// 이 기기에 저장된 세션이 있었는가.
  final bool hadSession;

  /// Supabase `logout?scope=local` 이 성공(204/200)으로 확인됐는가. false 여도 로컬 세션은 지웠다.
  final bool serverLogoutConfirmed;
  const CommunityDisconnectResult({
    required this.hadSession,
    required this.serverLogoutConfirmed,
  });
}

typedef _GateSessionPublication = ({
  CommunityAccountPhase phase,
  bool restored,
  bool storageOnly,
  bool recoveryNeedsLogin,
  int identity,
  int scope,
  AuthSessionTransitions? producer,
});

/// Standalone 모드의 커뮤니티 계정(Supabase Auth, 카카오) — 이 앱이 인증·세션의 주인이다.
///
/// - PKCE(S256) + 외부 브라우저(RFC 8252). 앱 WebView 에서 카카오 비밀번호를 받지 않는다.
/// - 복귀 링크: `com.fentanest.mysafetyreport://auth/callback` (MainActivity → MethodChannel
///   `com.fentanest.mysafetyreport/community_auth`, [CommunityAuthLinkChannel]).
/// - 세션·대기 로그인은 `flutter_secure_storage` 에만 저장한다(SharedPreferences·sqflite 금지).
/// - Supabase Auth REST 계약은 GoTrue v2.197.0 기준(safeauth protocol.md §6). supabase_flutter 는 쓰지 않는다.
///
/// 설계: `docs/architecture/community-account.md`.
class CommunityAuthService implements SharedScopeSessionReader {
  static const sessionKey = AppPrefsKeys.communitySession;
  static const pendingLoginKey = AppPrefsKeys.communityPendingLogin;
  static const consumedCallbackKey = AppPrefsKeys.communityConsumedCallback;

  /// 대기 로그인 유효 시간. Supabase flow state 는 300초지만, 늦게 도착한 링크에
  /// "다시 시작" 안내를 하려고 조금 넉넉히 둔다(교환 자체는 Supabase 가 거부).
  static const pendingLoginTtl = Duration(minutes: 10);

  /// access token 이 이만큼 안에 만료되면 미리 갱신한다.
  static const refreshMargin = Duration(seconds: 60);

  static const _invalidGrantCodes = {
    'refresh_token_not_found',
    'refresh_token_already_used',
    'session_not_found',
    'session_expired',
  };

  static const _defaultStorage = FlutterSecureStorage(
    aOptions: appSecureStorageOptions,
    iOptions: appIosSecureStorageOptions,
  );

  static CommunityAuthService? _instance;
  static CommunityAuthService get instance =>
      _instance ??= CommunityAuthService();
  static CommunityAuthService? get configuredProvider => _instance;
  static void configureProvider(CommunityAuthService provider) {
    if (_instance != null && !identical(_instance, provider)) {
      throw StateError('auth_provider_already_initialized');
    }
    _instance = provider;
  }

  @visibleForTesting
  static set instance(CommunityAuthService value) => _instance = value;

  final CommunityAuthConfig config;
  final http.Client? _client;
  final FlutterSecureStorage _storage;
  final Future<bool> Function(Uri uri) _launcher;
  final DateTime Function() _now;
  final Random? _random;
  final Duration _timeout;

  /// D274 R2: a control-only recovery wait reached the startup (§1.2). The restart offer is judged here.
  /// Null = the product service ([SharingRestartService.instance]). Tests inject.
  final Future<void> Function()? _onControlRecoveryWait;

  /// 이슈 151 후속 V4 확대: `legacy_trace_present` 설치 대기가 시작에 도달했을 때 V4 제안을 판정한다.
  final Future<void> Function()? _onLegacyTraceWait;

  final ValueNotifier<CommunityAuthState> state;

  CommunityAuthService({
    CommunityAuthConfig? config,
    http.Client? client,
    FlutterSecureStorage? storage,
    Future<bool> Function(Uri uri)? launcher,
    DateTime Function()? now,
    Random? random,
    Duration timeout = const Duration(seconds: 15),
    CommunityRefreshLock? refreshLock,
    AuthSessionTransitions? sessionTransitions,
    Future<void> Function()? onControlRecoveryWait,
    Future<void> Function()? onLegacyTraceWait,
  }) : config = config ?? CommunityAuthConfig.fromEnvironment,
       _onControlRecoveryWait = onControlRecoveryWait,
       _onLegacyTraceWait = onLegacyTraceWait,
       _refreshLock = refreshLock ?? defaultCommunityRefreshLock,
       _sessionTransitions = sessionTransitions,
       _client = client,
       _storage = storage ?? _defaultStorage,
       _launcher = launcher ?? _launchExternal,
       _now = now ?? DateTime.now,
       _random = random,
       _timeout = timeout,
       state = _PresentationStateNotifier(
         CommunityAuthState(
           (config ?? CommunityAuthConfig.fromEnvironment).isConfigured
               ? CommunityAccountPhase.disconnected
               : CommunityAccountPhase.unconfigured,
         ),
       );

  static Future<bool> _launchExternal(Uri uri) =>
      launchUrl(uri, mode: LaunchMode.externalApplication);

  final CommunityRefreshLock _refreshLock;
  final AuthSessionTransitions? _sessionTransitions;
  AuthSessionTransitions? get sessionTransitions =>
      _sessionTransitions ?? AuthCommitFenceBindings.sessionTransitions;
  final _sessionLatch = AuthSessionWriterLatch();

  Future<void> _changeSession(
    AuthSessionChange change,
    Future<void> Function() effect, {
    Future<void> Function()? whenNoSession,
    Future<bool> Function()? beforeBegin,
  }) async {
    _sessionChanges++;
    try {
      if (sessionTransitions == null &&
          change.target.phase == AuthPhase.loggedOut) {
        final String? raw;
        try {
          raw = await _storage.read(key: sessionKey);
        } catch (_) {
          throw const AuthStorageWait();
        }
        if (raw == null) {
          await whenNoSession?.call();
          return;
        }
      }
      await AuthProductLifecycle.ensureInstalled();
      final transitions = sessionTransitions;
      if (transitions == null) {
        throw const AuthFenceWait('transition_provider_unavailable');
      }
      StatusReadCache.shared.invalidate();
      try {
        await transitions.apply(
          change,
          effect: effect,
          readSession: externalAuthSession,
          beforeBegin: beforeBegin,
        );
      } finally {
        StatusReadCache.shared.invalidate();
      }
    } finally {
      _sessionChanges--;
      if (_sessionChanges == 0 && _installationRecheckPending) {
        _installationRecheckPending = false;
        if (state.value.phase == CommunityAccountPhase.preparing &&
            _presentationObserved) {
          unawaited(recheckPreparation());
        }
      }
    }
  }

  /// Read-only SOURCE for account-change assessment. Unlike _safeRead, storage
  /// failure is explicit. No refresh, retirement, delete, native install or HTTP.
  /// The hash binds the raw source; no credentials enter the returned DTO/logs.
  @override
  Future<SharedSessionInspection> inspectSharedSessionStrict() =>
      _inspectSharedSession(matchSeparateRead: true);

  /// Owner changes pin login identity. One secure snapshot prevents a token
  /// rotation between two reads from looking like a different login.
  Future<SharedSessionInspection> inspectSharedSessionForOwnerChange() =>
      _inspectSharedSession(matchSeparateRead: false);

  Future<SharedSessionInspection> _inspectSharedSession({
    required bool matchSeparateRead,
  }) async {
    AuthCommitFence.requireOutsideSql();
    final revision = _accountIdentityRevision;
    final changes = _sessionChanges;
    final memoryPending = _interactiveLogin;
    Map<String, String> entries;
    String? separateSession;
    try {
      if (matchSeparateRead) separateSession = await _storage.read(key: sessionKey);
      entries = await _storage.readAll();
    } on Exception {
      return SharedSessionInspection(
        kind: SharedSessionKind.unreadable,
        sourceStamp: 'unreadable',
        reason: 'secure_read_failed',
      );
    }
    final raw = entries[sessionKey];
    if ((matchSeparateRead && separateSession != raw) ||
        revision != _accountIdentityRevision ||
        changes != _sessionChanges ||
        memoryPending != _interactiveLogin) {
      return SharedSessionInspection(
        kind: SharedSessionKind.unreadable,
        sourceStamp: 'changed',
        reason: 'secure_source_changed',
      );
    }
    final relevant = <String, String>{
      for (final key
          in (entries.keys
              .where(
                (key) =>
                    key == sessionKey ||
                    key == pendingLoginKey ||
                    key == 'community_v3_attestation_pending' ||
                    key == 'community_v3_upload_session' ||
                    key.startsWith('community_consent_history_v1:'),
              )
              .toList()
            ..sort()))
        key: entries[key]!,
    };
    final stamp = sha256
        .convert(
          utf8.encode(
            jsonEncode({
              'source': relevant,
              'identity_revision': revision,
              'changes': changes,
              'interactive': memoryPending,
              'namespace': config.supabaseUrl,
            }),
          ),
        )
        .toString();
    SharedSessionInspection invalid(String reason) => SharedSessionInspection(
      kind: SharedSessionKind.invalid,
      sourceStamp: stamp,
      reason: reason,
    );
    try {
      final pending = entries[pendingLoginKey];
      if (pending != null && _PendingLogin.decode(pending) == null) {
        return invalid('pending_login_invalid');
      }
      var bindingPresent = false;
      for (final key in [
        'community_v3_attestation_pending',
        'community_v3_upload_session',
      ]) {
        final stored = entries[key];
        if (stored == null) continue;
        final binding = jsonDecode(stored);
        if (binding is! Map || binding.isEmpty) {
          return invalid('stored_binding_invalid');
        }
        bindingPresent = true;
      }
      final history = <SharedHistoryEvidence>[];
      for (final key in relevant.keys.where(
        (key) => key.startsWith('community_consent_history_v1:'),
      )) {
        final fingerprint = key.substring(
          'community_consent_history_v1:'.length,
        );
        if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(fingerprint)) {
          return invalid('consent_history_invalid');
        }
        final value = jsonDecode(relevant[key]!);
        if (value is! Map) return invalid('consent_history_invalid');
        final g1 = value['last_g1'];
        if (g1 != null && g1 is! Map) return invalid('consent_history_invalid');
        final member = g1 is Map ? g1['member'] : null;
        final dataset = g1 is Map ? g1['dataset'] : null;
        final grant = value['grant_id'];
        if ([
          member,
          dataset,
          grant,
        ].any((v) => v != null && (v is! String || v.isEmpty))) {
          return invalid('consent_history_invalid');
        }
        history.add(
          SharedHistoryEvidence(
            accountFingerprint: fingerprint,
            localMemberId: member as String?,
            datasetKey: dataset as String?,
            grantId: grant as String?,
          ),
        );
      }
      final identityPending = memoryPending || changes != 0 || pending != null;
      if (raw == null) {
        return SharedSessionInspection(
          kind: SharedSessionKind.absent,
          sourceStamp: stamp,
          identityPending: identityPending,
          bindingPresent: bindingPresent,
          history: history,
        );
      }
      final value = jsonDecode(raw);
      if (value is! Map || (value['v'] != null && value['v'] != 1)) {
        return invalid('session_format_invalid');
      }
      for (final key in [
        'user_id',
        'login_instance',
        'access_token',
        'refresh_token',
        'kakao_id',
        'connected_at',
        'state',
      ]) {
        if (value[key] != null && value[key] is! String) {
          return invalid('session_format_invalid');
        }
      }
      final owner = value['user_id'] as String?;
      final login = value['login_instance'] as String?;
      final member = value['kakao_id'] as String?;
      final connected = value['connected_at'] as String?;
      final expires = value['expires_at'];
      if (owner == null ||
          owner.isEmpty ||
          (expires != null &&
              (expires is! int || expires < 0 || expires > 8640000000000)) ||
          (member != null && !RegExp(r'^[0-9]{1,20}$').hasMatch(member)) ||
          (connected != null && DateTime.tryParse(connected) == null) ||
          (value['state'] != null &&
              !['active', 'reauth_required'].contains(value['state']))) {
        return invalid('session_format_invalid');
      }
      final access = value['access_token'] as String?;
      final refresh = value['refresh_token'] as String?;
      if (config.isConfigured &&
          access != null &&
          _hasForeignAccessIssuer(access)) {
        return invalid('session_issuer_mismatch');
      }
      final legacy =
          value['v'] == null ||
          login == null ||
          login.isEmpty ||
          member == null ||
          connected == null ||
          expires == null ||
          access == null ||
          refresh == null;
      final SharedSessionKind kind;
      if (legacy) {
        kind = SharedSessionKind.legacy;
      } else if (!config.isConfigured ||
          value['state'] == 'reauth_required' ||
          refresh.isEmpty ||
          access.isEmpty) {
        kind = SharedSessionKind.inactive;
      } else if (DateTime.fromMillisecondsSinceEpoch(
        (expires as int) * 1000,
      ).isAfter(_now())) {
        kind = SharedSessionKind.usable;
      } else {
        kind = SharedSessionKind.expired;
      }
      return SharedSessionInspection(
        kind: kind,
        sourceStamp: stamp,
        ownerId: owner,
        loginInstance: login,
        kakaoMemberId: member,
        connectedAt: connected,
        projectNamespace: config.isConfigured
            ? projectNamespace(config.supabaseUrl)
            : null,
        identityPending: identityPending,
        bindingPresent: bindingPresent,
        history: history,
      );
    } on FormatException {
      return invalid('secure_json_invalid');
    }
  }

  /// Single strict external snapshot. connectedAt hash is diagnostics only.
  Future<ExternalAuthSession?> externalAuthSession() async {
    AuthCommitFence.requireOutsideSql();
    final session = await _readSessionStrict();
    return session == null ? null : ExternalAuthSession(
      ownerId: session.userId,
      loginInstance: session.loginInstance,
      usable: session.isActive && !_hasForeignIssuer(session),
    );
  }

  /// Read-only snapshot of the secure writer that the live status request
  /// named. The digest also fences replacement of its stored secret.
  Future<({String connection, String dataset, int epoch, String digest})?>
  readBackgroundWriter() async {
    final String? raw;
    try {
      raw = await _storage.read(key: 'community_connection_v1');
    } catch (_) {
      throw const AuthStorageWait();
    }
    if (raw == null) return null;
    try {
      final value = jsonDecode(raw);
      if (value is Map) {
        final connection = value['connection_id'];
        final dataset = value['dataset_key'];
        final epoch = value['writer_epoch'];
        if (connection is String && dataset is String && epoch is int) {
          return (
            connection: connection,
            dataset: dataset,
            epoch: epoch,
            digest: sha256.convert(utf8.encode(raw)).toString(),
          );
        }
      }
    } on FormatException {
      throw const AuthFenceWait('db_unverified');
    }
    throw const AuthFenceWait('db_unverified');
  }

  Future<void> _retireExpected(ExternalAuthSession expected) async {
    final owner = expected.ownerId, tag = expected.loginInstance;
    if (owner == null || owner.isEmpty || tag == null || tag.isEmpty) {
      throw const AuthFenceWait('legacy_session_requires_explicit_binding');
    }
    await _changeSession(
      AuthSessionChange(AuthTransitionTarget.reauth(owner, tag)),
      () async {
        final current = await _readSession();
        if (current == null ||
            current.userId != owner ||
            current.loginInstance != tag) {
          throw const AuthFenceWait('auth_session_changed');
        }
        await _storage.write(
          key: sessionKey,
          value: current.markReauthRequired().encode(),
        );
      },
    );
    _accountIdentityRevision++;
  }

  _CandidateSession? _candidate;
  Future<CommunityLinkOutcome>? _linkInFlight;
  Future<CommunityTokenResult>? _tokenInFlight;
  int _noticeSerial = 0;
  int _accountIdentityRevision = 0;
  int get accountIdentityRevision => _accountIdentityRevision;

  // ── 상태 ──────────────────────────────────────────────────

  Future<void>? _preparationFlight;
  int? _flightIdentityRevision;
  int? _flightScopeRevision;
  AuthSessionTransitions? _flightProducer;
  int _preparationScopeRevision = 0;
  int _sessionChanges = 0;
  _GateSessionPublication? _gateSession;
  ({
    int identity,
    int scope,
    AuthSessionTransitions? producer,
    CommunityPreparationFailure failure,
  })? _fixedPreparation;

  /// A completed failure of the original startup input, not a gate session
  /// or authorization to change sharing.
  CommunityPreparationFailure? get fixedPreparationFailure {
    final fixed = _fixedPreparation;
    if (fixed == null ||
        _sessionChanges != 0 ||
        state.value.phase != CommunityAccountPhase.preparing ||
        fixed.identity != _accountIdentityRevision ||
        fixed.scope != _preparationScopeRevision ||
        !identical(fixed.producer, sessionTransitions)) {
      return null;
    }
    return fixed.failure;
  }

  /// A saved-session decision for the current scope. UI phases by themselves
  /// do not prove that secure storage was read or recovery settled.
  ({CommunityAccountPhase phase, bool restored, bool storageOnly})?
  get verifiedGateSession {
    if (!config.isConfigured) {
      return (
        phase: CommunityAccountPhase.unconfigured,
        restored: true,
        storageOnly: false,
      );
    }
    final session = _currentGateSession;
    if (session == null || session.recoveryNeedsLogin) return null;
    return (
      phase: session.phase,
      restored: session.restored,
      storageOnly: session.storageOnly,
    );
  }

  _GateSessionPublication? get _currentGateSession {
    final session = _gateSession;
    if (session == null ||
        _sessionChanges != 0 ||
        session.identity != _accountIdentityRevision ||
        session.scope != _preparationScopeRevision ||
        !identical(session.producer, sessionTransitions)) {
      return null;
    }
    return session;
  }

  /// A recovery entry point for the user while the saved-session verdict
  /// remains unpublished. This observation grants no sharing or denial write.
  bool get startupRecoveryNeedsLogin =>
      _currentGateSession?.recoveryNeedsLogin == true;

  bool _installationRecheckPending = false;
  StreamSubscription<AuthProductInstallation>? _installationWatch;
  int? _watchIdentityRevision;
  int? _watchScopeRevision;

  /// DB/mode owner calls this before replacing its scope. A late preparation
  /// result cannot publish into the new scope; no credential is changed here.
  void invalidatePreparation() {
    _preparationScopeRevision++;
    _fixedPreparation = null;
    final watch = _installationWatch;
    _installationWatch = null;
    if (watch != null) unawaited(watch.cancel());
  }

  bool get _presentationObserved {
    final notifier = state;
    return notifier is _PresentationStateNotifier && notifier.observed;
  }

  bool get _interactiveLogin =>
      _candidate != null ||
      const {
        CommunityAccountPhase.awaitingBrowser,
        CommunityAccountPhase.exchanging,
        CommunityAccountPhase.confirmRequired,
      }.contains(state.value.phase);

  void _watchInstallation() {
    if (_installationWatch != null &&
        _watchIdentityRevision == _accountIdentityRevision &&
        _watchScopeRevision == _preparationScopeRevision) {
      return;
    }
    final old = _installationWatch;
    if (old != null) unawaited(old.cancel());
    final identityRevision = _accountIdentityRevision;
    final scopeRevision = _preparationScopeRevision;
    _watchIdentityRevision = identityRevision;
    _watchScopeRevision = scopeRevision;
    final weak = WeakReference(this);
    late final StreamSubscription<AuthProductInstallation> watch;
    watch = AuthProductLifecycle.installations.listen((installation) {
      final service = weak.target;
      // This subscription repairs observable presentation, not background auth
      // authority. Detached/disposed views need no retained service or I/O.
      if (service == null ||
          !service._presentationObserved ||
          service._accountIdentityRevision != identityRevision ||
          service._preparationScopeRevision != scopeRevision) {
        unawaited(watch.cancel());
        if (service != null && identical(service._installationWatch, watch)) {
          service._installationWatch = null;
        }
        return;
      }
      if (!installation.isCurrent ||
          service.state.value.phase != CommunityAccountPhase.preparing) {
        return;
      }
      if (service._sessionChanges != 0) {
        service._installationRecheckPending = true;
        return;
      }
      // An ongoing load already joins that installation and startup recovery.
      if (service._preparationFlight != null) return;
      unawaited(service.recheckPreparation());
    });
    _installationWatch = watch;
  }

  /// All UI/load/install-success entrances share the actual recovery flight.
  Future<void> load() => recheckPreparation();

  Future<void> recheckPreparation() {
    final running = _preparationFlight;
    final revision = _accountIdentityRevision;
    final scopeRevision = _preparationScopeRevision;
    final producer = sessionTransitions;
    if (running != null &&
        _flightIdentityRevision == revision &&
        _flightScopeRevision == scopeRevision &&
        (_flightProducer == null || identical(_flightProducer, producer))) {
      return running;
    }
    _gateSession = null;
    final hadFixedFailure = fixedPreparationFailure != null;
    _fixedPreparation = null;
    _flightIdentityRevision = revision;
    _flightScopeRevision = scopeRevision;
    _flightProducer = producer;
    late final Future<void> flight;
    flight = () async {
      try {
        await _loadPreparation(revision, scopeRevision, producer);
      } finally {
        if (identical(_preparationFlight, flight)) _preparationFlight = null;
      }
    }();
    _preparationFlight = flight;
    if (hadFixedFailure) {
      _emit(CommunityAccountPhase.preparing, account: state.value.account);
    }
    return flight;
  }

  /// Join the earlier startup attempt before installing the purpose-limited
  /// observer. No caller waits on an installation from inside that installation.
  Future<void> recheckReconfirmedPreparation(ReconfirmationExecution approved) async {
    final previous = _preparationFlight;
    if (previous != null) await previous;
    await approved.run(recheckPreparation);
  }

  bool _sameSession(_StoredSession? a, _StoredSession? b) =>
      a?.userId == b?.userId &&
      a?.loginInstance == b?.loginInstance &&
      a?.isActive == b?.isActive;

  Future<void> _loadPreparation(
    int revision,
    int scopeRevision,
    AuthSessionTransitions? originalProducer,
  ) async {
    bool current() =>
        _sessionChanges == 0 &&
        revision == _accountIdentityRevision &&
        scopeRevision == _preparationScopeRevision &&
        !_interactiveLogin;
    _StoredSession? original;
    var readIdentity = false;
    try {
      try {
        original = await _readSessionStrict();
      } on AuthFenceWait {
        rethrow;
      } catch (_) {
        throw const AuthStorageWait();
      }
      readIdentity = true;
      if (!current()) return;
      await _updatePendingLogin(() async {
        final pending = await _readPending();
        if (pending?.legacySharing == true) {
          await _storage.delete(key: pendingLoginKey);
        }
      });
      if (!current()) return;
      final recovery = await AuthProductLifecycle.start(
        readSession: externalAuthSession,
        transitions: _sessionTransitions,
        prepareReconfirmedLogin: (target, approved) async {
          if (!current()) throw const AuthFenceWait('reconfirmation_changed');
          await approved.protectPersonal(() async {
            final observed = await approved.validate();
            if (!observed.sql.loginTransitionPending ||
                target.ownerId != observed.login.owner ||
                !current()) {
              throw const AuthFenceWait('reconfirmation_changed');
            }
            final stored = await _readSessionStrict();
            if (stored == null ||
                (stored.loginInstance != null &&
                    stored.loginInstance != target.loginInstance)) {
              throw const AuthFenceWait('reconfirmation_changed');
            }
            if (stored.loginInstance == null) {
              await _storage.write(
                key: sessionKey, value: stored.copyWith(loginInstance: target.loginInstance).encode(),
              );
            }
          });
        },
      );
      final verifiedProducer = sessionTransitions;
      if (!current() ||
          (originalProducer != null &&
              !identical(originalProducer, verifiedProducer))) {
        return;
      }
      if (recovery == AuthStartupRecovery.unavailable) {
        await _emitStartupWait(current, original, readIdentity);
        return;
      }
      final reconfirmed = ReconfirmationExecution.current;
      if (recovery == AuthStartupRecovery.completed && reconfirmed != null) {
        if (!await matchesReconfirmationSession(reconfirmed.record)) {
          throw const AuthFenceWait('reconfirmation_changed');
        }
        original = await _readSessionStrict();
      }
      if (recovery == AuthStartupRecovery.pending) {
        _gateSession = null;
        final session = await _readSessionStrict();
        if (!current() ||
            !_sameSession(original, session) ||
            !identical(verifiedProducer, sessionTransitions)) {
          return;
        }
        _emitPendingRecovery(session);
        return;
      }
      if (verifiedProducer is ControllerSessionTransitions &&
          original?.loginInstance == null &&
          original != null &&
          defaultTargetPlatform == TargetPlatform.android) {
        final rebound = await _bindAdoptedLegacySession(
          verifiedProducer,
          current,
        );
        if (!current() || !identical(verifiedProducer, sessionTransitions)) {
          return;
        }
        if (rebound != null) {
          original = rebound;
        } else if ((await verifiedProducer.controller.fence.readAuthority())
                ?.phase ==
            AuthPhase.transitioning) {
          if (!current() || !identical(verifiedProducer, sessionTransitions)) {
            return;
          }
          _emitPendingRecovery(original);
          return;
        }
      }
      await _retireForeignSession();
      if (!current()) return;
      final pending = await _readPending();
      final session = await _readSessionStrict();
      if (!current() ||
          !_sameSession(original, session) ||
          !identical(verifiedProducer, sessionTransitions)) {
        return;
      }
      if (config.isConfigured &&
          pending != null &&
          !_isPendingExpired(pending) &&
          session?.isActive != true) {
        _emit(CommunityAccountPhase.awaitingBrowser, account: session?.info);
        return;
      }
      if (session == null && await _loginBusy()) return;
      if (session == null && await _readSessionStrict() != null) return;
      if (!current() || !identical(verifiedProducer, sessionTransitions)) return;
      _emitBaseSession(session, restored: true);
    } on AuthFenceWait catch (error) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authRecovery,
        RuntimeDiagStage.observed,
        code: error.code,
      );
      await _emitStartupWait(current, original, readIdentity, wait: error);
    }
  }

  /// A fence wait that happened before `T_begin` (for example an expired
  /// reconfirmation proof or a busy session latch) leaves no authority row.
  /// `_loadPreparation` must surface it as the retryable preparing wait instead
  /// of publishing a connected session for a binding that never committed.
  @visibleForTesting
  static void rethrowUncommittedLegacyWait(
    AuthFenceWait? wait, {
    required bool hasAuthority,
  }) {
    if (wait != null && !hasAuthority) throw wait;
  }

  Future<_StoredSession?> _bindAdoptedLegacySession(
    ControllerSessionTransitions producer,
    bool Function() current,
  ) async {
    final fence = producer.controller.fence;
    final store = fence.store;
    final identity = FileCreationIdentityReader(
      logicalStore: store.path,
      scopeRoot: store.creationScopeRoot,
    );
    final approved = ReconfirmationExecution.current;
    final ownerReader = approved?.ownerReader ?? OwnerLegacyIntakeReader(authConfig: config);

    Future<LegacyOwnerEvidence?> ownerEvidence() async {
      final intake = await ownerReader.read(store.path, forLoginBinding: true);
      final reads = intake.reconfirmationOnly ? intake.d370Reads : intake.adoptionReads;
      if (intake.incarnation != fence.dbUuid ||
          reads.values.any(
            (value) =>
                value == RecoveryIntakeReadStatus.malformed ||
                value == RecoveryIntakeReadStatus.unreadable,
          ) ||
          reads['personalAccountChangePhase'] !=
              RecoveryIntakeReadStatus.absent ||
          reads['personalAccountChangePending'] !=
              RecoveryIntakeReadStatus.absent) {
        return null;
      }
      return intake.ownerEvidence;
    }

    Future<String?> strictRaw() async {
      try {
        return await _storage.read(key: sessionKey);
      } catch (_) {
        throw const AuthStorageWait();
      }
    }

    final raw = await strictRaw();
    final first = LegacyOwnerLogin.read(raw, config);
    if (first == null ||
        first.tag != null ||
        !current() ||
        await _loginBusy() ||
        await fence.readAuthority() != null) {
      return null;
    }
    final pair = await identity.readActivatedLegacy(fence.dbUuid);
    if (pair == null) return null;
    final before = await ownerEvidence();
    if (before == null) return null;
    final tag = newUuidV4();
    _StoredSession? latest;
    Future<bool> check() async {
      final currentRaw = await strictRaw();
      final observed = LegacyOwnerLogin.read(currentRaw, config);
      if (!current() ||
          !identical(sessionTransitions, producer) ||
          observed == null ||
          observed.tag != null ||
          jsonEncode(observed.identity) != jsonEncode(first.identity) ||
          await _loginBusy() ||
          await fence.readAuthority() != null) {
        return false;
      }
      final now = await identity.readActivatedLegacy(fence.dbUuid);
      if (now?.creationOperationId != pair.creationOperationId ||
          (await ownerEvidence())?.digest != before.digest ||
          !current() ||
          !identical(sessionTransitions, producer)) {
        return false;
      }
      latest = _StoredSession.decode(currentRaw!);
      return latest != null;
    }
    AuthFenceWait? wait;
    try {
      await producer.apply(
        AuthSessionChange(
          AuthTransitionTarget.login(first.owner, tag),
          reconfirmation: approved,
          operationId: approved?.record.confirmationId,
          beforeLegacyBegin: approved == null ? check : () => before.protect(check),
        ),
        effect: () async {
          try {
            await _storage.write(
              key: sessionKey,
              value: latest!.copyWith(loginInstance: tag).encode(),
            );
          } catch (_) {
            throw const AuthStorageWait();
          }
        },
        readSession: externalAuthSession,
      );
    } on AuthFenceWait catch (error) {
      // A concurrent producer or a lost finish response can have committed a
      // binding. Observe the current authority and session below; the wait is
      // surfaced only when no transition row exists at all (see the return
      // guard), never swallowed into a "connected" session.
      wait = error;
    }
    final reboundRaw = await strictRaw();
    final rebound = LegacyOwnerLogin.read(reboundRaw, config);
    final authority = await fence.readAuthority();
    // A producer swap or a session change during `apply` invalidates this
    // candidate entirely. Return without surfacing a startup wait so that
    // `_loadPreparation` handles the new producer/session consistently.
    if (!current() || !identical(sessionTransitions, producer)) return null;
    if (rebound == null ||
        rebound.tag == null ||
        rebound.owner != first.owner ||
        rebound.member != first.member ||
        rebound.connectedAt != first.connectedAt ||
        (approved != null && rebound.sessionId != first.sessionId) ||
        authority?.phase != AuthPhase.stable ||
        authority?.ownerId != rebound.owner ||
        authority?.loginInstance != rebound.tag ||
        authority?.dbUuid != fence.dbUuid) {
      // A fence wait before `T_begin` (for example an expired reconfirmation
      // proof or a busy session latch) leaves no authority row. Reporting null
      // here would let the caller emit a connected session for a legacy
      // binding that never happened. Surface the retryable "preparing" wait
      // only while the same untagged candidate is still current and no
      // browser login is in progress. A vanished session (`rebound == null`),
      // a new tag or a login that started meanwhile must fall through to
      // `_loadPreparation`'s logout/awaiting-browser/existing-session handling.
      if (rebound != null && rebound.tag == null && !await _loginBusy()) {
        rethrowUncommittedLegacyWait(wait, hasAuthority: authority != null);
      }
      return null;
    }
    return _StoredSession.decode(reboundRaw!);
  }
  /// D274 R2 (총괄 결정 Q3): the approved D273 text for a control-only recovery wait, or null for the generic
  /// preparing notice. "앱을 완전히 종료한 뒤 다시 열어 주세요" only where a new process changes the answer:
  /// native's plan continues in a new process (`nativePhase`, control_recovery_source.dart run()/_nativeOutcome)
  /// or the engine's source lease is registered again (`engineLease`). A refusal is a source fact that reopening
  /// does not change (`controlUnverifiableText`). An original obligation waiting for the user, or a native wait a
  /// retry may already clear, keeps the generic notice (no promise about reopening).
  @visibleForTesting
  static String? controlRecoveryNotice(AuthFenceWait wait) => switch (wait) {
    ControlRecoveryInstallationWait(outcome: ControlRecoveryRefused()) =>
      controlUnverifiableText,
    ControlRecoveryInstallationWait(
      outcome: ControlRecoveryWaiting(
        kind: ControlRecoveryWaitKind.nativePhase ||
            ControlRecoveryWaitKind.engineLease,
      ),
    ) =>
      controlRestartNeededText,
    _ => null,
  };

  Future<void> _emitStartupWait(
    bool Function() current,
    _StoredSession? original,
    bool readIdentity, {
    AuthFenceWait? wait,
  }) async {
    if (!current()) return;
    _gateSession = null;
    _StoredSession? session;
    // Strict read (not _safeRead): only a read that succeeded may conclude
    // "no stored session". presentation only; never cleanup/write.
    var noStoredSession = false;
    try {
      final raw = await _storage.read(key: sessionKey);
      noStoredSession = raw == null;
      session = raw == null ? null : _StoredSession.decode(raw);
    } catch (error) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authRecovery,
        RuntimeDiagStage.error,
        code: 'StorageWait',
        error: error,
      );
      // Unreadable is neither logged out nor connected. Keep a retryable wait
      // without fabricating an identity or cleaning up credentials.
      if (!current()) return;
    }
    if (!current() || (readIdentity && !_sameSession(original, session))) {
      return;
    }
    if (noStoredSession) {
      // The installation wait protects a stored credential. With none stored
      // there is nothing to protect, so this is the ordinary signed-out state,
      // not "preparing" (which the gate reads as a live session and which made
      // a phone that never chose sharing schedule cloud retries every 30 s).
      // A later Kakao login installs again on its own (_changeSession).
      final loginPending = await _loginBusy().onError<AuthFenceWait>((_, _) => true);
      if (current()) {
        if (loginPending) {
          _emit(CommunityAccountPhase.disconnected);
        } else {
          _emitBaseSession(null, restored: true, storageOnly: true);
        }
      }
      return;
    }
    if (readIdentity &&
        session != null &&
        wait?.code == CommunityPreparationFailure.legacyReadMalformed.code) {
      _fixedPreparation = (
        identity: _accountIdentityRevision,
        scope: _preparationScopeRevision,
        producer: sessionTransitions,
        failure: CommunityPreparationFailure.legacyReadMalformed,
      );
    }
    _emit(
      config.isConfigured
          ? CommunityAccountPhase.preparing
          : CommunityAccountPhase.unconfigured,
      account: config.isConfigured ? session?.info : null,
      notice: isIosApp
          ? iosCommunityUnavailableMessage
          : (wait == null ? null : controlRecoveryNotice(wait)) ??
                '연결 준비를 확인하지 못했어요. 다시 확인해 주세요.',
    );
    if (config.isConfigured) _watchInstallation();
    // D274 §1.2: a control-only recovery that stopped may be a restart target; the service judges (read-only).
    if (!isIosApp && wait is ControlRecoveryInstallationWait) {
      unawaited(
        (_onControlRecoveryWait ?? SharingRestartService.instance.evaluate)(),
      );
    } else if (!isIosApp && wait?.code == 'legacy_trace_present') {
      unawaited(
        (_onLegacyTraceWait ??
            SharingRestartService.instance.evaluateForSharingSetup)(),
      );
    }
  }

  void _emit(
    CommunityAccountPhase phase, {
    CommunityAccountInfo? account,
    CommunityCandidate? candidate,
    String? notice,
    String? settledSessionStamp,
    bool? claimDeviceOnConnect,
  }) {
    if (phase != CommunityAccountPhase.preparing) {
      final watch = _installationWatch;
      _installationWatch = null;
      if (watch != null) unawaited(watch.cancel());
    }
    if (notice != null) _noticeSerial++;
    state.value = CommunityAuthState(
      phase,
      account: account,
      candidate: candidate,
      notice: notice,
      noticeSerial: _noticeSerial,
      settledSessionStamp: settledSessionStamp,
      claimDeviceOnConnect: claimDeviceOnConnect,
    );
  }

  /// 로그인 진행 화면과 분리된, 저장된 계정의 상태. 네트워크 요청·상태 변경 없음.
  /// 후보 토큰은 사용자가 확인하기 전에는 유효한 저장 세션으로 취급하지 않는다.
  Future<CommunityAccountPhase> savedSessionPhase() async {
    if (!config.isConfigured) return CommunityAccountPhase.unconfigured;
    final session = await _readSessionStrict();
    if (session == null) return CommunityAccountPhase.disconnected;
    return session.reauthRequired || _hasForeignIssuer(session)
        ? CommunityAccountPhase.reauthRequired
        : CommunityAccountPhase.connected;
  }

  /// 저장된 세션 기준 기본 상태(연결됨/다시 로그인 필요/연결 안 됨/설정되지 않음).
  Future<void> _emitBase({String? notice, bool? claimDeviceOnConnect}) async {
    if (!config.isConfigured) {
      _emit(CommunityAccountPhase.unconfigured, notice: notice);
      return;
    }
    final identity = _accountIdentityRevision;
    final scope = _preparationScopeRevision;
    final producer = sessionTransitions;
    final session = await _readSessionStrict();
    if (identity != _accountIdentityRevision ||
        scope != _preparationScopeRevision ||
        !identical(producer, sessionTransitions)) {
      return;
    }
    _emitBaseSession(
      session,
      notice: notice,
      claimDeviceOnConnect: claimDeviceOnConnect,
    );
  }

  void _emitBaseSession(
    _StoredSession? session, {
    String? notice,
    bool? claimDeviceOnConnect,
    bool restored = false,
    bool storageOnly = false,
    bool publishGateSession = true,
  }) {
    if (!config.isConfigured) {
      _emit(CommunityAccountPhase.unconfigured, notice: notice);
      return;
    }
    final phase = session == null
        ? CommunityAccountPhase.disconnected
        : session.reauthRequired || _hasForeignIssuer(session)
            ? CommunityAccountPhase.reauthRequired
            : CommunityAccountPhase.connected;
    if (publishGateSession) {
      _publishGateSession(phase, restored: restored, storageOnly: storageOnly);
    }
    _emit(
      phase,
      account: session?.info,
      notice: notice,
      settledSessionStamp: session == null ? 'absent' : _sessionStamp(session),
      claimDeviceOnConnect: claimDeviceOnConnect,
    );
  }

  void _emitPendingRecovery(_StoredSession? session) {
    const phase = CommunityAccountPhase.reauthRequired;
    _publishGateSession(phase, restored: true, recoveryNeedsLogin: true);
    _emit(
      phase,
      account: session?.info,
      notice: '이전 계정 변경을 확인하지 못했어요. 다시 로그인하거나 연결을 해제해 주세요.',
    );
  }

  void _publishGateSession(
    CommunityAccountPhase phase, {
    required bool restored,
    bool storageOnly = false,
    bool recoveryNeedsLogin = false,
  }) {
    _gateSession = (
      phase: phase,
      restored: restored,
      storageOnly: storageOnly,
      recoveryNeedsLogin: recoveryNeedsLogin,
      identity: _accountIdentityRevision,
      scope: _preparationScopeRevision,
      producer: sessionTransitions,
    );
  }

  static String _sessionStamp(_StoredSession session) =>
      sha256.convert(utf8.encode(jsonEncode([
        session.userId,
        session.loginInstance,
        session.connectedAt?.millisecondsSinceEpoch,
        session.reauthRequired,
      ]))).toString();

  // ── 로그인 시작 ────────────────────────────────────────────

  /// PKCE 대기 로그인을 **먼저** 보안 저장소에 저장한 뒤 외부 브라우저로 authorize 주소를 연다.
  ///
  /// [switchAccount] 가 true 면 카카오에 `prompt=login` 을 보내 브라우저에 남은 카카오 세션을 무시하고
  /// 계정 입력부터 다시 받는다(안전신문고 계정과 연결된 카카오 계정이 아닐 때 다른 계정으로 바꾸는 경로).
  Future<CommunityStartOutcome> startLogin({bool switchAccount = false}) =>
      _startLogin(switchAccount: switchAccount);

  /// Select the current owner's existing session or their accepted credentials.
  Future<SharingOwnerLogin> prepareSharingOwnerLogin({
    required String memberId,
    required bool Function() current,
    required Future<bool> Function() scopeCurrent,
    required DirectKakaoOwner localOwner,
    String? rejectedAccessToken,
  }) async {
    if (!config.isConfigured) return SharingOwnerLogin.rejected;
    if (!current() || _sharingLogin != null || _interactiveLogin) {
      return SharingOwnerLogin.stale;
    }
    final attemptId = CommunityPkce.randomToken(16, _random);
    var revision = _accountIdentityRevision;
    _sharingLogin = (attemptId: attemptId, owner: current);
    bool active() =>
        revision == _accountIdentityRevision &&
        _sharingAttemptCurrent(attemptId);
    var offered = false;
    try {
      if (!await scopeCurrent() || !active()) return SharingOwnerLogin.stale;
      var existing = await _readSession();
      if (existing != null &&
          existing.isActive &&
          !_hasForeignIssuer(existing) &&
          (existing.kakaoId == null || existing.kakaoId == memberId)) {
        if (!active()) return SharingOwnerLogin.stale;
        final token = await getAccessTokenResult(rejected: rejectedAccessToken);
        if (!await scopeCurrent() || !_sharingAttemptCurrent(attemptId)) {
          return SharingOwnerLogin.stale;
        }
        if (token.status == CommunityTokenStatus.ok) {
          if (!active()) return SharingOwnerLogin.stale;
          var refreshed = await _readSession();
          if (!_sameLogin(existing, refreshed) ||
              refreshed?.accessToken != token.accessToken) {
            return SharingOwnerLogin.stale;
          }
          if (refreshed?.kakaoId == null) {
            await currentKakaoId();
            refreshed = await _readSession();
          }
          if (!await scopeCurrent() ||
              !active() ||
              !_sameLogin(existing, refreshed) ||
              refreshed?.accessToken != token.accessToken) {
            return SharingOwnerLogin.stale;
          }
          if (refreshed?.kakaoId == memberId) {
            _emitBaseSession(refreshed, claimDeviceOnConnect: false);
            return SharingOwnerLogin.reused;
          }
        }
        if (token.status == CommunityTokenStatus.temporarilyUnavailable) {
          return SharingOwnerLogin.unavailable;
        }
        final retired = await _readSession();
        if (!active()) {
          // Only the expected same-session refresh retirement lets this
          // attempt continue directly with the accepted Kakao credentials.
          if (token.status != CommunityTokenStatus.reauthRequired ||
              _accountIdentityRevision != revision + 1 ||
              retired == null ||
              !retired.reauthRequired ||
              !_sameLogin(existing, retired)) {
            return SharingOwnerLogin.stale;
          }
          revision++;
        }
        existing = retired;
      }

      final ownerRevision = DirectKakaoOwner.lastVerifySeq;
      bool exchangeCurrent() =>
          active() && DirectKakaoOwner.lastVerifySeq == ownerRevision;
      final credential = await localOwner.acceptedCredential(memberId);
      if (!await scopeCurrent() || !exchangeCurrent()) {
        return SharingOwnerLogin.stale;
      }
      if (credential == null) return SharingOwnerLogin.reauthRequired;
      if (!credential.hasExchangeTokens) return SharingOwnerLogin.rejected;
      if (!credential.expiresAt.isAfter(_now())) {
        return SharingOwnerLogin.reauthRequired;
      }
      final response = await _exchangeKakaoCredential(credential);
      if (response.statusCode != 200) {
        if (!exchangeCurrent()) return SharingOwnerLogin.stale;
        return response.statusCode == 429 || response.statusCode >= 500
            ? SharingOwnerLogin.unavailable
            : SharingOwnerLogin.rejected;
      }
      final tokens = _Tokens.parse(_body(response), _now());
      if (_isSameGoTrueSession(tokens, existing)) {
        return SharingOwnerLogin.rejected;
      }
      final outcome = await _offerVerifiedTokens(
        tokens,
        existing,
        current: exchangeCurrent,
        sharingAttempt: attemptId,
        expectedKakaoId: memberId,
        scopeCurrent: scopeCurrent,
      );
      offered = outcome == CommunityLinkOutcome.confirmRequired;
      return switch (outcome) {
        CommunityLinkOutcome.confirmRequired => SharingOwnerLogin.candidate,
        CommunityLinkOutcome.ignoredNoPending => SharingOwnerLogin.stale,
        _ => SharingOwnerLogin.rejected,
      };
    } on SharingKakaoIdentityMismatch {
      return SharingOwnerLogin.wrongOwner;
    } on AuthFenceWait {
      return SharingOwnerLogin.unavailable;
    } on CommunityKakaoIdUnavailable {
      return SharingOwnerLogin.unavailable;
    } on http.ClientException {
      return SharingOwnerLogin.unavailable;
    } on TimeoutException {
      return SharingOwnerLogin.unavailable;
    } on FormatException {
      return SharingOwnerLogin.rejected;
    } finally {
      if (!offered) _forgetSharingAttempt(attemptId);
    }
  }

  Future<http.Response> _exchangeKakaoCredential(KakaoOwnerCredential credential) =>
      _post(config.authUri('token', {'grant_type': 'id_token'}), {
        'provider': 'kakao',
        'id_token': credential.idToken,
        'access_token': credential.accessToken,
        'nonce': credential.nonce,
      });

  SharingRecoveryCandidate? _recoveryCandidate;
  bool _recoveryPreparing = false;

  /// The persisted connection shape written by the gate.
  static Map<String, Object?>? parseStoredConnection(String raw) {
    final value = jsonDecode(raw);
    if (!reconfirmationKeys(value, {
          'v', 'connection_id', 'dataset_key', 'writer_epoch',
          'project_namespace', 'connection_secret',
        }) ||
        value is! Map<String, Object?> ||
        value['v'] != 1 ||
        value['connection_id'] is! String ||
        value['dataset_key'] is! String ||
        value['writer_epoch'] is! int ||
        value['project_namespace'] is! String ||
        value['connection_secret'] is! String ||
        (value['connection_secret'] as String).trim().isEmpty) {
      return null;
    }
    return value;
  }

  /// Validate the writer's stored session without restoring or refreshing it.
  /// An expired access token with a retained refresh token is an active session.
  static bool storedSessionNeedsReauthentication(String raw) {
    final value = jsonDecode(raw);
    final session = _StoredSession.decode(raw);
    if (value is! Map<String, Object?> ||
        session == null ||
        !value.keys.every(const {
          'v', 'access_token', 'refresh_token', 'expires_at', 'user_id',
          'login_instance', 'display_name', 'has_email', 'connected_at',
          'state', 'kakao_id',
        }.contains) ||
        ['login_instance', 'kakao_id'].any((key) =>
            value.containsKey(key) &&
              (value[key] is! String || (value[key] as String).isEmpty)) ||
        value['v'] is! int ||
        value['v'] != 1 ||
        session.userId.isEmpty ||
        value['expires_at'] is! int ||
        (value['expires_at'] as int) < 0 ||
        value['access_token'] is! String ||
        value['refresh_token'] is! String ||
        value['display_name'] is! String ||
        value['has_email'] is! bool ||
        !value.containsKey('connected_at') ||
        (value['connected_at'] != null && session.connectedAt == null)) {
      throw const FormatException('sharing_restart_session');
    }
    return switch (value['state']) {
      'active' when session.isActive && session.accessToken.isNotEmpty &&
          (value['expires_at'] as int) > 0 => false,
      'reauth_required' when session.accessToken.isEmpty &&
          session.refreshToken.isEmpty && value['expires_at'] == 0 => true,
      _ => throw const FormatException('sharing_restart_session_state'),
    };
  }

  /// V4 observes the login slot without expiring, restoring, or deleting it.
  static void validateStoredPendingLogin(String raw) {
    final row = jsonDecode(raw);
    if (_PendingLogin.decode(raw, strict: true) == null ||
        row is! Map ||
        !row.keys.every(const {
          'v', 'attempt_id', 'verifier', 'started_at', 'sharing_setup',
        }.contains)) {
      throw const FormatException('sharing_restart_pending_login');
    }
  }

  static bool isConsumedCallbackFingerprint(String raw) =>
      RegExp(r'^[0-9a-f]{64}$').hasMatch(raw);

  Future<({
    LegacyOwnerLogin login, String connectionId, String dataset, int epoch,
    String project, String storageDigest, String? consentGrant,
  })?> readPostBindReapprovalSession({bool checkPending = false}) async {
    final revision = accountIdentityRevision;
    final entries = await _storage.readAll();
    final raw = entries['community_connection_v1'];
    final login = LegacyOwnerLogin.read(entries[sessionKey], config);
    if (login == null || login.tag == null || login.sessionId == null ||
        raw == null ||
        (checkPending && DirectKakaoOwner.hasPreparedMarker(entries)) ||
        const {
          pendingLoginKey, 'community_kakao_unlink_probe_v1',
          'community_writer_registration_block_v1',
        }.any(entries.containsKey)) {
      return null;
    }
    final inspection = await inspectSharedSessionForOwnerChange();
    if (inspection.identityPending ||
        !const {SharedSessionKind.usable, SharedSessionKind.expired}.contains(inspection.kind) ||
        revision != accountIdentityRevision ||
        inspection.loginInstance != login.tag ||
        inspection.ownerId != login.owner ||
        inspection.kakaoMemberId != login.member ||
        inspection.projectNamespace != login.project ||
        entries[sessionKey] != await _storage.read(key: sessionKey) ||
        raw != await _storage.read(key: 'community_connection_v1')) {
      return null;
    }
    final consentKey = 'community_consent_history_v1:${normalContributor(login.owner)}';
    final rawConsent = entries[consentKey];
    final consent = jsonDecode(rawConsent ?? 'null');
    if (consent is! Map ||
        consent['local_revoke'] == true ||
        consent['suspended'] == true ||
        consent['consent_state'] == 'revoked' ||
        rawConsent != await _storage.read(key: consentKey) ||
        revision != accountIdentityRevision) {
      return null;
    }
    final g1 = consent['last_g1'];
    final activeConsent =
        (consent['local_revoke'] == null || consent['local_revoke'] is bool) &&
        (consent['suspended'] == null || consent['suspended'] is bool) &&
        (consent['consent_state'] == 'active' ||
            (!consent.containsKey('consent_state') && g1 is Map &&
                g1['member'] == login.member && g1['seeded'] != true));
    final connection = parseStoredConnection(raw);
    if (connection == null) return null;
    return (
      login: login, connectionId: connection['connection_id'] as String,
      dataset: connection['dataset_key'] as String,
      epoch: connection['writer_epoch'] as int,
      project: connection['project_namespace'] as String,
      storageDigest: reconfirmationDigest('reapproval_storage', [raw, rawConsent]),
      consentGrant: activeConsent && consent['grant_id'] is String &&
          (g1 is! Map || g1['dataset'] == null || g1['dataset'] == connection['dataset_key'])
          ? consent['grant_id'] as String : null,
    );
  }

  Future<bool> matchesReapprovalStorage(
    String owner, String digest, {bool checkPending = false}
  ) async {
    final entries = await _storage.readAll();
    if (checkPending && (DirectKakaoOwner.hasPreparedMarker(entries) || const {
      pendingLoginKey, 'community_kakao_unlink_probe_v1',
      'community_writer_registration_block_v1',
    }.any(entries.containsKey))) {
      return false;
    }
    return reconfirmationDigest('reapproval_storage', [
      entries['community_connection_v1'],
      entries['community_consent_history_v1:${normalContributor(owner)}'],
    ]) == digest;
  }

  /// Verify the existing untagged session without installing a new login.
  /// Authorizes exactly one scoped read, plus a single same-session refresh
  /// when the stored bearer is expiring or the user lookup rejects it.
  Future<ReconfirmationAuthProof> readReconfirmationStatus({
    required LegacyOwnerLogin login,
    KakaoOwnerCandidate? direct,
    ReconfirmationExecution? existingApproval,
    PostBindReapproval? postBindApproval,
    required ReconfirmationBinding binding,
    required Future<bool> Function() current,
    void Function(Future<http.Response>)? onActualRequest,
    DateTime Function()? now,
  }) async {
    final verifiedPrincipal = direct != null
        ? existingApproval == null && postBindApproval == null && login.tag == null &&
            direct.credential.memberId == login.member
        : postBindApproval != null
            ? existingApproval == null && identical(postBindApproval.auth, this) &&
                postBindApproval.permits(login, binding)
            : existingApproval?.permits(login, binding) == true;
    if (!verifiedPrincipal ||
        binding.owner != login.owner) {
      throw const AuthFenceWait('reconfirmation_session_changed');
    }
    final reader = ReconfirmationStatusReader(
      origin: config.supabaseUrl,
      publicKey: config.publishableKey,
      client: _client,
      timeout: _timeout,
      onActualRequest: onActualRequest,
      now: now,
    );
    return _withVerifiedRecoverySession(
      login: login,
      current: () async =>
          await current() && (direct == null || await direct.isCurrent()),
      onActualRequest: onActualRequest,
      read: (bearer, expiry, proofCurrent) async {
        final result = await reader.read(
          bearer: bearer, binding: binding, current: proofCurrent,
        );
        return (status: result, expiresAt: expiry, sessionCurrent: proofCurrent);
      },
    );
  }

  /// Check an existing login without opening regular bootstrap or issuing a
  /// sharing capability. Stable and untagged callers both came through the
  /// guarded local source read. Supabase verifies the bearer and Kakao owner.
  Future<AccountChangeCheck> checkPendingOfficialChange({
    required PendingAccountChangeIntake intake,
    required String username,
    required String operationId,
    required KakaoOwnerCandidate direct,
    required Future<bool> Function() current,
    void Function(Future<http.Response>)? onActualRequest,
  }) async {
    final login = intake.login;
    if (direct.credential.memberId != login.member || login.sessionId == null) {
      throw const AuthFenceWait('account_change_session_changed');
    }
    final request = intake.source.request(
      operationId, datasetKeyForOfficialId(username),
    );
    final proof = AccountChangeSessionProof(
      ownerId: login.owner, sessionId: login.sessionId!,
    );
    final account = CommunityAccountClient(
      supabaseUrl: config.supabaseUrl,
      publishableKey: config.publishableKey,
      client: _client,
      timeout: _timeout,
      onActualRequest: onActualRequest,
    );
    return _withVerifiedRecoverySession(
      login: login,
      current: () async => await current() && await direct.isCurrent(),
      onActualRequest: onActualRequest,
      read: (bearer, _, proofCurrent) => account.checkAccountChange(
        accessToken: bearer, request: request, current: proofCurrent,
        session: proof, observations: intake.source.observations,
      ),
    );
  }

  Future<String?> readOfficialChangeConnectionDigest(
    AccountChangeRequest request,
  ) async {
    final raw = await _storage.read(key: 'community_connection_v1');
    if (raw == null) return null;
    final row = jsonDecode(raw);
    if (row is! Map) throw const FormatException('account_change_connection');
    for (final previous in request.previous) {
      if (row['dataset_key'] == previous.datasetKey &&
          row['connection_id'] == previous.connectionId) {
        final namespace = row['project_namespace'];
        final epoch = row['writer_epoch'];
        final secret = row['connection_secret'];
        if ((namespace != null && namespace != projectNamespace(config.supabaseUrl)) ||
            epoch is! int || epoch <= 0 || secret is! String || secret.isEmpty) {
          throw const FormatException('account_change_connection');
        }
        return reconfirmationDigest('official_change_old_secret', raw);
      }
    }
    if (row['dataset_key'] == request.currentDataset) return null;
    throw const FormatException('account_change_connection');
  }

  Future<void> removeCompletedOfficialChangeSecret(
    OfficialAccountChangeCompletion progress, {
    required Future<bool> Function() current,
  }) => _sessionLatch.run(() async {
    if (progress.phase != OfficialAccountCompletionPhase.applied ||
        !await progress.verify() || !await current()) {
      throw const AuthFenceWait('account_change_stale');
    }
    final login = await readExistingAccountChangeLogin();
    if (login == null ||
        SameAccountResolution.loginDigest(login) != progress.source['session']) {
      throw const AuthFenceWait('account_change_session_changed');
    }
    final expected = progress.source['secret'];
    if (expected == null) return;
    const key = 'community_connection_v1';
    final existing = await _storage.read(key: key);
    if (existing != null &&
        reconfirmationDigest('official_change_old_secret', existing) == expected &&
        await current()) {
      await _storage.delete(key: key);
    }
  });

  Future<AccountChangeReceipt> finishPendingOfficialChange({
    required PendingAccountChangeIntake intake,
    required AccountChangeReady verdict,
    required OfficialAccountChangeCompletion progress,
    required Future<bool> Function() current,
    void Function(Future<http.Response>)? onActualRequest,
  }) async {
    if (progress.phase != OfficialAccountCompletionPhase.prepared ||
        progress.source['session'] != SameAccountResolution.loginDigest(intake.login) ||
        progress.pendingDigest != intake.source.digest ||
        !progress.matchesConfirmation(verdict) || !await progress.verify()) {
      throw const AuthFenceWait('account_change_stale');
    }
    final account = CommunityAccountClient(
      supabaseUrl: config.supabaseUrl,
      publishableKey: config.publishableKey,
      client: _client, timeout: _timeout, onActualRequest: onActualRequest,
    );
    return _withVerifiedRecoverySession(
      login: intake.login, current: current, onActualRequest: onActualRequest,
      retryOperation: false,
      read: (bearer, _, proofCurrent) => account.finishAccountChange(
        accessToken: bearer, confirmation: verdict,
        current: proofCurrent,
      ),
    );
  }

  Future<String> submitOfficialChangeInquiry({
    required LegacyOwnerLogin login,
    required AccountChangeRequest request,
    required AccountChangeInquiryReason reason,
    required KakaoOwnerCandidate direct,
    required Future<bool> Function() current,
  }) {
    if (direct.credential.memberId != login.member) {
      throw const AuthFenceWait('account_change_session_changed');
    }
    final account = CommunityAccountClient(
      supabaseUrl: config.supabaseUrl,
      publishableKey: config.publishableKey,
      client: _client,
      timeout: _timeout,
    );
    return _withVerifiedRecoverySession(
      login: login,
      current: () async => await current() && await direct.isCurrent(),
      retryOperation: false,
      read: (bearer, _, proofCurrent) => account.inquireAccountChange(
        accessToken: bearer, request: request, reason: reason,
        current: proofCurrent,
      ),
    );
  }

  Future<T> _withVerifiedRecoverySession<T>({
    required LegacyOwnerLogin login,
    required Future<bool> Function() current,
    required Future<T> Function(
      String bearer, DateTime expiry, Future<bool> Function() proofCurrent,
    ) read,
    void Function(Future<http.Response>)? onActualRequest,
    bool retryOperation = true,
  }) async {
    bool matches(String? raw) {
      final observed = LegacyOwnerLogin.read(raw, config);
      return observed != null && login.sessionId != null &&
          observed.sessionId == login.sessionId &&
          observed.tag == login.tag && observed.owner == login.owner &&
          observed.connectedAt == login.connectedAt &&
          observed.member == login.member && observed.project == login.project;
    }

    Future<bool> sameScope() async =>
        await current() &&
        matches(await _storage.read(key: sessionKey));
    const changed = AuthFenceWait('reconfirmation_session_changed');
    if (!await sameScope()) throw changed;
    var refreshed = false;
    Future<void> refresh(String? rejected) async {
      if (refreshed) throw changed;
      refreshed = true;
      final result = await _sessionLatch.run(() => _refreshLock(() async {
        if (!await sameScope()) throw changed;
        return _refreshLocked(
          rejected, reconfirmation: matches, onActual: onActualRequest,
          current: sameScope,
        );
      }));
      if (result.status != CommunityTokenStatus.ok || !await sameScope()) {
        throw const CommunityKakaoIdUnavailable();
      }
    }

    Future<_StoredSession> readMatching() async {
      final raw = await _storage.read(key: sessionKey);
      if (raw == null || !matches(raw)) throw changed;
      return _StoredSession.decode(raw) ?? (throw changed);
    }
    final initial = await readMatching();
    final expiry = _reconfirmationExpiry(initial);
    if (expiry == null || expiry.difference(_now()) <= refreshMargin) {
      await refresh(initial.accessToken);
    }
    while (true) {
      final session = await readMatching();
      final bearer = session.accessToken;
      final expiry = _reconfirmationExpiry(session);
      if (expiry == null || !expiry.isAfter(_now())) throw changed;
      // Both requests send the same verified bearer. A same-session rotation
      // can neither extend its proof deadline nor replace the request bearer.
      Future<bool> proofCurrent() async {
        if (!await current()) {
          return false;
        }
        final raw = await _storage.read(key: sessionKey);
        if (raw == null || !matches(raw)) return false;
        final session = _StoredSession.decode(raw);
        final currentExpiry = session == null ? null : _reconfirmationExpiry(session);
        return currentExpiry != null && currentExpiry.isAfter(_now()) &&
            expiry.isAfter(_now()) && await current();
      }
      final response = await _viaEgress(
        'GET', config.authUri('user'), const {}, bearer,
        current: proofCurrent, onActual: onActualRequest, followRedirects: false,
      );
      if (response.statusCode == 401 && !refreshed) {
        await refresh(bearer);
        continue;
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw const ReconfirmationStatusRejected(ReconfirmationStatusFailure.account);
      }
      if (response.statusCode != 200) {
        throw const CommunityKakaoIdUnavailable();
      }
      final verified = _User.parse(_body(response), expectedKakaoId: login.member);
      if (verified.id != login.owner || verified.kakaoId != login.member) {
        throw const ReconfirmationStatusRejected(ReconfirmationStatusFailure.account);
      }
      if (!await proofCurrent()) throw changed;
      try {
        return await read(bearer, expiry, proofCurrent);
      } on CommunityAccountError catch (error) {
        if (error.httpStatus != 401 || refreshed || !retryOperation) rethrow;
        await refresh(bearer);
      }
    }
  }

  Future<LegacyOwnerLogin?> readExistingAccountChangeLogin() async =>
      LegacyOwnerLogin.read(await _storage.read(key: sessionKey), config);

  Future<bool> matchesReconfirmationSession(ReconfirmationRecord record) async {
    final login = LegacyOwnerLogin.read(await _storage.read(key: sessionKey), config);
    return login != null && login.tag != null && login.sessionId != null &&
        record.subject['login'] == reconfirmationDigest('login', [
          login.owner, login.member, login.connectedAt, null, login.project, login.sessionId,
        ]);
  }

  static DateTime? _reconfirmationExpiry(_StoredSession session) {
    try {
      final claims = jsonDecode(utf8.decode(base64Url.decode(
        base64Url.normalize(session.accessToken.split('.')[1]),
      )));
      final exp = claims is Map ? claims['exp'] : null;
      if (exp is! int || exp <= 0 || exp > 8640000000000) return null;
      final jwtExpiry = DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true);
      return jwtExpiry.isBefore(session.expiresAt) ? jwtExpiry : session.expiresAt;
    } on FormatException {
      return null;
    }
  }

  Future<SharingRecoveryCandidate?> prepareSharingRecovery({
    required KakaoOwnerCandidate direct,
    required bool Function() screen,
    required bool Function() current,
  }) async {
    if (_recoveryPreparing || _recoveryCandidate != null ||
        !screen() || !current() || !config.isConfigured) {
      return null;
    }
    _recoveryPreparing = true;
    final revision = _accountIdentityRevision;
    bool active() => screen() && current() && _accountIdentityRevision == revision;
    try {
      final credential = direct.credential;
      if (!await direct.isCurrent() || !active() ||
          !credential.hasExchangeTokens || !credential.expiresAt.isAfter(_now())) {
        return null;
      }
      final existing = await _readSession();
      if (!active()) return null;
      final res = await _exchangeKakaoCredential(credential);
      if (res.statusCode != 200) {
        throw CommunityAccountError(
          code: res.statusCode == 429 ? 'rate_limited' : 'kakao_required',
          message: '카카오 계정을 확인하지 못했어요. 다시 로그인해 주세요.',
          httpStatus: res.statusCode,
        );
      }
      final tokens = _Tokens.parse(_body(res), _now());
      if (_hasForeignAccessIssuer(tokens.access) || _isSameGoTrueSession(tokens, existing)) {
        return null;
      }
      try {
        if (!active()) {
          await _logoutLocal(tokens.access);
          return null;
        }
        final user = await _verifiedUser(tokens, expectedKakaoId: credential.memberId);
        if (!await direct.isCurrent() || !active()) {
          await _logoutLocal(tokens.access);
          return null;
        }
        return _recoveryCandidate = SharingRecoveryCandidate._(
          _CandidateSession(tokens, user), screen, active, credential.reference,
        );
      } catch (_) {
        await _logoutLocal(tokens.access);
        rethrow;
      }
    } finally {
      _recoveryPreparing = false;
    }
  }

  bool isSharingRecoveryCurrent(SharingRecoveryCandidate candidate) =>
      identical(_recoveryCandidate, candidate) && candidate._scopeCurrent() &&
      candidate._verified.tokens.expiresAt.isAfter(_now());

  Future<CommunityBindingCheck> recheckSharingRecovery({
    required SharingRecoveryCandidate candidate,
    required CommunityAccountClient client,
    required String datasetKey,
    required String expectedBindingRevision,
  }) async {
    if (!isSharingRecoveryCurrent(candidate)) {
      throw const AuthFenceWait('sharing_scope_changed');
    }
    final result = await client.bindingCheck(
      accessToken: candidate._verified.tokens.access,
      datasetKey: datasetKey,
      expectedBindingRevision: expectedBindingRevision,
    );
    if (!isSharingRecoveryCurrent(candidate)) {
      throw const AuthFenceWait('sharing_scope_changed');
    }
    return result;
  }

  Future<void> cancelSharingRecovery(bool Function() owner) async {
    final candidate = _recoveryCandidate;
    if (candidate == null || !identical(candidate._screen, owner)) return;
    _recoveryCandidate = null;
    await _logoutLocal(candidate._verified.tokens.access);
  }

  /// Publish to the existing sharing candidate lane only after the DB and
  /// accepted credential are demonstrably the committed B.
  Future<CommunityCandidate?> promoteSharingRecovery({
    required SharingRecoveryCandidate candidate,
    required DirectKakaoOwner localOwner,
    required Future<bool> Function() committedOwnerCurrent,
  }) async {
    if (!isSharingRecoveryCurrent(candidate) || !await committedOwnerCurrent()) {
      return null;
    }
    final accepted = await localOwner.acceptedCredential(candidate.kakaoMember);
    final existing = await _readSession();
    if (accepted?.reference != candidate._credentialReference ||
        !await committedOwnerCurrent() ||
        !isSharingRecoveryCurrent(candidate)) {
      return null;
    }
    final owner = candidate._screen;
    final a = sharingSetupCandidate(owner);
    final discarded = a == null ? null : _currentSharingCandidate(a);
    if (_candidate != null && discarded == null) return null;
    final attempt = CommunityPkce.randomToken(16, _random);
    _sharingLogin = (attemptId: attempt, owner: owner);
    _recoveryCandidate = null;
    final offered = _publishCandidate(candidate._verified, existing, attempt);
    if (discarded != null) await _logoutLocal(discarded.tokens.access);
    return offered;
  }

  Future<CommunityStartOutcome> _startLogin({required bool switchAccount}) async {
    if (!config.isConfigured) {
      await _emitBase();
      return CommunityStartOutcome.unconfigured;
    }
    // Browser launch bypasses the HTTP client; honor the same observed outage.
    // With no recorded outage, OAuth keeps its normal immediate start.
    if (await CloudAvailability.shared?.coolingDown() ?? false) {
      await _emitBase(notice: '서버 연결이 늦어지고 있어요. 위쪽 안내에 나온 재확인 시간까지 기다려 주세요.');
      return CommunityStartOutcome.coolingDown;
    }
    final verifier = CommunityPkce.generateVerifier(_random);
    final pending = _PendingLogin(
      attemptId: CommunityPkce.randomToken(16, _random),
      verifier: verifier,
      startedAt: _now(),
    );
    await _updatePendingLogin(() => _storage.write(key: pendingLoginKey, value: pending.encode()));
    final url = buildAuthorizeUri(
      CommunityPkce.challengeFor(verifier),
      switchAccount: switchAccount,
    );
    final session = await _readSession();
    _emit(CommunityAccountPhase.awaitingBrowser, account: session?.info);
    var launched = false;
    try {
      launched = await _launcher(url);
    } catch (_) {
      launched = false;
    }
    if (!launched) {
      if (await _removePendingLogin(pending.attemptId)) {
        await _emitBase(notice: '브라우저를 열지 못했어요. 다시 시도해 주세요.');
      }
      return CommunityStartOutcome.launchFailed;
    }
    return CommunityStartOutcome.launched;
  }

  Uri buildAuthorizeUri(String challenge, {bool switchAccount = false}) =>
      config.authUri('authorize', {
        'provider': 'kakao',
        'redirect_to': CommunityAuthConfig.redirectUri,
        'code_challenge': challenge,
        'code_challenge_method': 's256',
        if (switchAccount) 'prompt': 'login',
      });

  ({String attemptId, bool Function() owner})? _sharingLogin;

  bool _sharingAttemptCurrent(String attemptId) {
    final attempt = _sharingLogin;
    return attempt != null && attempt.attemptId == attemptId && attempt.owner();
  }

  void _forgetSharingAttempt(String attemptId) {
    if (_sharingLogin?.attemptId == attemptId) _sharingLogin = null;
  }

  Future<void>? _pendingLoginWrites;

  // Compare the request ID and remove it in the same turn as other writes to
  // the pending slot, so disposing an old screen cannot delete a new attempt.
  Future<T> _updatePendingLogin<T>(Future<T> Function() action) {
    final previous = _pendingLoginWrites;
    final result = previous == null
        ? Future<T>.sync(action)
        : previous.then((_) => action());
    late final Future<void> tail;
    tail = result
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() {
          if (identical(_pendingLoginWrites, tail)) _pendingLoginWrites = null;
        });
    _pendingLoginWrites = tail;
    return result;
  }

  Future<bool> _removePendingLogin(String attemptId) =>
      _updatePendingLogin(() async {
        if ((await _readPending())?.attemptId != attemptId) return false;
        await _storage.delete(key: pendingLoginKey);
        return true;
      });

  /// 브라우저에서 돌아오지 않은 로그인을 버린다.
  Future<void> cancelPendingLogin() async {
    ++_accountIdentityRevision;
    await _updatePendingLogin(() => _storage.delete(key: pendingLoginKey));
    await _emitBase();
  }

  // ── 복귀 링크 ──────────────────────────────────────────────

  /// 복귀 링크 처리. 같은 링크가 두 번(onNewIntent + 콜드 스타트, 중복 전달) 와도 교환은 한 번만 한다.
  Future<CommunityLinkOutcome> handleCallbackLink(String link) {
    final cb = CommunityCallback.parse(link);
    if (cb.kind == CommunityCallbackKind.notOurs) {
      return Future.value(CommunityLinkOutcome.notOurs);
    }
    if (_linkInFlight != null) {
      return Future.value(CommunityLinkOutcome.ignoredDuplicate);
    }
    final future = _handleCallback(cb);
    _linkInFlight = future;
    return future.whenComplete(() {
      if (identical(_linkInFlight, future)) _linkInFlight = null;
    });
  }

  Future<CommunityLinkOutcome> _handleCallback(CommunityCallback cb) async {
    final revision = _accountIdentityRevision;
    final fingerprint = sha256
        .convert(utf8.encode('${cb.kind.name}|${cb.code ?? cb.errorCode}'))
        .toString();
    // 이미 소비한 링크는 대기 로그인이 새로 있어도 다시 쓰지 않는다(재전달·최근 앱 복원).
    if (await _storage.read(key: consumedCallbackKey) == fingerprint) {
      return CommunityLinkOutcome.ignoredDuplicate;
    }
    final pending = await _readPending();
    if (revision != _accountIdentityRevision) {
      return CommunityLinkOutcome.ignoredNoPending;
    }
    if (pending == null) {
      await _emitBase(notice: '진행 중인 로그인이 없어요. 로그인을 다시 시작해 주세요.');
      return CommunityLinkOutcome.ignoredNoPending;
    }
    if (pending.legacySharing) {
      await _removePendingLogin(pending.attemptId);
      return CommunityLinkOutcome.ignoredNoPending;
    }
    if (_isPendingExpired(pending)) {
      if (!await _removePendingLogin(pending.attemptId)) {
        return CommunityLinkOutcome.ignoredNoPending;
      }
      await _emitBase(notice: '로그인 시간이 지났어요. 로그인을 다시 시작해 주세요.');
      return CommunityLinkOutcome.ignoredExpired;
    }
    // 교환 전에 대기 로그인을 소비한다 — 이후 어떤 경로로 같은 링크가 와도 다시 교환하지 않는다.
    final consumed = await _updatePendingLogin(() async {
      if (revision != _accountIdentityRevision ||
          (await _readPending())?.attemptId != pending.attemptId) {
        return false;
      }
      await _storage.write(key: consumedCallbackKey, value: fingerprint);
      await _storage.delete(key: pendingLoginKey);
      return true;
    });
    if (!consumed) return CommunityLinkOutcome.ignoredNoPending;
    bool current() => revision == _accountIdentityRevision;
    if (!current()) return CommunityLinkOutcome.ignoredNoPending;

    switch (cb.kind) {
      case CommunityCallbackKind.cancelled:
          await _emitBase(notice: '카카오 로그인을 취소했어요.');
        return CommunityLinkOutcome.cancelled;
      case CommunityCallbackKind.error:
      case CommunityCallbackKind.notOurs:
          await _emitBase(notice: '카카오 로그인을 마치지 못했어요. 로그인을 다시 시작해 주세요.');
        return CommunityLinkOutcome.failed;
      case CommunityCallbackKind.code:
        break;
    }

    final existing = await _readSession();
    if (!current()) return CommunityLinkOutcome.ignoredNoPending;
    _emit(CommunityAccountPhase.exchanging, account: existing?.info);

    final _Tokens tokens;
    try {
      final res = await _post(config.authUri('token', {'grant_type': 'pkce'}), {
        'auth_code': cb.code,
        'code_verifier': pending.verifier,
      });
      if (res.statusCode != 200) {
        if (!current()) return CommunityLinkOutcome.ignoredNoPending;
          final code = _errorCode(res);
        final expired =
            code == 'flow_state_expired' ||
            code == 'flow_state_not_found' ||
            code == 'bad_code_verifier';
        await _emitBase(
          notice: expired
              ? '로그인 확인 시간이 지났거나 이미 쓴 요청이에요. 로그인을 다시 시작해 주세요.'
              : '로그인을 마치지 못했어요. 로그인을 다시 시작해 주세요.',
        );
        return CommunityLinkOutcome.failed;
      }
      tokens = _Tokens.parse(_body(res), _now());
    } catch (_) {
      // 네트워크 오류로 교환 결과를 모름 — 같은 코드를 다시 교환하지 않는다.
      if (!current()) return CommunityLinkOutcome.ignoredNoPending;
      await _emitBase(notice: '네트워크 문제로 로그인을 마치지 못했어요. 로그인을 다시 시작해 주세요.');
      return CommunityLinkOutcome.failed;
    }

    if (!current()) {
      await _logoutLocal(tokens.access);
      return CommunityLinkOutcome.ignoredNoPending;
    }
    return _offerVerifiedTokens(tokens, existing, current: current);
  }

  /// Provider-neutral completion of a token exchange. Always verifies /user and
  /// preserves the normal candidate-confirmation step; it never grants consent.
  Future<CommunityLinkOutcome> offerAuthenticationTokens(
    Map<String, dynamic> response,
  ) async {
    if (!config.isConfigured) return CommunityLinkOutcome.failed;
    final existing = await _readSession();
    _emit(CommunityAccountPhase.exchanging, account: existing?.info);
    try {
      return await _offerVerifiedTokens(
        _Tokens.parse(jsonEncode(response), _now()),
        existing,
      );
    } catch (_) {
      await _emitBase(notice: '계정 정보를 확인하지 못했어요. 다시 로그인해 주세요.');
      return CommunityLinkOutcome.failed;
    }
  }

  Future<CommunityLinkOutcome> _offerVerifiedTokens(
    _Tokens tokens,
    _StoredSession? existing, {
    bool Function()? current,
    String? sharingAttempt,
    String? expectedKakaoId,
    Future<bool> Function()? scopeCurrent,
  }) async {
    if (_hasForeignAccessIssuer(tokens.access)) {
      if (expectedKakaoId == null) {
        await _emitBase(notice: '지금 연결한 서버에서 받은 로그인 정보가 아니에요.');
      }
      return CommunityLinkOutcome.failed;
    }
    final _User user;
    try {
      if (current?.call() == false) {
        await _logoutLocal(tokens.access);
        return CommunityLinkOutcome.ignoredNoPending;
      }
      user = await _verifiedUser(tokens, expectedKakaoId: expectedKakaoId);
      if (await scopeCurrent?.call() == false || current?.call() == false) {
        await _logoutLocal(tokens.access);
        return CommunityLinkOutcome.ignoredNoPending;
      }
    } catch (error) {
      await _logoutLocal(tokens.access);
      if (current?.call() == false) {
        return CommunityLinkOutcome.ignoredNoPending;
      }
      if (expectedKakaoId != null) {
        if (error is FormatException) return CommunityLinkOutcome.failed;
        rethrow;
      }
      await _emitBase(notice: '계정 정보를 확인하지 못했어요. 로그인을 다시 시작해 주세요.');
      return CommunityLinkOutcome.failed;
    }

    if (current?.call() == false) {
      await _logoutLocal(tokens.access);
      return CommunityLinkOutcome.ignoredNoPending;
    }
    _publishCandidate(_CandidateSession(tokens, user), existing, sharingAttempt);
    return CommunityLinkOutcome.confirmRequired;
  }

  Future<_User> _verifiedUser(_Tokens tokens, {String? expectedKakaoId}) async {
    final res = await _get(config.authUri('user'), bearer: tokens.access);
    if (res.statusCode != 200) {
      if (expectedKakaoId != null && (res.statusCode == 429 || res.statusCode >= 500)) {
        throw const CommunityKakaoIdUnavailable();
      }
      throw const FormatException('user');
    }
    return _User.parse(_body(res), expectedKakaoId: expectedKakaoId);
  }

  CommunityCandidate _publishCandidate(
    _CandidateSession pending,
    _StoredSession? existing,
    String? sharingAttempt,
  ) {
    _candidate = pending;
    final user = pending.user;
    // A deleted server account (Kakao unlink, D282-1) comes back with a new
    // user id for the SAME Kakao member: that is not an account change. Only
    // two readable, equal member numbers count as the same person; an unknown
    // number on either side keeps the warning.
    final existingMember = existing?.kakaoId;
    final sameMember =
        existingMember != null &&
        existingMember.isNotEmpty &&
        existingMember == user.kakaoId;
    final different =
        existing != null &&
        existing.userId.isNotEmpty &&
        existing.userId != user.id &&
        !sameMember;
    final candidate = CommunityCandidate(
      displayName: user.displayName,
      hasEmail: user.hasEmail,
      isDifferentAccount: different,
      kakaoId: user.kakaoId,
      sharingAttemptId: sharingAttempt,
    );
    _emit(
      CommunityAccountPhase.confirmRequired,
      account: existing?.info,
      candidate: candidate,
    );
    return candidate;
  }

  _CandidateSession? _currentCandidate(CommunityCandidate candidate) =>
      identical(state.value.candidate, candidate) ? _candidate : null;

  _CandidateSession? _currentSharingCandidate(CommunityCandidate candidate) {
    final attemptId = candidate._sharingAttemptId;
    return attemptId != null && _sharingAttemptCurrent(attemptId)
        ? _currentCandidate(candidate)
        : null;
  }

  /// A verified login awaiting consent supplies only the sharing setup calls.
  /// It is not returned by any of the stored-session readers.
  String? sharingCandidateToken(CommunityCandidate candidate) {
    final pending = _currentSharingCandidate(candidate);
    if (pending == null || !pending.tokens.expiresAt.isAfter(_now())) {
      return null;
    }
    return pending.tokens.access;
  }

  ({String owner, String loginEpoch})? sharingCandidateIdentity(
    CommunityCandidate candidate,
  ) {
    final pending = _currentSharingCandidate(candidate);
    if (pending == null || !pending.tokens.expiresAt.isAfter(_now())) {
      return null;
    }
    return (owner: pending.user.id, loginEpoch: pending.loginInstance);
  }

  CommunityCandidate? sharingSetupCandidate(bool Function() owner) {
    final attempt = _sharingLogin;
    final visible = state.value.candidate;
    return attempt != null &&
            identical(attempt.owner, owner) &&
            owner() &&
            attempt.attemptId == visible?._sharingAttemptId
        ? visible
        : null;
  }

  Future<void> cancelSharingSetupLogin(bool Function() owner) async {
    final attempt = _sharingLogin;
    if (attempt == null || !identical(attempt.owner, owner)) return;
    _sharingLogin = null;
    final revision = _accountIdentityRevision;
    final before = state.value;
    final visible = before.candidate;
    _CandidateSession? discarded;
    if (visible != null && visible._sharingAttemptId == attempt.attemptId) {
      // The confirmation caller owns its error. Wait for its session write to
      // settle before logging out a token that might already have been saved.
      await _confirming?.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {},
      );
      discarded = _currentCandidate(visible);
      if (discarded != null) _candidate = null;
    }
    if (discarded != null) {
      final session = await _readSessionStrict();
      if (revision == _accountIdentityRevision &&
          (identical(state.value, before) ||
              identical(state.value.candidate, visible))) {
        // Discarding a candidate can restore the presentation of a known
        // session. It cannot settle an unfinished startup or synthesize logout.
        _emitBaseSession(session, publishGateSession: verifiedGateSession != null);
      }
    }
    if (discarded != null) await _logoutLocal(discarded.tokens.access);
  }

  /// Shares the original protected session-commit path with other login flows.
  Future<bool> confirmSharingCandidate(
    CommunityCandidate candidate, {
    required bool Function() owner,
    required bool Function() current,
  }) {
    bool inScope() =>
        identical(sharingSetupCandidate(owner), candidate) && current();
    if (_confirming != null || !inScope()) return Future.value(false);
    final attempt = _confirmCandidateOnce(
      expected: candidate,
      current: inScope,
    );
    _confirming = attempt;
    return attempt.whenComplete(() {
      if (identical(_confirming, attempt)) _confirming = null;
    });
  }

  Future<bool>? _confirming;

  /// "이 계정으로 연결" — 이때만 세션을 저장한다(한 키에 한 번 쓰기). 한 번에 하나만 실행한다.
  /// 저장에 성공한 뒤에만 후보를 지운다 — 실패하면 확인 화면을 유지해 다시 누를 수 있게 한다
  /// (서버 community_auth_service 의 영속 후보와 같은 동작, 서버 기술일지 2026-10-04 D2-05).
  Future<bool> confirmCandidate({CommunityCandidate? expected}) {
    final candidate = state.value.generalCandidate;
    if (candidate == null ||
        (expected != null && !identical(candidate, expected))) {
      return Future.value(false);
    }
    final running = _confirming;
    if (running != null) return running;
    final attempt = _confirmCandidateOnce(
      expected: candidate,
      current: () => identical(state.value.generalCandidate, candidate),
    );
    _confirming = attempt;
    return attempt.whenComplete(() {
      if (identical(_confirming, attempt)) _confirming = null;
    });
  }

  Future<bool> _confirmCandidateOnce({
    required CommunityCandidate expected,
    required bool Function() current,
  }) async {
    // 확인된 카카오 끊김의 로컬 정리가 도는 동안에는 새 세션을 저장하지 않는다.
    // 정리가 끝난 뒤(그 정리는 이 후보를 보고 세션 끊기를 멈춘다) 저장한다.
    final applying = _kakaoUnlinkApply;
    if (applying != null) await applying;
    _accountIdentityRevision++;
    final c = _candidate;
    if (c == null || !identical(_currentCandidate(expected), c) || !current()) {
      return false;
    }
    final _StoredSession? old;
    try {
      old = await _readSession();
      await _changeSession(c.change, () async {
        if (!current() || !identical(_candidate, c)) {
          throw const AuthFenceWait('auth_transition_cancelled');
        }
        await _storage.write(key: sessionKey, value: _sessionFor(c).encode());
      }, beforeBegin: () async => current() && identical(_candidate, c));
    } on AuthFenceWait {
      rethrow;
    } catch (_) {
      if (identical(_candidate, c)) {
        final cur = state.value;
        _emit(
          CommunityAccountPhase.confirmRequired,
          account: cur.account,
          candidate: cur.candidate,
          notice: '이 휴대폰에 계정을 저장하지 못했어요. 다시 눌러 주세요.',
        );
      }
      return false;
    }
    if (identical(_candidate, c)) _candidate = null;
    final sharingAttempt = expected._sharingAttemptId;
    if (sharingAttempt != null) _forgetSharingAttempt(sharingAttempt);
    if (old != null && old.accessToken.isNotEmpty) {
      // 바뀐 이전 세션은 이 기기에서만 로그아웃(best effort).
      unawaited(_logoutLocal(old.accessToken));
    }
    await _emitBase(
      notice: '카카오 계정을 연결했어요.',
      claimDeviceOnConnect: sharingAttempt == null,
    );
    return true;
  }

  _StoredSession _sessionFor(_CandidateSession c) => _StoredSession(
    accessToken: c.tokens.access,
    refreshToken: c.tokens.refresh,
    expiresAt: c.tokens.expiresAt,
    userId: c.user.id,
    loginInstance: c.loginInstance,
    displayName: c.user.displayName,
    hasEmail: c.user.hasEmail,
    connectedAt: _now(),
    reauthRequired: false,
    kakaoId: c.user.kakaoId,
  );

  /// "취소" — 새 세션을 `logout?scope=local` 로 닫고 버린다. 기존 연결은 그대로.
  /// 확정 저장이 진행 중이면 그 결과를 기다린다 — 저장 중인 토큰을 로그아웃시키지 않는다.
  Future<void> cancelCandidate({CommunityCandidate? expected}) async {
    final visible = state.value.generalCandidate;
    if (visible == null || (expected != null && !identical(visible, expected))) {
      return;
    }
    final confirming = _confirming;
    if (confirming != null && await confirming) return;
    if (!identical(state.value.generalCandidate, visible)) return;
    final c = _candidate;
    _candidate = null;
    if (c != null) await _logoutLocal(c.tokens.access);
    final old = await _readSessionStrict();
    if (identical(state.value.generalCandidate, visible)) {
      _emitBaseSession(
        old,
        notice: old == null ? '연결을 취소했어요.' : '연결을 취소했어요. 기존 연결은 그대로예요.',
        publishGateSession: verifiedGateSession != null,
      );
    }
  }

  // ── 세션 공급 ──────────────────────────────────────────────

  /// 네트워크 없이: 저장된 세션(연결됨 또는 재로그인 필요)의 카카오 회원번호. 모르면 null.
  Future<String?> sessionFingerprint() async {
    final id = await sessionUserId();
    if (id == null || id.isEmpty) return null;
    return sha256
        .convert(utf8.encode('sr-community-account|v1|$id'))
        .toString()
        .substring(0, 32);
  }

  Future<String?> sessionUserId() async => (await _readSession())?.userId;

  Future<String?> strictSessionFingerprint() async {
    final id = (await _readSessionStrict())?.userId;
    return id == null || id.isEmpty ? null : normalContributor(id);
  }

  /// Immutable owner/login-generation snapshot for a work log run; never exposes credentials.
  Future<({String owner, String loginEpoch})?> workLogIdentity() async {
    final session = await _readSession();
    if (session == null || session.userId.isEmpty) return null;
    return (
      owner: session.userId,
      loginEpoch: sha256
          .convert(
            utf8.encode(
              '${session.userId}|${session.connectedAt?.toUtc().toIso8601String() ?? 'legacy'}',
            ),
          )
          .toString(),
    );
  }

  static String? _jwtSessionId(String bearer) {
    try {
      final parts = bearer.split('.');
      if (parts.length != 3) return null;
      final payload = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      final session = payload is Map ? payload['session_id'] : null;
      return session is String && session.isNotEmpty ? session : null;
    } on FormatException {
      return null;
    }
  }

  static bool _sameLogin(_StoredSession first, _StoredSession? second) =>
      second != null &&
      first.userId == second.userId &&
      first.loginInstance == second.loginInstance;

  static bool _isSameGoTrueSession(_Tokens tokens, _StoredSession? settled) {
    if (settled == null) return false;
    final newSession = _jwtSessionId(tokens.access);
    return tokens.access == settled.accessToken ||
        tokens.refresh == settled.refreshToken ||
        (newSession != null &&
            newSession == _jwtSessionId(settled.accessToken));
  }

  /// Stable across JWT refreshes; never uses/logs the bearer itself as a key.
  Future<String?> uploadAttestationSessionIdentity() async {
    final s = await _readSession();
    if (s == null || s.loginInstance == null || !s.isActive) return null;
    final session = _jwtSessionId(s.accessToken);
    if (session == null) return null;
    return sha256
        .convert(utf8.encode('${s.loginInstance}|$session'))
        .toString();
  }

  /// 이 세션을 만든(로그인 확정) 시각. 철회 요청 뒤 새로 로그인한 세션을 구별하는 데 쓴다(PC `connected_at` 과 같은 뜻). 없으면 null.
  Future<String?> sessionConnectedAt() async =>
      (await _readSession())?.connectedAt?.toUtc().toIso8601String();

  Future<String?> sessionKakaoId() async => (await _readSession())?.kakaoId;
  Future<String?> strictSessionKakaoId() async => (await _readSessionStrict())?.kakaoId;

  /// One read, no token refresh, HTTP, retirement, or secure-storage writes.
  /// This identifies a local session; it is not a replacement for server auth.
  Future<({String kakaoId, String fingerprint, String connectedAt})?>
  readAccountChangeIdentity() async {
    final session = await _readSession();
    if (session == null ||
        !session.isActive ||
        _hasForeignIssuer(session) ||
        session.kakaoId == null ||
        session.connectedAt == null) {
      return null;
    }
    return (
      kakaoId: session.kakaoId!,
      fingerprint: sha256
          .convert(utf8.encode('sr-community-account|v1|${session.userId}'))
          .toString()
          .substring(0, 32),
      connectedAt: session.connectedAt!.toUtc().toIso8601String(),
    );
  }

  /// 지금 로그인한 카카오 회원번호. 이 기능 전에 연결한 세션은 /auth/v1/user 를 한 번 받아 채워 둔다.
  /// 연결 안 됨·재로그인 필요면 null. 네트워크 실패는 [CommunityKakaoIdUnavailable](호출자는 판단을 미룬다 — fail-closed).
  Future<String?> currentKakaoId() async {
    final s = await _readSession();
    if (s == null || !s.isActive) return null;
    if (s.kakaoId != null) return s.kakaoId;
    final token = await getAccessTokenResult();
    if (token.status != CommunityTokenStatus.ok || token.accessToken == null) {
      throw const CommunityKakaoIdUnavailable();
    }
    final _User user;
    try {
      final res = await _get(config.authUri('user'), bearer: token.accessToken);
      if (res.statusCode != 200) throw const FormatException('user');
      user = _User.parse(_body(res));
    } catch (_) {
      throw const CommunityKakaoIdUnavailable();
    }
    final kakaoId = user.kakaoId;
    if (user.id != s.userId) {
      throw const CommunityKakaoIdUnavailable('user_mismatch');
    }
    if (kakaoId == null) {
      throw const CommunityKakaoIdUnavailable('kakao_id_missing');
    }
    await _sessionLatch.run(() async {
      final current = await _readSession();
      if (current == null ||
          current.userId != s.userId ||
          current.loginInstance != s.loginInstance ||
          current.refreshToken != s.refreshToken) {
        throw const CommunityKakaoIdUnavailable('session_changed');
      }
      await _storage.write(
        key: sessionKey,
        value: current.copyWith(kakaoId: kakaoId).encode(),
      );
    });
    return kakaoId;
  }

  /// Read-only bearer for a same-account settings check. Failure here does
  /// not refresh or retire the shared session.
  Future<String?> readCurrentAccessToken() async {
    AuthCommitFence.requireOutsideSql();
    final session = await _readSessionStrict();
    if (!config.isConfigured || session == null || !session.isActive ||
        !session.expiresAt.isAfter(_now()) || _hasForeignIssuer(session)) {
      return null;
    }
    return session.accessToken;
  }

  /// 유효한 access token. 60초 안에 만료되면 갱신한다(동시 호출은 갱신 한 번).
  ///
  /// 백그라운드 isolate 에서도 보안 저장소를 읽어 쓸 수 있다. 다만 세션이 있다고 해서
  /// 백그라운드 실행 권한이 생기지는 않는다(OS 스케줄링은 별개 — M09).
  Future<String?> getAccessToken() async =>
      (await getAccessTokenResult()).accessToken;

  /// [rejected]: 서버가 401 로 거절한 토큰. 저장된 토큰이 그것과 같으면 만료 전이어도 **실제로** refresh 한다
  /// (같은 토큰을 다시 돌려주는 것은 갱신이 아니다). 다른 isolate 가 이미 바꿨으면 새 토큰을 돌려준다.
  /// 강제 갱신의 네트워크 실패는 거절된 토큰을 다시 주지 않고 temporarilyUnavailable.
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) {
    if (rejected != null) return _getTokenOnce(rejected: rejected);
    return _tokenInFlight ??= _getTokenOnce().whenComplete(() {
      _tokenInFlight = null;
    });
  }

  Future<CommunityTokenResult> _getTokenOnce({String? rejected}) async {
    if (!config.isConfigured) {
      return const CommunityTokenResult(CommunityTokenStatus.notConfigured);
    }
    final _StoredSession? s;
    try {
      await _retireForeignSession();
      s = await _readSessionStrict();
      if (s == null && await _loginBusy()) {
        return const CommunityTokenResult(CommunityTokenStatus.temporarilyUnavailable);
      }
    } on AuthStorageWait {
      return const CommunityTokenResult(CommunityTokenStatus.temporarilyUnavailable);
    } on AuthFenceWait catch (error) {
      if (error.code != 'auth_session_invalid') rethrow;
      return const CommunityTokenResult(CommunityTokenStatus.temporarilyUnavailable);
    }
    if (s == null) {
      return const CommunityTokenResult(CommunityTokenStatus.notConnected);
    }
    if (s.reauthRequired) {
      return const CommunityTokenResult(CommunityTokenStatus.reauthRequired);
    }
    if (_hasForeignIssuer(s)) {
      // 잠금 획득 실패로 아직 폐기하지 못한 이전 토큰도 전송하지 않는다.
      return const CommunityTokenResult(
        CommunityTokenStatus.temporarilyUnavailable,
      );
    }
    if (_freshEnough(s, rejected)) {
      return CommunityTokenResult(CommunityTokenStatus.ok, s.accessToken);
    }
    // 앱 isolate 와 백그라운드 isolate 가 같은 refresh token 으로 동시에 갱신하면 한쪽이 회전된 토큰을 잃는다
    // (refresh_token_already_used → 재로그인 표시로 덮어씀). community.db lease 로 갱신 구간을 isolate 간 직렬화하고,
    // 잠금을 잡은 뒤 저장소를 다시 읽어 이미 갱신됐으면 그 값을 쓴다.
    try {
      return await _sessionLatch.run(
        () => _refreshLock(() => _refreshLocked(rejected)),
      );
    } on AuthTransitionRequired catch (required) {
      // Never reverse admission order or drain our own entered native unit.
      if (AuthExecutionContext.current != null ||
          SyncOperationAdmission.hasOwner) {
        rethrow;
      }
      await _retireExpected(required.session);
      if (_candidate == null) await _emitBase(notice: '카카오 계정으로 다시 로그인해 주세요.');
      return const CommunityTokenResult(CommunityTokenStatus.reauthRequired);
    } on AuthStorageWait {
      return const CommunityTokenResult(CommunityTokenStatus.temporarilyUnavailable);
    } on AuthFenceWait catch (error) {
      if (error.code != 'auth_session_invalid') rethrow;
      return const CommunityTokenResult(CommunityTokenStatus.temporarilyUnavailable);
    }
  }

  bool _freshEnough(_StoredSession s, String? rejected) {
    if (rejected != null) {
      return s.accessToken != rejected && s.expiresAt.isAfter(_now());
    }
    return s.expiresAt.difference(_now()) > refreshMargin;
  }

  Future<CommunityTokenResult> _refreshLocked(
    String? rejected, {
    bool Function(String?)? reconfirmation,
    Future<bool> Function()? current,
    void Function(Future<http.Response>)? onActual,
  }) async {
    if (reconfirmation != null &&
        !reconfirmation(await _storage.read(key: sessionKey))) {
      throw const AuthFenceWait('reconfirmation_session_changed');
    }
    final s = await _readSessionStrict();
    if (s == null || s.reauthRequired) return _fromCurrent(s);
    if (_hasForeignIssuer(s)) {
      if (reconfirmation != null) {
        throw const AuthFenceWait('reconfirmation_session_changed');
      }
      return _retireForeignSessionLocked();
    }
    if (_freshEnough(s, rejected)) {
      return CommunityTokenResult(CommunityTokenStatus.ok, s.accessToken);
    }
    final forced = rejected != null;
    final now = _now();
    final stillValid = reconfirmation == null && !forced && s.expiresAt.isAfter(now);
    http.Response res;
    try {
      res = await _viaEgress(
        'POST',
        config.authUri('token', {'grant_type': 'refresh_token'}),
        {'refresh_token': s.refreshToken},
        null,
        current: current, onActual: onActual, followRedirects: reconfirmation == null,
      );
    } catch (_) {
      return stillValid
          ? CommunityTokenResult(CommunityTokenStatus.ok, s.accessToken)
          : const CommunityTokenResult(
              CommunityTokenStatus.temporarilyUnavailable,
            );
    }
    if (res.statusCode == 200) {
      final _Tokens t;
      try {
        t = _Tokens.parse(_body(res), _now());
      } catch (_) {
        return const CommunityTokenResult(
          CommunityTokenStatus.temporarilyUnavailable,
        );
      }
      // 갱신하는 동안 세션이 바뀌었으면(연결 해제·교체) 덮어쓰지 않는다.
      final current = await _readSessionStrict();
      if (current == null ||
          current.refreshToken != s.refreshToken ||
          current.userId != s.userId ||
          current.loginInstance != s.loginInstance ||
          current.accessToken != s.accessToken) {
        return _fromCurrent(current);
      }
      final next = s.copyWith(
        accessToken: t.access,
        refreshToken: t.refresh,
        expiresAt: t.expiresAt,
      ).encode();
      if (reconfirmation != null &&
          (!reconfirmation(current.encode()) || !reconfirmation(next))) {
        throw const AuthFenceWait('reconfirmation_session_changed');
      }
      // 회전된 access+refresh 를 한 번에 저장.
      await _storage.write(key: sessionKey, value: next);
      return CommunityTokenResult(CommunityTokenStatus.ok, t.access);
    }
    if (reconfirmation != null) {
      return const CommunityTokenResult(CommunityTokenStatus.temporarilyUnavailable);
    }
    if (_isInvalidGrant(res)) {
      final current = await _readSessionStrict();
      if (current == null ||
          current.refreshToken != s.refreshToken ||
          current.userId != s.userId ||
          current.loginInstance != s.loginInstance ||
          current.accessToken != s.accessToken) {
        return _fromCurrent(current);
      }
      // D290: 이 세션의 마지막 토큰은 "카카오 연결 끊기로 지워진 계정인가"를
      // 서버에 물을 유일한 증명이다. 토큰을 지우기 전에 칸에 둔다. 칸을 못 쓰면
      // 토큰도 지우지 않는다(다음 갱신이 같은 400을 받아 다시 여기로 온다).
      if (!await _saveKakaoUnlinkProbe(s)) {
        return const CommunityTokenResult(
          CommunityTokenStatus.temporarilyUnavailable,
        );
      }
      throw AuthTransitionRequired(
        ExternalAuthSession(
          ownerId: s.userId,
          loginInstance: s.loginInstance,
          usable: s.isActive,
        ),
      );
    }
    // D290: 서버는 카카오 끊기로 지우는 중인 계정을 먼저 막는다(`user_banned`). 이 응답은
    // "다시 로그인"이 아니어서 세션과 토큰을 그대로 두지만, 끊김인지는 물어볼 수 있다.
    // 물어볼 칸만 둔다(못 써도 토큰이 남아 있어 잃는 것이 없다). 정지 등 다른 이유면
    // 서버가 "아니오"라고 답하고, 게이트는 같은 세션으로 하루 뒤에야 다시 묻는다.
    if (res.statusCode == 400 && _errorCode(res) == 'user_banned') {
      final current = await _readSession();
      if (current != null &&
          current.refreshToken == s.refreshToken &&
          current.userId == s.userId &&
          current.loginInstance == s.loginInstance &&
          current.accessToken == s.accessToken) {
        await _saveKakaoUnlinkProbe(s);
      }
    }
    // 5xx·429·그 밖의 응답 — 세션은 유지.
    return stillValid
        ? CommunityTokenResult(CommunityTokenStatus.ok, s.accessToken)
        : const CommunityTokenResult(
            CommunityTokenStatus.temporarilyUnavailable,
          );
  }

  CommunityTokenResult _fromCurrent(_StoredSession? current) {
    if (current == null) {
      return const CommunityTokenResult(CommunityTokenStatus.notConnected);
    }
    if (current.reauthRequired) {
      return const CommunityTokenResult(CommunityTokenStatus.reauthRequired);
    }
    if (current.expiresAt.isAfter(_now())) {
      return CommunityTokenResult(CommunityTokenStatus.ok, current.accessToken);
    }
    return const CommunityTokenResult(
      CommunityTokenStatus.temporarilyUnavailable,
    );
  }

  bool _isInvalidGrant(http.Response res) {
    if (res.statusCode < 400 || res.statusCode >= 500) return false;
    if (res.statusCode == 429) return false;
    final code = _errorCode(res);
    if (_invalidGrantCodes.contains(code)) return true;
    return res.statusCode == 400 && code == 'invalid_grant';
  }

  // ── 카카오 연결 끊김 확인(D290) ────────────────────────────

  /// 끊김을 물을 증명과 그 진행 단계를 두는 칸. 값은 토큰을 담으므로 보안 저장소에만 둔다.
  static const kakaoUnlinkProbeKey = 'community_kakao_unlink_probe_v1';

  Future<void>? _kakaoUnlinkApply;

  /// 갱신이 invalid grant 로 끝난 자리에서만 부른다. true: 칸이 준비됐다(또는 둘 것이 없다).
  Future<bool> _saveKakaoUnlinkProbe(_StoredSession s) async {
    if (s.userId.isEmpty || s.accessToken.isEmpty) return true;
    try {
      final existing = KakaoUnlinkProbe._decode(
        await _storage.read(key: kakaoUnlinkProbeKey),
      );
      // 같은 세션에 이미 "예"가 적혀 있으면 덮어쓰지 않는다(적용을 이어 간다).
      if (existing != null &&
          existing.stage != KakaoUnlinkStage.ask &&
          existing.matches(s.userId, s.loginInstance)) {
        return true;
      }
      await _storage.write(
        key: kakaoUnlinkProbeKey,
        value: KakaoUnlinkProbe._(
          userId: s.userId,
          loginInstance: s.loginInstance,
          accessToken: s.accessToken,
          stage: KakaoUnlinkStage.ask,
        )._encode(),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 칸을 읽는다. 저장소를 읽지 못하면 [AuthStorageWait] — "칸 없음"으로 바꾸지 않는다.
  Future<KakaoUnlinkProbe?> readKakaoUnlinkProbe() async {
    final String? raw;
    try {
      raw = await _storage.read(key: kakaoUnlinkProbeKey);
    } catch (_) {
      throw const AuthStorageWait();
    }
    if (raw == null) return null;
    final probe = KakaoUnlinkProbe._decode(raw);
    // 읽을 수 없는 값은 물을 수도 적용할 수도 없다. 지운다.
    if (probe == null) await _storage.delete(key: kakaoUnlinkProbeKey);
    return probe;
  }

  /// 저장 세션의 주인과 "다시 로그인 필요" 여부, 그리고 로그인이 진행 중인가.
  /// 네트워크·쓰기 없음. 저장소를 읽지 못하면 [AuthStorageWait].
  Future<({KakaoUnlinkSession? session, bool loginBusy})>
  kakaoUnlinkSessionView() async {
    final s = await _readSessionStrict();
    return (
      session: s == null
          ? null
          : KakaoUnlinkSession._(
              userId: s.userId,
              loginInstance: s.loginInstance,
              reauthRequired: s.reauthRequired,
            ),
      loginBusy: await _loginBusy(),
    );
  }

  Future<_StoredSession?> _readSessionStrict() async {
    final String? raw;
    try {
      raw = await _storage.read(key: sessionKey);
    } catch (_) {
      throw const AuthStorageWait();
    }
    if (raw == null) return null;
    final session = _StoredSession.decode(raw);
    if (session == null) throw const AuthFenceWait('auth_session_invalid');
    return session;
  }

  /// 로그인이 진행 중인가: 메모리의 후보·교환 중·확정 중, 또는 기한(10분) 안의
  /// 저장된 대기 로그인. 버려진 대기 로그인(기한 지남)과 화면 단계는 보지 않는다.
  Future<bool> _loginBusy() async {
    if (_candidate != null || _linkInFlight != null || _confirming != null) {
      return true;
    }
    final String? raw;
    try {
      raw = await _storage.read(key: pendingLoginKey);
    } catch (_) {
      throw const AuthStorageWait();
    }
    if (raw == null) return false;
    final pending = _PendingLogin.decode(raw);
    if (pending == null) throw const AuthFenceWait('auth_session_invalid');
    return !_isPendingExpired(pending);
  }

  /// 서버가 "끊겼다"고 답한 사실을 그 세션에 묶어 적는다(토큰은 버린다).
  /// 이 뒤로는 다시 묻지 않고 적용을 이어 간다.
  Future<KakaoUnlinkProbe> confirmKakaoUnlink(
    String userId,
    String? loginInstance,
  ) => _writeKakaoUnlinkStage(userId, loginInstance, KakaoUnlinkStage.confirmed);

  /// 적용이 끝났다. 안내를 한 번 띄울 차례임을 적는다.
  Future<KakaoUnlinkProbe> markKakaoUnlinkNotice(KakaoUnlinkProbe probe) =>
      _writeKakaoUnlinkStage(
        probe.userId,
        probe.loginInstance,
        KakaoUnlinkStage.notice,
      );

  Future<KakaoUnlinkProbe> _writeKakaoUnlinkStage(
    String userId,
    String? loginInstance,
    KakaoUnlinkStage stage,
  ) async {
    final probe = KakaoUnlinkProbe._(
      userId: userId,
      loginInstance: loginInstance,
      accessToken: null,
      stage: stage,
    );
    await _storage.write(key: kakaoUnlinkProbeKey, value: probe._encode());
    return probe;
  }

  /// [probe] 가 아직 그 칸이면 지운다. 그 사이 다른 세션의 칸으로 바뀌었으면 두고 false.
  Future<bool> clearKakaoUnlinkProbe(KakaoUnlinkProbe probe) async {
    final current = await readKakaoUnlinkProbe();
    if (current == null) return true;
    if (current.stage != probe.stage ||
        !current.matches(probe.userId, probe.loginInstance)) {
      return false;
    }
    await _storage.delete(key: kakaoUnlinkProbeKey);
    return true;
  }

  /// 안내를 띄울 차례면 칸을 지우고 true. 한 번만 true 다.
  Future<bool> takeKakaoUnlinkNotice() async {
    final current = await readKakaoUnlinkProbe();
    if (current == null || current.stage != KakaoUnlinkStage.notice) {
      return false;
    }
    await _storage.delete(key: kakaoUnlinkProbeKey);
    return true;
  }

  /// 확인된 끊김의 적용(로컬 정리 + 기대한 세션 끊기)을 감싼다. 이 안에서는
  /// 로그인 확정([confirmCandidate])이 새 세션을 저장하지 않고 끝나기를 기다린다.
  Future<T> runKakaoUnlinkApply<T>(Future<T> Function() body) async {
    while (_kakaoUnlinkApply != null) {
      await _kakaoUnlinkApply;
    }
    final done = Completer<void>();
    _kakaoUnlinkApply = done.future;
    try {
      return await body();
    } finally {
      _kakaoUnlinkApply = null;
      done.complete();
    }
  }

  /// 서버가 끊김을 확인한 **그 세션만** 이 기기에서 지운다. 서버 로그아웃은 하지 않는다
  /// (계정이 이미 없다). [disconnect] 와 달리 로그인 후보를 버리지 않고, 저장 세션이
  /// [probe] 의 것이 아니면 손대지 않는다.
  ///
  /// 멈추는 경우는 모두 [AuthFenceWait] 다: 로그인 진행 중(`auth_login_in_progress`),
  /// 세션이 바뀜(`auth_session_changed`), 계정 변경 줄이 바쁨. 확인은 줄을 잡은 뒤
  /// 전환을 시작하기 전([beforeBegin])에 하므로, 멈춰도 미완 전환이 남지 않는다.
  /// 세션이 이미 없으면 할 일이 없다.
  Future<void> retireKakaoUnlinkedSession(KakaoUnlinkProbe probe) =>
      _retireLocalSession(
        (session) => probe.matches(session.userId, session.loginInstance),
      );

  /// Resume a confirmed reset locally. Pin the login instance as well as the
  /// account so a login that wins the authentication transition is preserved.
  Future<void> retireResetSession(
    String account, {
    required Future<bool> Function() cleanupIsCurrent,
  }) async {
    final session = await _readSessionStrict();
    if (session == null || normalContributor(session.userId) != account) return;
    // Installation can bind or adopt shared storage. It uses the ordinary
    // sharing preparation policy, before the local retirement scope opens.
    if (sessionTransitions == null) {
      await AuthProductLifecycle.ensureInstalled();
    }
    await AuthControlSharing.withResetRetirement(
      () async =>
          _sameLogin(session, await _readSessionStrict()) &&
          await cleanupIsCurrent(),
      () => _retireLocalSession(
        (current) => _sameLogin(session, current),
        cleanupIsCurrent: cleanupIsCurrent,
        resetAccount: account,
      ),
    );
  }

  /// Settle the confirmed unlink that led to a resumed local session reset.
  /// The caller holds the session writer latch.
  Future<void> finishResetUnlink(String account) async {
    final raw = await _storage.read(key: kakaoUnlinkProbeKey);
    if (raw == null) return;
    final probe = KakaoUnlinkProbe._decode(raw);
    if (probe == null ||
        probe.stage != KakaoUnlinkStage.confirmed ||
        normalContributor(probe.userId) != account) {
      return;
    }
    final session = await _readSessionStrict();
    if (session == null) {
      if (raw == await _storage.read(key: kakaoUnlinkProbeKey)) {
        await markKakaoUnlinkNotice(probe);
      }
    } else if (!probe.matches(session.userId, session.loginInstance) &&
        raw == await _storage.read(key: kakaoUnlinkProbeKey)) {
      await clearKakaoUnlinkProbe(probe);
    }
  }

  Future<void> _retireLocalSession(
    bool Function(_StoredSession) matches, {
    Future<bool> Function()? cleanupIsCurrent,
    String? resetAccount,
  }) async {
    /// true: 저장 세션이 [probe] 의 것이다. false: 세션이 이미 없다.
    Future<bool> expected() async {
      if (await _loginBusy()) {
        throw const AuthFenceWait('auth_login_in_progress');
      }
      final current = await _readSessionStrict();
      if (current == null) return false;
      if (!matches(current) ||
          (cleanupIsCurrent != null && !await cleanupIsCurrent())) {
        throw const AuthFenceWait('auth_session_changed');
      }
      return true;
    }

    final inflight = _tokenInFlight;
    if (inflight != null) {
      try {
        await inflight;
      } catch (_) {}
    }
    if (!await expected()) return;
    await _changeSession(
      AuthSessionChange(
        AuthTransitionTarget.logout(),
        explicitRecovery: true,
        resetAccount: resetAccount,
      ),
      () async {
        if (!await expected()) return;
        _accountIdentityRevision++;
        await _storage.delete(key: 'community_v3_attestation_pending');
        await _storage.delete(key: 'community_v3_upload_session');
        await _storage.delete(key: sessionKey);
      },
      beforeBegin: () async {
        await expected();
        return true;
      },
    );
    await _emitBase();
  }

  // ── 연결 해제 / 초기화 ─────────────────────────────────────

  /// `logout?scope=local`(best effort) 후 로컬 세션 삭제. scope 를 빼면 global(모든 기기) 이므로 항상 local.
  Future<CommunityDisconnectResult> disconnect() async {
    _accountIdentityRevision++;
    final inflight = _tokenInFlight;
    if (inflight != null) {
      try {
        await inflight;
      } catch (_) {}
    }
    final candidate = _candidate;
    _candidate = null;
    if (candidate != null) unawaited(_logoutLocal(candidate.tokens.access));
    final s = await _readSession();
    var confirmed = false;
    String? retiredAccess;
    await _changeSession(
      AuthSessionChange(AuthTransitionTarget.logout(), explicitRecovery: true),
      () async {
        final current = await _readSession();
        retiredAccess = current?.accessToken;
        await _storage.delete(key: 'community_v3_attestation_pending');
        await _storage.delete(key: 'community_v3_upload_session');
        await _storage.delete(key: sessionKey);
      },
      whenNoSession: () async {
        await _storage.delete(key: 'community_v3_attestation_pending');
        await _storage.delete(key: 'community_v3_upload_session');
      },
    );
    if (retiredAccess != null && retiredAccess!.isNotEmpty) {
      confirmed = await _logoutLocal(retiredAccess!);
    }
    await _emitBase(
      notice: s == null
          ? null
          : confirmed
          ? '카카오 연결을 끊었어요.'
          : '이 휴대폰의 연결은 해제했어요. 서버 로그아웃은 확인하지 못했어요.',
    );
    return CommunityDisconnectResult(
      hadSession: s != null,
      serverLogoutConfirmed: confirmed,
    );
  }

  /// 실행 모드 변경(`ReportProvider.resetConfig`) — Standalone 커뮤니티 세션·대기 로그인을 지운다.
  /// 서버 로그아웃은 기다리지 않는다(best effort). 토큰을 다른 곳으로 옮기지 않는다.
  Future<void> clearForModeChange() async {
    _accountIdentityRevision++;
    final candidate = _candidate;
    _candidate = null;
    final s = await _readSession();
    await _changeSession(
      AuthSessionChange(
        AuthTransitionTarget.logout(modeClear: true),
        explicitRecovery: true,
      ),
      () async {
        await _storage.delete(key: 'community_v3_attestation_pending');
        await _storage.delete(key: 'community_v3_upload_session');
        await _storage.delete(key: sessionKey);
        await _storage.delete(key: pendingLoginKey);
        await _storage.delete(key: consumedCallbackKey);
      },
      whenNoSession: () async {
        await _storage.delete(key: 'community_v3_attestation_pending');
        await _storage.delete(key: 'community_v3_upload_session');
        await _storage.delete(key: pendingLoginKey);
        await _storage.delete(key: consumedCallbackKey);
      },
    );
    if (candidate != null) unawaited(_logoutLocal(candidate.tokens.access));
    if (s != null && s.accessToken.isNotEmpty) {
      unawaited(_logoutLocal(s.accessToken));
    }
    await _emitBase();
  }

  Future<bool> _logoutLocal(String accessToken) async {
    if (!config.isConfigured || accessToken.isEmpty) return false;
    try {
      final res = await _post(
        config.authUri('logout', {'scope': 'local'}),
        null,
        bearer: accessToken,
      );
      return res.statusCode == 204 || res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  // ── 저장소 ────────────────────────────────────────────────

  bool _isPendingExpired(_PendingLogin p) => p.isExpiredAt(_now());

  /// Classifies a pending login from the intake's read-only storage snapshot.
  static bool pendingLoginBlocksLegacyAdoption(String? raw) {
    if (raw == null) return false;
    final pending = _PendingLogin.decode(raw, strict: true);
    return pending == null ||
        (!pending.legacySharing && !pending.isExpiredAt(DateTime.now()));
  }

  Future<_PendingLogin?> _readPending() async {
    final raw = await _safeRead(pendingLoginKey);
    if (raw == null) return null;
    final p = _PendingLogin.decode(raw);
    if (p == null) await _storage.delete(key: pendingLoginKey);
    return p;
  }

  Future<_StoredSession?> _readSession() async {
    final raw = await _safeRead(sessionKey);
    return raw == null ? null : _StoredSession.decode(raw);
  }

  // 발급처 비교는 이전 서버의 세션을 폐기하는 용도다. 인증 허용은 서버 검증을 따른다.
  bool _hasForeignIssuer(_StoredSession? session) {
    if (!config.isConfigured || session == null || session.reauthRequired) {
      return false;
    }
    return _hasForeignAccessIssuer(session.accessToken);
  }

  bool _hasForeignAccessIssuer(String accessToken) {
    try {
      final parts = accessToken.split('.');
      if (parts.length != 3) return false;
      final claims = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      final issuer = claims is Map ? claims['iss'] : null;
      if (issuer is! String || issuer.isEmpty) return false;
      final expected =
          '${config.supabaseUrl.replaceFirst(RegExp(r'/+$'), '')}/auth/v1';
      return issuer.replaceFirst(RegExp(r'/+$'), '') != expected;
    } catch (_) {
      return false;
    }
  }

  Future<void> _retireForeignSession() async {
    final current = await _readSessionStrict();
    if (!_hasForeignIssuer(current)) return;
    await _retireExpected(
      ExternalAuthSession(
        ownerId: current!.userId,
        loginInstance: current.loginInstance,
        usable: false,
      ),
    );
    await _emitBase(notice: '카카오 계정으로 다시 로그인해 주세요.');
  }

  Future<CommunityTokenResult> _retireForeignSessionLocked() async {
    final current = await _readSessionStrict();
    if (!_hasForeignIssuer(current)) return _fromCurrent(current);
    throw AuthTransitionRequired(
      ExternalAuthSession(
        ownerId: current!.userId,
        loginInstance: current.loginInstance,
        usable: false,
      ),
    );
  }

  Future<String?> _safeRead(String key) async {
    try {
      return await _storage.read(key: key);
    } catch (_) {
      return null;
    }
  }

  // ── HTTP ─────────────────────────────────────────────────

  Future<http.Response> _post(
    Uri uri,
    Map<String, Object?>? body, {
    String? bearer,
  }) => _viaEgress('POST', uri, body ?? const <String, Object?>{}, bearer);

  Future<http.Response> _get(Uri uri, {String? bearer}) =>
      _viaEgress('GET', uri, const <String, Object?>{}, bearer);

  /// D100 AuthPreparation: every auth request reaches the network only through
  /// the common egress (exact registered path+query, one permit).
  Future<http.Response> _viaEgress(
    String method,
    Uri uri,
    Map<String, Object?> body,
    String? bearer, {
    Future<bool> Function()? current,
    void Function(Future<http.Response>)? onActual,
    bool followRedirects = true,
  }) async {
    final route =
        '${uri.path.replaceFirst(RegExp(r'^/'), '')}${uri.hasQuery ? '?${uri.query}' : ''}';
    final kind = RoutePolicy.classify(route);
    if (kind == null) throw ArgumentError('route');
    final owned = _client ?? http.Client();
    try {
      return await sendViaEgress(
        sink: owned,
        origin: config.supabaseUrl,
        publicKey: config.publishableKey,
        accessToken: bearer,
        timeout: _timeout,
        current: current,
        onActual: onActual,
        packet: FrozenPacket(
          kind: kind,
          route: route,
          body: body,
          method: method,
          jsonEncoding: true,
          anonymous: bearer == null,
          extraHeaders: const {'Accept': 'application/json'},
          followRedirects: followRedirects,
        ),
      );
    } finally {
      if (_client == null) owned.close();
    }
  }

  /// JSON 은 UTF-8 로 읽는다(Content-Type 에 charset 이 없어도).
  static String _body(http.Response res) =>
      utf8.decode(res.bodyBytes, allowMalformed: true);

  static String _errorCode(http.Response res) {
    try {
      final j = jsonDecode(_body(res));
      if (j is! Map) return '';
      final ec = j['error_code'];
      if (ec is String && ec.isNotEmpty) return ec;
      final c = j['code'];
      if (c is String && c.isNotEmpty) return c;
      final e = j['error'];
      if (e is String) return e;
    } catch (_) {}
    return '';
  }
}

class _PendingLogin {
  final String attemptId;
  final String verifier;
  final DateTime startedAt;
  final bool legacySharing;
  const _PendingLogin({
    required this.attemptId,
    required this.verifier,
    required this.startedAt,
    this.legacySharing = false,
  });

  String encode() => jsonEncode({
    'v': 1,
    'attempt_id': attemptId,
    'verifier': verifier,
    'started_at': startedAt.millisecondsSinceEpoch,
  });

  bool isExpiredAt(DateTime now) {
    final age = now.difference(startedAt);
    return age.isNegative || age > CommunityAuthService.pendingLoginTtl;
  }

  static _PendingLogin? decode(String raw, {bool strict = false}) {
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final verifier = j['verifier'] as String? ?? '';
      if (verifier.length < 43) return null;
      final attemptId = j['attempt_id'] as String? ?? '';
      final startedAt = j['started_at'] as num;
      if (strict &&
          (j['v'] is! int ||
              j['v'] != 1 ||
              attemptId.trim().isEmpty ||
              !RegExp(r'^[A-Za-z0-9._~-]{43,128}$').hasMatch(verifier) ||
              startedAt is! int ||
              startedAt <= 0 ||
              (j.containsKey('sharing_setup') && j['sharing_setup'] is! bool))) {
        return null;
      }
      return _PendingLogin(
        attemptId: attemptId,
        verifier: verifier,
        legacySharing: j['sharing_setup'] == true,
        startedAt: DateTime.fromMillisecondsSinceEpoch(startedAt.toInt()),
      );
    } catch (_) {
      return null;
    }
  }
}

class _Tokens {
  final String access;
  final String refresh;
  final DateTime expiresAt;
  const _Tokens(this.access, this.refresh, this.expiresAt);

  static _Tokens parse(String body, DateTime now) {
    final j = jsonDecode(body) as Map<String, dynamic>;
    final access = j['access_token'] as String? ?? '';
    final refresh = j['refresh_token'] as String? ?? '';
    if (access.isEmpty || refresh.isEmpty) {
      throw const FormatException('token response');
    }
    final at = j['expires_at'];
    final inSec = j['expires_in'];
    final DateTime expiresAt;
    if (at is num) {
      expiresAt = DateTime.fromMillisecondsSinceEpoch(at.toInt() * 1000);
    } else if (inSec is num) {
      expiresAt = now.add(Duration(seconds: inSec.toInt()));
    } else {
      expiresAt = now.add(const Duration(minutes: 5));
    }
    return _Tokens(access, refresh, expiresAt);
  }
}

/// GoTrue /auth/v1/user 의 카카오 identity 에서 카카오 회원번호(숫자 문자열). 사용자가 스스로 고칠 수 있는 user_metadata 는
/// 쓰지 않는다 — 서버가 관리하는 identities[provider=kakao] 만(identity_data.provider_id → sub → id). PC kakao_member_id 와 같은 규칙.
String? kakaoMemberId(Map<String, dynamic> user, {bool requireUnique = false}) {
  final identities = user['identities'];
  if (identities is! List) return null;
  final digits = RegExp(r'^[0-9]{1,20}$');
  String? member;
  var seen = false;
  for (final identity in identities) {
    if (identity is! Map || identity['provider'] != 'kakao') continue;
    if (requireUnique && seen) return null;
    seen = true;
    final data = identity['identity_data'] is Map
        ? identity['identity_data'] as Map
        : const {};
    for (final value in [data['provider_id'], data['sub'], identity['id']]) {
      if ((value is String || value is int) && digits.hasMatch('$value')) {
        if (!requireUnique) return '$value';
        if (member != null && member != '$value') return null;
        member = '$value';
      }
    }
  }
  return member;
}

class _User {
  final String id;
  final String displayName;
  final bool hasEmail;
  final String? kakaoId;
  const _User(this.id, this.displayName, this.hasEmail, this.kakaoId);

  static _User parse(String body, {String? expectedKakaoId}) {
    final j = jsonDecode(body) as Map<String, dynamic>;
    final id = j['id'] as String? ?? '';
    if (id.isEmpty) throw const FormatException('user id');
    final member = kakaoMemberId(j, requireUnique: expectedKakaoId != null);
    if (expectedKakaoId != null) {
      if (member == null || j['is_anonymous'] == true) {
        throw const FormatException('kakao identity');
      }
      if (member != expectedKakaoId) throw const SharingKakaoIdentityMismatch();
    }
    final meta = j['user_metadata'];
    String name = '';
    if (meta is Map) {
      for (final k in const [
        'nickname',
        'name',
        'full_name',
        'preferred_username',
        'user_name',
      ]) {
        final v = meta[k];
        if (v is String && v.trim().isNotEmpty) {
          name = v.trim();
          break;
        }
      }
    }
    name = name.replaceAll(RegExp(r'[\u0000-\u001f\u007f]'), '');
    if (name.runes.length > 40) {
      name = String.fromCharCodes(name.runes.take(40));
    }
    final email = j['email'];
    return _User(
      id,
      name.isEmpty ? '카카오 사용자' : name,
      email is String && email.isNotEmpty,
      member,
    );
  }
}

class _CandidateSession {
  final _Tokens tokens;
  final _User user;
  _CandidateSession(this.tokens, this.user) : loginInstance = newUuidV4() {
    change = AuthSessionChange(
      AuthTransitionTarget.login(user.id, loginInstance),
      explicitRecovery: true,
    );
  }
  final String loginInstance;
  late final AuthSessionChange change;
}

class _StoredSession {
  final String? loginInstance;
  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;
  final String userId;
  final String displayName;
  final bool hasEmail;
  final DateTime? connectedAt;
  final bool reauthRequired;

  /// 카카오 회원번호(이 기능 전에 연결한 세션은 null — currentKakaoId 가 채운다).
  final String? kakaoId;

  const _StoredSession({
    this.loginInstance,
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    required this.userId,
    required this.displayName,
    required this.hasEmail,
    required this.connectedAt,
    required this.reauthRequired,
    this.kakaoId,
  });

  bool get isActive => !reauthRequired && refreshToken.isNotEmpty;

  CommunityAccountInfo get info =>
      CommunityAccountInfo(displayName: displayName, connectedAt: connectedAt);

  _StoredSession copyWith({
    String? loginInstance,
    String? accessToken,
    String? refreshToken,
    DateTime? expiresAt,
    String? kakaoId,
  }) => _StoredSession(
    accessToken: accessToken ?? this.accessToken,
    refreshToken: refreshToken ?? this.refreshToken,
    expiresAt: expiresAt ?? this.expiresAt,
    userId: userId,
    loginInstance: loginInstance ?? this.loginInstance,
    displayName: displayName,
    hasEmail: hasEmail,
    connectedAt: connectedAt,
    reauthRequired: reauthRequired,
    kakaoId: kakaoId ?? this.kakaoId,
  );

  /// 토큰은 지우고 화면용 계정 정보만 남긴다.
  _StoredSession markReauthRequired() => _StoredSession(
    accessToken: '',
    refreshToken: '',
    expiresAt: DateTime.fromMillisecondsSinceEpoch(0),
    userId: userId,
    loginInstance: loginInstance,
    displayName: displayName,
    hasEmail: hasEmail,
    connectedAt: connectedAt,
    reauthRequired: true,
    kakaoId: kakaoId,
  );

  String encode() => jsonEncode({
    'v': 1,
    'access_token': accessToken,
    'refresh_token': refreshToken,
    'expires_at': expiresAt.millisecondsSinceEpoch ~/ 1000,
    'user_id': userId,
    if (loginInstance != null) 'login_instance': loginInstance,
    'display_name': displayName,
    'has_email': hasEmail,
    'connected_at': connectedAt?.toUtc().toIso8601String(),
    'state': reauthRequired ? 'reauth_required' : 'active',
    if (kakaoId != null) 'kakao_id': kakaoId,
  });

  static _StoredSession? decode(String raw) {
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final connected = j['connected_at'] as String?;
      return _StoredSession(
        accessToken: j['access_token'] as String? ?? '',
        refreshToken: j['refresh_token'] as String? ?? '',
        expiresAt: DateTime.fromMillisecondsSinceEpoch(
          ((j['expires_at'] as num?) ?? 0).toInt() * 1000,
        ),
        userId: j['user_id'] as String? ?? '',
        loginInstance: j['login_instance'] as String?,
        displayName: j['display_name'] as String? ?? '카카오 사용자',
        hasEmail: j['has_email'] as bool? ?? false,
        connectedAt: connected == null
            ? null
            : DateTime.tryParse(connected)?.toLocal(),
        reauthRequired:
            j['state'] == 'reauth_required' ||
            (j['refresh_token'] as String? ?? '').isEmpty,
        kakaoId: j['kakao_id'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// 카카오 끊김 확인의 단계. 뒤로 가지 않는다.
enum KakaoUnlinkStage {
  /// 물어볼 토큰이 있다.
  ask,

  /// 서버가 "끊겼다"고 답했다. 적용을 끝내야 한다.
  confirmed,

  /// 적용이 끝났다. 안내를 한 번 띄운다.
  notice,
}

/// 끊김 확인 칸의 내용. 한 세션(userId + loginInstance)에 묶인다.
/// 토큰을 담으므로 로그·문자열로 내보내지 않는다(`toString` 을 두지 않는다).
class KakaoUnlinkProbe {
  static KakaoUnlinkStage readStoredStage(String raw) {
    final value = jsonDecode(raw);
    final probe = _decode(raw);
    if (probe == null ||
        value is! Map<String, Object?> ||
        value['v'] is! int ||
        value.keys.any((key) =>
            !const {'v', 'user_id', 'login_instance', 'access_token', 'stage'}
                .contains(key)) ||
        (value.containsKey('login_instance') &&
            (probe.loginInstance == null || probe.loginInstance!.isEmpty)) ||
        (probe.stage != KakaoUnlinkStage.ask &&
            value.containsKey('access_token'))) {
      throw const FormatException('sharing_restart_unlink');
    }
    return probe.stage;
  }

  const KakaoUnlinkProbe._({
    required this.userId,
    required this.loginInstance,
    required this.accessToken,
    required this.stage,
  });
  final String userId;
  final String? loginInstance;

  /// [KakaoUnlinkStage.ask] 일 때만 있다.
  final String? accessToken;
  final KakaoUnlinkStage stage;

  bool matches(String userId, String? loginInstance) =>
      this.userId == userId && this.loginInstance == loginInstance;

  String _encode() => jsonEncode({
    'v': 1,
    'user_id': userId,
    if (loginInstance != null) 'login_instance': loginInstance,
    if (accessToken != null) 'access_token': accessToken,
    'stage': stage.name,
  });

  static KakaoUnlinkProbe? _decode(String? raw) {
    if (raw == null) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final userId = j['user_id'];
      final stage = KakaoUnlinkStage.values.asNameMap()[j['stage']];
      final token = j['access_token'];
      if (j['v'] != 1 || userId is! String || userId.isEmpty || stage == null) {
        return null;
      }
      if (stage == KakaoUnlinkStage.ask && (token is! String || token.isEmpty)) {
        return null;
      }
      return KakaoUnlinkProbe._(
        userId: userId,
        loginInstance: j['login_instance'] as String?,
        accessToken: stage == KakaoUnlinkStage.ask ? token as String : null,
        stage: stage,
      );
    } catch (_) {
      return null;
    }
  }
}

/// 저장 세션에서 끊김 확인에 필요한 것만.
class KakaoUnlinkSession {
  const KakaoUnlinkSession._({
    required this.userId,
    required this.loginInstance,
    required this.reauthRequired,
  });
  final String userId;
  final String? loginInstance;
  final bool reauthRequired;
}

/// isolate 간 토큰 갱신 잠금. body 를 잠금 안에서 실행한다.
typedef CommunityRefreshLock =
    Future<CommunityTokenResult> Function(
      Future<CommunityTokenResult> Function() body,
    );

/// Compatibility name for the shared actual-lifetime Android session latch.
/// No expiring lease or uncoordinated fallback is used on unsupported platforms.
Future<CommunityTokenResult> communityDbRefreshLock(
  Future<CommunityTokenResult> Function() body,
) => AuthSessionWriterLatch().run(body);

Future<CommunityTokenResult> defaultCommunityRefreshLock(
  Future<CommunityTokenResult> Function() body,
) => AuthSessionWriterLatch().run(body);
