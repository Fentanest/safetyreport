import 'community_session_fence.dart';
import 'community_identity_transition.dart';
import 'app_storage_scope.dart';
import '../community/cloud_availability.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:io' show Platform;
import 'package:flutter/services.dart';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../community/community_store.dart';
import 'app_prefs_keys.dart';
import 'community_auth_config.dart';
import 'community_auth_link.dart';
import 'community_auth_pkce.dart';

/// Standalone 커뮤니티 계정 화면 상태.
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
  const CommunityCandidate({
    required this.displayName,
    required this.hasEmail,
    required this.isDifferentAccount,
    this.kakaoId,
  });
}

class CommunityAuthState {
  final CommunityAccountPhase phase;
  final CommunityAccountInfo? account;
  final CommunityCandidate? candidate;

  /// 마지막 안내 문구(사용자용 한국어, 비밀값 없음). [noticeSerial] 이 바뀔 때 한 번 알린다.
  final String? notice;
  final int noticeSerial;

  const CommunityAuthState(
    this.phase, {
    this.account,
    this.candidate,
    this.notice,
    this.noticeSerial = 0,
  });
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

/// Standalone 모드의 커뮤니티 계정(Supabase Auth, 카카오) — 이 앱이 인증·세션의 주인이다.
///
/// - PKCE(S256) + 외부 브라우저(RFC 8252). 앱 WebView 에서 카카오 비밀번호를 받지 않는다.
/// - 복귀 링크: `com.fentanest.mysafetyreport://auth/callback` (MainActivity → MethodChannel
///   `com.fentanest.mysafetyreport/community_auth`, [CommunityAuthLinkChannel]).
/// - 세션·대기 로그인은 `flutter_secure_storage` 에만 저장한다(SharedPreferences·sqflite 금지).
/// - Supabase Auth REST 계약은 GoTrue v2.197.0 기준(safeauth protocol.md §6). supabase_flutter 는 쓰지 않는다.
///
/// 설계: `docs/architecture/community-account.md`.
class CommunityAuthService {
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
    CommunityIdentityTransition? identityTransitions,
  }) : config = config ?? CommunityAuthConfig.fromEnvironment,
       _refreshLock =
           refreshLock ??
           (identityTransitions?.coordinated == false
               ? _uncoordinatedAuthLock
               : defaultCommunityRefreshLock),
       identityTransitions =
           identityTransitions ?? CommunityIdentityTransition(),
       _client = client,
       _storage = storage ?? _defaultStorage,
       _launcher = launcher ?? _launchExternal,
       _now = now ?? DateTime.now,
       _random = random,
       _timeout = timeout,
       state = ValueNotifier(
         CommunityAuthState(
           (config ?? CommunityAuthConfig.fromEnvironment).isConfigured
               ? CommunityAccountPhase.disconnected
               : CommunityAccountPhase.unconfigured,
         ),
       );

  static Future<bool> _launchExternal(Uri uri) =>
      launchUrl(uri, mode: LaunchMode.externalApplication);

  final CommunityRefreshLock _refreshLock;
  final CommunityIdentityTransition identityTransitions;
  static final _sessionLockZone = Object();
  static final _identityRevisionZone = Object();
  _CandidateSession? _candidate;
  Future<CommunityLinkOutcome>? _linkInFlight;
  Future<CommunityTokenResult>? _tokenInFlight;
  int _noticeSerial = 0;
  int _accountIdentityRevision = 0;
  int get accountIdentityRevision => _accountIdentityRevision;

  Future<T> _sessionLocked<T>(Future<T> Function() body) async {
    if (identityTransitions.coordinated) {
      return CommunitySessionFence().run(body);
    }
    // Protocol-only fixtures/compatibility callers cannot publish authority.
    if (Zone.current[_sessionLockZone] == true) return body();
    T? value;
    var ran = false;
    await _refreshLock(
      () => runZoned(() async {
        value = await body();
        ran = true;
        return const CommunityTokenResult(CommunityTokenStatus.ok);
      }, zoneValues: {_sessionLockZone: true}),
    );
    if (!ran) throw const IdentityTransitionFailure('session_lock_unavailable');
    return value as T;
  }

  Future<T> withAuthoritySession<T>(Future<T> Function() body) async {
    if (!identityTransitions.coordinated) {
      throw const IdentityTransitionFailure('uncoordinated_auth');
    }
    return _sessionLocked(body);
  }

  Future<T> _identityChange<T>(int revision, Future<T> Function() body) async {
    final nested = Zone.current[_identityRevisionZone];
    if (nested is _IdentityRevision &&
        identical(nested.owner, this) &&
        nested.active) {
      if (_accountIdentityRevision != revision) {
        throw const IdentityTransitionFailure('identity_changed');
      }
      nested.revision = revision;
      return body();
    }
    final pin = _IdentityRevision(this, revision);
    void memory() {
      if (_accountIdentityRevision != pin.revision) {
        throw const IdentityTransitionFailure('identity_changed');
      }
    }

    try {
      return await identityTransitions.change(
        () => _sessionLocked(() async {
          memory();
          return runZoned(body, zoneValues: {_identityRevisionZone: pin});
        }),
        checkMemory: memory,
      );
    } finally {
      pin.active = false;
    }
  }

  /// Local active identity only. No refresh, HTTP, or storage writes.
  Future<({String owner, String loginEpoch})?> readAuthorityIdentity() async {
    final s = await _readSession();
    if (!config.isConfigured ||
        s == null ||
        !s.isActive ||
        s.connectedAt == null ||
        _hasForeignIssuer(s)) {
      return null;
    }
    return (
      owner: s.userId,
      loginEpoch: sha256
          .convert(
            utf8.encode(
              '${s.userId}|${s.connectedAt!.toUtc().toIso8601String()}',
            ),
          )
          .toString(),
    );
  }

  // ── 상태 ──────────────────────────────────────────────────

  /// 저장소에서 상태를 다시 읽는다(앱 시작·설정 화면 진입).
  Future<void> load() async {
    await _retireForeignSession();
    if (_candidate != null) return; // 확인 대기 중이면 그대로 둔다.
    if (state.value.phase == CommunityAccountPhase.exchanging) return;
    final pending = await _readPending();
    final session = await _readSession();
    if (config.isConfigured &&
        pending != null &&
        !_isPendingExpired(pending) &&
        session?.isActive != true) {
      _emit(CommunityAccountPhase.awaitingBrowser, account: session?.info);
      return;
    }
    await _emitBase();
  }

  void _emit(
    CommunityAccountPhase phase, {
    CommunityAccountInfo? account,
    CommunityCandidate? candidate,
    String? notice,
  }) {
    if (notice != null) _noticeSerial++;
    state.value = CommunityAuthState(
      phase,
      account: account,
      candidate: candidate,
      notice: notice,
      noticeSerial: _noticeSerial,
    );
  }

  /// 로그인 진행 화면과 분리된, 저장된 계정의 상태. 네트워크 요청·상태 변경 없음.
  /// 후보 토큰은 사용자가 확인하기 전에는 유효한 저장 세션으로 취급하지 않는다.
  Future<CommunityAccountPhase> savedSessionPhase() async {
    if (!config.isConfigured) return CommunityAccountPhase.unconfigured;
    final session = await _readSession();
    if (session == null) return CommunityAccountPhase.disconnected;
    return session.reauthRequired || _hasForeignIssuer(session)
        ? CommunityAccountPhase.reauthRequired
        : CommunityAccountPhase.connected;
  }

  /// 저장된 세션 기준 기본 상태(연결됨/다시 로그인 필요/연결 안 됨/설정되지 않음).
  Future<void> _emitBase({String? notice}) async {
    if (!config.isConfigured) {
      _emit(CommunityAccountPhase.unconfigured, notice: notice);
      return;
    }
    final session = await _readSession();
    if (session == null) {
      _emit(CommunityAccountPhase.disconnected, notice: notice);
    } else if (session.reauthRequired || _hasForeignIssuer(session)) {
      _emit(
        CommunityAccountPhase.reauthRequired,
        account: session.info,
        notice: notice,
      );
    } else {
      _emit(
        CommunityAccountPhase.connected,
        account: session.info,
        notice: notice,
      );
    }
  }

  // ── 로그인 시작 ────────────────────────────────────────────

  /// PKCE 대기 로그인을 **먼저** 보안 저장소에 저장한 뒤 외부 브라우저로 authorize 주소를 연다.
  Future<CommunityStartOutcome> startLogin() async {
    if (!config.isConfigured) {
      await _emitBase();
      return CommunityStartOutcome.unconfigured;
    }
    // Browser launch bypasses the HTTP client; honor the same observed outage.
    // With no recorded outage, OAuth keeps its normal immediate start.
    if (await CloudAvailability.shared?.coolingDown() ?? false) {
      await _emitBase(notice: '서버 연결이 지연되고 있습니다. 상단 안내의 재확인 시간까지 기다려 주세요.');
      return CommunityStartOutcome.coolingDown;
    }
    final verifier = CommunityPkce.generateVerifier(_random);
    final pending = _PendingLogin(
      attemptId: CommunityPkce.randomToken(16, _random),
      verifier: verifier,
      startedAt: _now(),
    );
    await _storage.write(key: pendingLoginKey, value: pending.encode());
    final url = buildAuthorizeUri(CommunityPkce.challengeFor(verifier));
    final session = await _readSession();
    _emit(CommunityAccountPhase.awaitingBrowser, account: session?.info);
    var launched = false;
    try {
      launched = await _launcher(url);
    } catch (_) {
      launched = false;
    }
    if (!launched) {
      await _storage.delete(key: pendingLoginKey);
      await _emitBase(notice: '브라우저를 열지 못했습니다. 다시 시도해 주세요.');
      return CommunityStartOutcome.launchFailed;
    }
    return CommunityStartOutcome.launched;
  }

  Uri buildAuthorizeUri(String challenge) => config.authUri('authorize', {
    'provider': 'kakao',
    'redirect_to': CommunityAuthConfig.redirectUri,
    'code_challenge': challenge,
    'code_challenge_method': 's256',
  });

  /// 브라우저에서 돌아오지 않은 로그인을 버린다.
  Future<void> cancelPendingLogin() async {
    await _storage.delete(key: pendingLoginKey);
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
    return future.whenComplete(() => _linkInFlight = null);
  }

  Future<CommunityLinkOutcome> _handleCallback(CommunityCallback cb) async {
    final fingerprint = sha256
        .convert(utf8.encode('${cb.kind.name}|${cb.code ?? cb.errorCode}'))
        .toString();
    // 이미 소비한 링크는 대기 로그인이 새로 있어도 다시 쓰지 않는다(재전달·최근 앱 복원).
    if (await _storage.read(key: consumedCallbackKey) == fingerprint) {
      return CommunityLinkOutcome.ignoredDuplicate;
    }
    final pending = await _readPending();
    if (pending == null) {
      await _emitBase(notice: '진행 중인 로그인이 없습니다. 로그인을 다시 시작해 주세요.');
      return CommunityLinkOutcome.ignoredNoPending;
    }
    if (_isPendingExpired(pending)) {
      await _storage.delete(key: pendingLoginKey);
      await _emitBase(notice: '로그인 시간이 지났습니다. 로그인을 다시 시작해 주세요.');
      return CommunityLinkOutcome.ignoredExpired;
    }
    // 교환 전에 대기 로그인을 소비한다 — 이후 어떤 경로로 같은 링크가 와도 다시 교환하지 않는다.
    await _storage.write(key: consumedCallbackKey, value: fingerprint);
    await _storage.delete(key: pendingLoginKey);

    switch (cb.kind) {
      case CommunityCallbackKind.cancelled:
        await _emitBase(notice: '카카오 로그인을 취소했습니다.');
        return CommunityLinkOutcome.cancelled;
      case CommunityCallbackKind.error:
      case CommunityCallbackKind.notOurs:
        await _emitBase(notice: '카카오 로그인을 마치지 못했습니다. 로그인을 다시 시작해 주세요.');
        return CommunityLinkOutcome.failed;
      case CommunityCallbackKind.code:
        break;
    }

    final existing = await _readSession();
    _emit(CommunityAccountPhase.exchanging, account: existing?.info);

    final _Tokens tokens;
    try {
      final res = await _post(config.authUri('token', {'grant_type': 'pkce'}), {
        'auth_code': cb.code,
        'code_verifier': pending.verifier,
      });
      if (res.statusCode != 200) {
        final code = _errorCode(res);
        final expired =
            code == 'flow_state_expired' ||
            code == 'flow_state_not_found' ||
            code == 'bad_code_verifier';
        await _emitBase(
          notice: expired
              ? '로그인 확인 시간이 지났거나 이미 사용한 요청입니다. 로그인을 다시 시작해 주세요.'
              : '로그인을 마치지 못했습니다. 로그인을 다시 시작해 주세요.',
        );
        return CommunityLinkOutcome.failed;
      }
      tokens = _Tokens.parse(_body(res), _now());
    } catch (_) {
      // 네트워크 오류로 교환 결과를 모름 — 같은 코드를 다시 교환하지 않는다.
      await _emitBase(notice: '네트워크 오류로 로그인을 마치지 못했습니다. 로그인을 다시 시작해 주세요.');
      return CommunityLinkOutcome.failed;
    }

    return _offerVerifiedTokens(tokens, existing);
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
      await _emitBase(notice: '계정 정보를 확인하지 못했습니다. 다시 로그인해 주세요.');
      return CommunityLinkOutcome.failed;
    }
  }

  Future<CommunityLinkOutcome> _offerVerifiedTokens(
    _Tokens tokens,
    _StoredSession? existing,
  ) async {
    if (_hasForeignAccessIssuer(tokens.access)) {
      await _emitBase(notice: '현재 서버에서 발급한 로그인 정보가 아닙니다.');
      return CommunityLinkOutcome.failed;
    }
    final _User user;
    try {
      final res = await _get(config.authUri('user'), bearer: tokens.access);
      if (res.statusCode != 200) throw const FormatException('user');
      user = _User.parse(_body(res));
    } catch (_) {
      await _logoutLocal(tokens.access);
      await _emitBase(notice: '계정 정보를 확인하지 못했습니다. 로그인을 다시 시작해 주세요.');
      return CommunityLinkOutcome.failed;
    }

    _candidate = _CandidateSession(tokens, user);
    final different =
        existing != null &&
        existing.userId.isNotEmpty &&
        existing.userId != user.id;
    _emit(
      CommunityAccountPhase.confirmRequired,
      account: existing?.info,
      candidate: CommunityCandidate(
        displayName: user.displayName,
        hasEmail: user.hasEmail,
        isDifferentAccount: different,
        kakaoId: user.kakaoId,
      ),
    );
    return CommunityLinkOutcome.confirmRequired;
  }

  Future<bool>? _confirming;

  /// "이 계정으로 연결" — 이때만 세션을 저장한다(한 키에 한 번 쓰기). 한 번에 하나만 실행한다.
  /// 저장에 성공한 뒤에만 후보를 지운다 — 실패하면 확인 화면을 유지해 다시 누를 수 있게 한다
  /// (서버 community_auth_service 의 영속 후보와 같은 동작, 서버 기술일지 2026-10-04 D2-05).
  Future<bool> confirmCandidate() {
    final running = _confirming;
    if (running != null) return running;
    final attempt = _confirmCandidateOnce();
    _confirming = attempt;
    return attempt.whenComplete(() {
      if (identical(_confirming, attempt)) _confirming = null;
    });
  }

  Future<bool> _confirmCandidateOnce() async {
    final revision = ++_accountIdentityRevision;
    final c = _candidate;
    if (c == null) return false;
    final _StoredSession? old;
    try {
      old = await _readSession();
      await _identityChange(
        revision,
        () => _storage.write(key: sessionKey, value: _sessionFor(c).encode()),
      );
    } catch (_) {
      if (identical(_candidate, c)) {
        final cur = state.value;
        _emit(
          CommunityAccountPhase.confirmRequired,
          account: cur.account,
          candidate: cur.candidate,
          notice: '이 기기에 계정을 저장하지 못했습니다. 다시 눌러 주세요.',
        );
      }
      return false;
    }
    if (identical(_candidate, c)) _candidate = null;
    if (old != null && old.accessToken.isNotEmpty) {
      // 바뀐 이전 세션은 이 기기에서만 로그아웃(best effort).
      unawaited(_logoutLocal(old.accessToken));
    }
    await _emitBase(notice: '커뮤니티 계정을 연결했습니다.');
    return true;
  }

  _StoredSession _sessionFor(_CandidateSession c) => _StoredSession(
    accessToken: c.tokens.access,
    refreshToken: c.tokens.refresh,
    expiresAt: c.tokens.expiresAt,
    userId: c.user.id,
    displayName: c.user.displayName,
    hasEmail: c.user.hasEmail,
    connectedAt: _now(),
    reauthRequired: false,
    kakaoId: c.user.kakaoId,
  );

  /// "취소" — 새 세션을 `logout?scope=local` 로 닫고 버린다. 기존 연결은 그대로.
  /// 확정 저장이 진행 중이면 그 결과를 기다린다 — 저장 중인 토큰을 로그아웃시키지 않는다.
  Future<void> cancelCandidate() async {
    final confirming = _confirming;
    if (confirming != null && await confirming) return;
    final c = _candidate;
    _candidate = null;
    if (c != null) await _logoutLocal(c.tokens.access);
    final old = await _readSession();
    await _emitBase(
      notice: old == null ? '연결을 취소했습니다.' : '연결을 취소했습니다. 기존 연결은 그대로입니다.',
    );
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

  /// 이 세션을 만든(로그인 확정) 시각. 철회 요청 뒤 새로 로그인한 세션을 구별하는 데 쓴다(PC `connected_at` 과 같은 뜻). 없으면 null.
  Future<String?> sessionConnectedAt() async =>
      (await _readSession())?.connectedAt?.toUtc().toIso8601String();

  Future<String?> sessionKakaoId() async => (await _readSession())?.kakaoId;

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
    await _sessionLocked(() async {
      final current = await _readSession();
      if (current == null ||
          current.userId != s.userId ||
          current.connectedAt != s.connectedAt) {
        throw const CommunityKakaoIdUnavailable('scope_changed');
      }
      await _storage.write(
        key: sessionKey,
        value: current.copyWith(kakaoId: kakaoId).encode(),
      );
    });
    return kakaoId;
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
    await _retireForeignSession();
    final s = await _readSession();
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
      return await _sessionLocked(() => _refreshLocked(rejected));
    } on IdentityTransitionFailure {
      return const CommunityTokenResult(
        CommunityTokenStatus.temporarilyUnavailable,
      );
    }
  }

  bool _freshEnough(_StoredSession s, String? rejected) {
    if (rejected != null) {
      return s.accessToken != rejected && s.expiresAt.isAfter(_now());
    }
    return s.expiresAt.difference(_now()) > refreshMargin;
  }

  Future<CommunityTokenResult> _refreshLocked(String? rejected) async {
    final s = await _readSession();
    if (s == null || s.reauthRequired) return _fromCurrent(s);
    if (_hasForeignIssuer(s)) return _retireForeignSessionLocked();
    if (_freshEnough(s, rejected)) {
      return CommunityTokenResult(CommunityTokenStatus.ok, s.accessToken);
    }
    final forced = rejected != null;
    final now = _now();
    final stillValid = !forced && s.expiresAt.isAfter(now);
    http.Response res;
    try {
      res = await _post(
        config.authUri('token', {'grant_type': 'refresh_token'}),
        {'refresh_token': s.refreshToken},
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
      final current = await _readSession();
      if (current == null || current.refreshToken != s.refreshToken) {
        return _fromCurrent(current);
      }
      // 회전된 access+refresh 를 한 번에 저장.
      await _storage.write(
        key: sessionKey,
        value: s
            .copyWith(
              accessToken: t.access,
              refreshToken: t.refresh,
              expiresAt: t.expiresAt,
            )
            .encode(),
      );
      return CommunityTokenResult(CommunityTokenStatus.ok, t.access);
    }
    if (_isInvalidGrant(res)) {
      final current = await _readSession();
      if (current == null || current.refreshToken != s.refreshToken) {
        return _fromCurrent(current);
      }
      final revision = ++_accountIdentityRevision;
      try {
        await _identityChange(revision, () async {
          final latest = await _readSession();
          if (latest?.refreshToken != s.refreshToken) {
            throw const IdentityTransitionFailure('identity_changed');
          }
          await _storage.write(
            key: sessionKey,
            value: s.markReauthRequired().encode(),
          );
        });
      } on IdentityTransitionFailure {
        return const CommunityTokenResult(
          CommunityTokenStatus.temporarilyUnavailable,
        );
      }
      if (_candidate == null) {
        await _emitBase(notice: '커뮤니티 계정에 다시 로그인해야 합니다.');
      }
      return const CommunityTokenResult(CommunityTokenStatus.reauthRequired);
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

  // ── 연결 해제 / 초기화 ─────────────────────────────────────

  /// `logout?scope=local`(best effort) 후 로컬 세션 삭제. scope 를 빼면 global(모든 기기) 이므로 항상 local.
  Future<CommunityDisconnectResult> disconnect() async {
    final revision = ++_accountIdentityRevision;
    final inflight = _tokenInFlight;
    if (inflight != null) {
      try {
        await inflight;
      } catch (_) {}
    }
    return _identityChange(revision, () async {
      final candidate = _candidate;
      _candidate = null;
      if (candidate != null) unawaited(_logoutLocal(candidate.tokens.access));
      final s = await _readSession();
      var confirmed = false;
      if (s != null && !s.reauthRequired && s.accessToken.isNotEmpty) {
        var access = s.accessToken;
        if (!s.expiresAt.isAfter(_now())) {
          final t = await getAccessTokenResult();
          access = t.accessToken ?? '';
        }
        if (access.isNotEmpty) confirmed = await _logoutLocal(access);
      }
      await _storage.delete(key: 'community_v3_attestation_pending');
      await _storage.delete(key: sessionKey);
      await _emitBase(
        notice: s == null
            ? null
            : confirmed
            ? '커뮤니티 계정 연결을 해제했습니다.'
            : '이 기기의 연결은 해제했습니다. 서버 로그아웃은 확인하지 못했습니다.',
      );
      return CommunityDisconnectResult(
        hadSession: s != null,
        serverLogoutConfirmed: confirmed,
      );
    });
  }

  /// 실행 모드 변경(`ReportProvider.resetConfig`) — Standalone 커뮤니티 세션·대기 로그인을 지운다.
  /// 서버 로그아웃은 기다리지 않는다(best effort). 토큰을 다른 곳으로 옮기지 않는다.
  Future<void> clearForModeChange() async {
    final revision = ++_accountIdentityRevision;
    return _identityChange(revision, () async {
      final candidate = _candidate;
      _candidate = null;
      final s = await _readSession();
      await _storage.delete(key: 'community_v3_attestation_pending');
      await _storage.delete(key: sessionKey);
      await _storage.delete(key: pendingLoginKey);
      await _storage.delete(key: consumedCallbackKey);
      if (candidate != null) unawaited(_logoutLocal(candidate.tokens.access));
      if (s != null && s.accessToken.isNotEmpty) {
        unawaited(_logoutLocal(s.accessToken));
      }
      await _emitBase();
    });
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

  bool _isPendingExpired(_PendingLogin p) {
    final age = _now().difference(p.startedAt);
    return age.isNegative || age > pendingLoginTtl;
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
    if (!_hasForeignIssuer(await _readSession())) return;
    try {
      await _sessionLocked(_retireForeignSessionLocked);
    } on IdentityTransitionFailure {
      /* no unsafe retirement fallback */
    }
  }

  Future<CommunityTokenResult> _retireForeignSessionLocked() async {
    // 다른 isolate 가 새 로그인을 저장했을 수 있으므로 잠금 뒤 다시 읽는다.
    final current = await _readSession();
    if (!_hasForeignIssuer(current)) return _fromCurrent(current);
    final retired = current!.markReauthRequired();
    final revision = ++_accountIdentityRevision;
    await _identityChange(revision, () async {
      final latest = await _readSession();
      if (latest?.refreshToken != current.refreshToken) {
        throw const IdentityTransitionFailure('identity_changed');
      }
      await _storage.write(key: sessionKey, value: retired.encode());
    });
    _emit(
      CommunityAccountPhase.reauthRequired,
      account: retired.info,
      notice: '커뮤니티 계정으로 다시 로그인해 주세요.',
    );
    return const CommunityTokenResult(CommunityTokenStatus.reauthRequired);
  }

  Future<String?> _safeRead(String key) async {
    try {
      return await _storage.read(key: key);
    } catch (_) {
      return null;
    }
  }

  // ── HTTP ─────────────────────────────────────────────────

  Map<String, String> _headers({String? bearer, bool json = false}) => {
    'apikey': config.publishableKey,
    'Accept': 'application/json',
    if (json) 'Content-Type': 'application/json',
    if (bearer != null) 'Authorization': 'Bearer $bearer',
  };

  Future<http.Response> _post(
    Uri uri,
    Map<String, Object?>? body, {
    String? bearer,
  }) => _withClient(
    (c) => c.post(
      uri,
      headers: _headers(bearer: bearer, json: true),
      body: jsonEncode(body ?? const <String, Object?>{}),
    ),
  );

  Future<http.Response> _get(Uri uri, {String? bearer}) =>
      _withClient((c) => c.get(uri, headers: _headers(bearer: bearer)));

  Future<http.Response> _withClient(
    Future<http.Response> Function(http.Client c) send,
  ) async {
    final client = CloudHttpClient(_client ?? http.Client());
    try {
      return await send(client).timeout(_timeout);
    } finally {
      if (_client == null) client.close();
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
  const _PendingLogin({
    required this.attemptId,
    required this.verifier,
    required this.startedAt,
  });

  String encode() => jsonEncode({
    'v': 1,
    'attempt_id': attemptId,
    'verifier': verifier,
    'started_at': startedAt.millisecondsSinceEpoch,
  });

  static _PendingLogin? decode(String raw) {
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final verifier = j['verifier'] as String? ?? '';
      if (verifier.length < 43) return null;
      return _PendingLogin(
        attemptId: j['attempt_id'] as String? ?? '',
        verifier: verifier,
        startedAt: DateTime.fromMillisecondsSinceEpoch(
          (j['started_at'] as num).toInt(),
        ),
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
String? kakaoMemberId(Map<String, dynamic> user) {
  final identities = user['identities'];
  if (identities is! List) return null;
  final digits = RegExp(r'^[0-9]{1,20}$');
  for (final identity in identities) {
    if (identity is! Map || identity['provider'] != 'kakao') continue;
    final data = identity['identity_data'] is Map
        ? identity['identity_data'] as Map
        : const {};
    for (final value in [data['provider_id'], data['sub'], identity['id']]) {
      if ((value is String || value is int) && digits.hasMatch('$value')) {
        return '$value';
      }
    }
  }
  return null;
}

class _User {
  final String id;
  final String displayName;
  final bool hasEmail;
  final String? kakaoId;
  const _User(this.id, this.displayName, this.hasEmail, this.kakaoId);

  static _User parse(String body) {
    final j = jsonDecode(body) as Map<String, dynamic>;
    final id = j['id'] as String? ?? '';
    if (id.isEmpty) throw const FormatException('user id');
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
      kakaoMemberId(j),
    );
  }
}

class _CandidateSession {
  final _Tokens tokens;
  final _User user;
  const _CandidateSession(this.tokens, this.user);
}

class _StoredSession {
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
    String? accessToken,
    String? refreshToken,
    DateTime? expiresAt,
    String? kakaoId,
  }) => _StoredSession(
    accessToken: accessToken ?? this.accessToken,
    refreshToken: refreshToken ?? this.refreshToken,
    expiresAt: expiresAt ?? this.expiresAt,
    userId: userId,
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

/// isolate 간 토큰 갱신 잠금. body 를 잠금 안에서 실행한다.
typedef CommunityRefreshLock =
    Future<CommunityTokenResult> Function(
      Future<CommunityTokenResult> Function() body,
    );

/// 기본 잠금: community.db 의 lease `auth_refresh`(앱·백그라운드 isolate 가 같은 파일을 쓴다). 파일 잠금은 같은 프로세스의
/// isolate 끼리 막지 못해 SQLite 로 잡는다. 20초 안에 못 잡으면 일시 장애로 본다(세션은 그대로).
/// community.db 를 열 수 없으면(테스트·손상) 잠금 없이 실행한다.
Future<CommunityTokenResult> communityDbRefreshLock(
  Future<CommunityTokenResult> Function() body,
) async {
  CommunityStore store;
  try {
    store = await CommunityStore.open();
  } catch (_) {
    return body();
  }
  final owner = 'auth:${newUuidV4()}';
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (!await store.acquireLease(
    'auth_refresh',
    owner,
    const Duration(seconds: 30),
  )) {
    if (DateTime.now().isAfter(deadline)) {
      return const CommunityTokenResult(
        CommunityTokenStatus.temporarilyUnavailable,
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  try {
    return await body();
  } finally {
    await store.releaseLease('auth_refresh', owner);
  }
}

/// Diagnostics can refresh a JWT even if community.db is unavailable. Android's
/// native file lock coordinates engines without using the broken database.
Future<CommunityTokenResult> defaultCommunityRefreshLock(
  Future<CommunityTokenResult> Function() body,
) async {
  if (!Platform.isAndroid) return communityDbRefreshLock(body);
  const channel = MethodChannel('com.fentanest.mysafetyreport/attestation');
  final owner = newUuidV4();
  final wait = Stopwatch()..start();
  while (wait.elapsed < const Duration(seconds: 30)) {
    final acquired =
        await channel.invokeMethod<bool>('authLockAcquire', {
          'lease_id': owner,
        }) ==
        true;
    if (acquired) {
      try {
        return await body();
      } finally {
        await channel.invokeMethod<void>('authLockRelease', {
          'lease_id': owner,
        });
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  return const CommunityTokenResult(
    CommunityTokenStatus.temporarilyUnavailable,
  );
}

class _IdentityRevision {
  _IdentityRevision(this.owner, this.revision);
  final Object owner;
  int revision;
  bool active = true;
}

Future<CommunityTokenResult> _uncoordinatedAuthLock(
  Future<CommunityTokenResult> Function() body,
) => body();
