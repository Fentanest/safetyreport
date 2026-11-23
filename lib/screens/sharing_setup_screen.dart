// 지도 탭의 "지도에 자료 공유하기" 버튼으로 여는 공유 설정 화면.
//
// 순서: 206 카카오 로그인 → 206 카카오 번호 == 폰 DB 주인 검사 → 동의문 →
// 최종 동의 → 기기 확인·consent 저장·연결 등록 → 공유 시작.
// 각 단계의 실패는 이 화면에만 보인다. 개인 사용은 계속된다.
//
// - 연동 끊기 버튼은 없다(카카오 쪽 철회 → 서버에서 삭제, 폰 자료 유지).
// - 버튼을 누르기 전에는 이 화면이 열리지 않으므로 206 요청 0이다.
// - 가짜 "시작됨"을 넣지 않는다: 전송 작업이 설치되지 않았으면 시작하지 않는다.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../community/auth/auth_commit_fence.dart' show AuthFenceWait;
import '../community/community_store.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/gate/community_account_client.dart';
import '../community/gate/community_gate.dart';
import '../community/sharing/sharing_assembly.dart';
import '../community/v3/app_runtime.dart' show V3AppRuntime;
import '../community/v3/client.dart' show V3Failure;
import '../providers/report_provider.dart';
import '../services/app_prefs_keys.dart';
import '../services/community_auth_service.dart';
import '../services/local_owner/direct_kakao_owner.dart';
import '../services/local_owner/local_owner_identity.dart';
import '../services/local_owner/owner_failure_report.dart';
import '../services/standalone_auth_service.dart';
import '../services/local_db_service.dart';
import '../services/server_error_message.dart' show serverErrorMessage;
import '../services/support_links.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';
import '../widgets/sr_snack_bar.dart';
import '../widgets/local_owner_confirmation.dart';

/// 공유 후보의 카카오 번호와 이미 확인한 폰 DB 주인을 대조한다.
enum OwnerLinkDecision {
  /// 주인이 같다. 후보를 확정해도 된다.
  proceed,

  /// 폰 DB 주인이 비었다. 앱에서 직접 주인 확인이 필요하다.
  unverified,

  /// 다른 주인의 DB다. 후보 세션만 닫고 올바른 계정을 안내한다.
  mismatch,

  /// 번호를 알 수 없다. 다시 시도한다.
  unknown,
}

OwnerLinkDecision decideOwnerLink(String? candidateKakaoId, String? dbOwner) {
  if (candidateKakaoId == null || candidateKakaoId.isEmpty) {
    return OwnerLinkDecision.unknown;
  }
  if (dbOwner == null || dbOwner.isEmpty) return OwnerLinkDecision.unverified;
  if (candidateKakaoId == dbOwner) return OwnerLinkDecision.proceed;
  return OwnerLinkDecision.mismatch;
}

class SharingSetupScreen extends StatefulWidget {
  const SharingSetupScreen({
    super.key,
    this.gate,
    this.auth,
    this.accountClient,
    this.store,
    this.proofBuilder,
    this.starter,
    this.progressReader,
    this.dbOwner,
    this.localDatasetId,
    this.officialUsername,
    this.recordConsent,
    this.localOwner,
  });

  static Future<void> open(BuildContext context, {WidgetBuilder? builder}) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute(builder: builder ?? (_) => const SharingSetupScreen()),
      );

  final CommunityGate? gate;
  final CommunityAuthService? auth;
  final DirectKakaoOwner? localOwner;
  final CommunityAccountClient? accountClient;
  final CommunityStore? store;

  /// 시험 주입용 기기 확인. null이면 실제 V3 증명을 만든다.
  final Future<String> Function(CommunityPolicy policy)? proofBuilder;

  /// 시험 주입용 공유 시작·진행 읽기. null이면 [SharingStarter]의 설치값을 쓴다.
  final ShareUploadStarter? starter;
  final ShareProgressReader? progressReader;

  /// 시험 주입용 폰 DB 주인. null이면 실제 [LocalDbService.dbOwner].
  final Future<String?> Function()? dbOwner;

  /// 시험 주입용 로컬 데이터셋 ID. null이면 저장소에서 읽는다.
  final Future<String> Function()? localDatasetId;

  /// 시험 주입용 관측 기록. null이면 실제 저장소에 쓴다(위젯 시험의 FakeAsync
  /// 영역에서는 실제 SQLite I/O가 멈출 수 있어 시험에서 주입한다).
  final Future<void> Function(ShareUploadScope scope)? recordConsent;

  /// 시험 주입용 공식 계정. null이면 [ReportProvider]의 설정값을 쓴다.
  final String? officialUsername;

  @override
  State<SharingSetupScreen> createState() => _SharingSetupScreenState();
}

class _SharingSetupScreenState extends State<SharingSetupScreen> {
  CommunityAuthService get _auth =>
      widget.auth ?? CommunityAuthService.instance;
  CommunityGate get _gate => widget.gate ?? context.read<CommunityGate>();

  bool _consentChecked = false;
  bool _busy = false;
  bool _ownerReauthRequired = false;
  String? _error;

  /// 서버가 이 로그인을 받지 않았다(401, 403 kakao_required). 동의 단계의 안내가
  /// "다시 로그인해 주세요"이므로 그 자리에 로그인 버튼을 보인다.
  bool _loginRefused = false;
  String? _rejectedPolicyToken;

  /// 서버는 동의 저장을 받았지만 이 휴대폰의 동의 기록을 남기지 못했다(P3-1).
  /// 조용히 삼키지 않고 화면에 알린다. 다음 확인 때 게이트가 다시 남긴다.
  bool _localRecordFailed = false;

  /// 이미 공유 중이라 진행 화면으로 들어왔다(진행값을 아직 못 읽었어도 동의 화면으로 돌아가지 않는다).
  bool _alreadySharing = false;
  CommunityPolicy? _policy;
  CommunityAccountStatus? _existingConsent;
  String? _policyError;
  bool _policyLoading = false;
  ShareUploadScope? _scope;
  ShareUploadProgress? _progress;
  bool _starting = false;
  Timer? _progressTimer;
  int _flowId = 0;
  CommunityCandidate? _checkedCandidate;
  bool _isLoginScreenMounted() => mounted;
  late final _loginScreen = _isLoginScreenMounted;
  CommunityCandidate? get _sharingCandidate =>
      _auth.sharingSetupCandidate(_loginScreen);
  String? _candidateOfficial;
  String? _candidateDbPath;

  @override
  void initState() {
    super.initState();
    _auth.state.addListener(_onAuthChanged);
    final phase = _auth.state.value.phase;
    // 이미 공유 중이면 진행 화면부터 보인다.
    if (_sharingCandidate case final candidate?) {
      _checkCandidate(candidate);
    } else if (phase == CommunityAccountPhase.connected) {
      _afterLogin();
    }
  }

  @override
  void dispose() {
    _progressTimer?.cancel();
    _auth.state.removeListener(_onAuthChanged);
    unawaited(_auth.cancelSharingSetupLogin(_loginScreen));
    super.dispose();
  }

  void _onAuthChanged() {
    final phase = _auth.state.value.phase;
    final candidate = _sharingCandidate;
    if (candidate != null && !identical(candidate, _checkedCandidate)) {
      unawaited(_checkCandidate(candidate));
    } else if (phase == CommunityAccountPhase.connected && !_starting) {
      unawaited(_afterLogin());
    }
  }

  bool get _kakaoOk =>
      _checkedCandidate != null ||
      _auth.state.value.phase == CommunityAccountPhase.connected;

  String get _official =>
      widget.officialUsername ?? context.read<ReportProvider>().standaloneUsername;

  Future<bool> _candidateCurrent(CommunityCandidate candidate) async {
    if (!mounted || _checkedCandidate != candidate ||
        !identical(_sharingCandidate, candidate) ||
        _candidateOfficial != _official) {
      return false;
    }
    final path = await LocalDbService.getDbPath();
    final owner = await (widget.dbOwner ?? LocalDbService.dbOwner)();
    return mounted && _checkedCandidate == candidate &&
        _candidateOfficial == _official && _candidateDbPath == path &&
        owner == candidate.kakaoId &&
        identical(_sharingCandidate, candidate);
  }

  Future<void> _showCandidateConsent(CommunityCandidate candidate) async {
    final official = _official;
    final path = await LocalDbService.getDbPath();
    if (!mounted || !identical(_sharingCandidate, candidate)) return;
    setState(() {
      _checkedCandidate = candidate;
      _candidateOfficial = official;
      _candidateDbPath = path;
      _policy = null;
      _existingConsent = null;
      _consentChecked = false;
    });
    await _loadPolicy();
  }

  /// 206 후보 세션의 카카오 번호가 폰 DB 주인과 같은지 본다.
  /// 다르면 후보 세션만 닫고 올바른 계정을 안내한다(주인 기록은 바꾸지 않는다).
  Future<void> _checkCandidate(CommunityCandidate candidate) async {
    final flow = ++_flowId;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final owner =
          await (widget.dbOwner ?? LocalDbService.dbOwner)();
      if (!mounted ||
          flow != _flowId ||
          !identical(_sharingCandidate, candidate)) {
        return;
      }
      switch (decideOwnerLink(candidate.kakaoId, owner)) {
        case OwnerLinkDecision.proceed:
          await _showCandidateConsent(candidate);
        case OwnerLinkDecision.unverified:
          await _auth.cancelSharingSetupLogin(_loginScreen);
          if (mounted && flow == _flowId) {
            setState(() => _error = '이 휴대폰 자료의 주인을 먼저 확인해 주세요.');
          }
        case OwnerLinkDecision.mismatch:
          await _auth.cancelSharingSetupLogin(_loginScreen);
          if (mounted && flow == _flowId) {
            setState(
              () => _error =
                  '지금 로그인한 카카오 계정은 이 휴대폰 자료의 주인과 달라요. '
                  '자료의 주인 계정으로 로그인해 주세요. '
                  '주인 기록은 바꾸지 않았어요.',
            );
          }
        case OwnerLinkDecision.unknown:
          await _auth.cancelSharingSetupLogin(_loginScreen);
          if (mounted && flow == _flowId) {
            setState(() => _error = '카카오 계정 정보를 읽지 못했어요. 다시 시도해 주세요.');
          }
      }
    } catch (_) {
      if (mounted && flow == _flowId) {
        setState(() => _error = '카카오 계정을 확인하지 못했어요. 다시 시도해 주세요.');
      }
    } finally {
      if (mounted && flow == _flowId) setState(() => _busy = false);
    }
  }

  /// 서버가 이 로그인의 토큰을 받지 않았다(401, 예: 카카오 연결을 끊어 계정이
  /// 지워지는 중). 게이트 확인이 그 토큰을 세션에 돌려준다(진짜 갱신 → 새 토큰,
  /// 또는 다시 로그인 상태). 다시 로그인 상태가 되면 이 화면은 로그인 단계를
  /// 보인다. 이것이 없으면 토큰이 만료될 때까지 동의 단계에 머물렀다.
  static bool _refusesLogin(CommunityAccountError e) =>
      e.isAuth || e.code == 'kakao_required';

  Future<void> _recheckRejectedLogin() async {
    if (!mounted) return;
    await _gate.refreshNow(silent: true);
  }

  /// 로그인 뒤: 동의문을 불러온다(버튼을 누른 뒤이므로 접속해도 된다).
  Future<void> _afterLogin() async {
    if (!mounted) return;
    // 이미 공유 중이면 진행 화면부터.
    if (_gate.canEnter) {
      await _enterProgress();
      return;
    }
    await _loadPolicy();
  }

  Future<void> _startLogin() async {
    if (_busy) return;
    final reauthenticate = _ownerReauthRequired;
    final rejected = _rejectedPolicyToken;
    setState(() {
      _busy = true;
      _error = null;
      _policy = null;
      _existingConsent = null;
      _consentChecked = false;
    });
    try {
      if (_checkedCandidate != null) {
        _checkedCandidate = null;
        await _auth.cancelSharingSetupLogin(_loginScreen);
      }
      if (!mounted) return;
      final official = _official;
      final activeGeneration = StandaloneAuthService.credentialGeneration;
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final configGeneration = prefs.getInt('native_config_generation') ?? 0;
      final epoch = prefs.getString(AppPrefsKeys.officialSessionEpoch);
      Future<Object?> databaseScope() async => widget.dbOwner != null
          ? null
          : LocalDbService.ownerConfirmationScope();
      final database = await databaseScope();
      final dbOwner = widget.dbOwner ?? LocalDbService.dbOwner;
      final member = await dbOwner();
      if (!mounted) return;
      if (member == null || member.isEmpty) {
        setState(() => _error = '이 휴대폰 자료의 주인을 먼저 확인해 주세요.');
        return;
      }
      Future<bool> sameScope() async {
        await prefs.reload();
        return mounted &&
            official == _official &&
            activeGeneration == StandaloneAuthService.credentialGeneration &&
            (prefs.getInt('native_config_generation') ?? 0) ==
                configGeneration &&
            prefs.getString(AppPrefsKeys.officialSessionEpoch) == epoch &&
            await databaseScope() == database &&
            await dbOwner() == member &&
            mounted;
      }

      final owner = widget.localOwner ?? DirectKakaoOwner.instance;
      if (reauthenticate) {
        final result = await owner.verify(
          interaction: localOwnerInteraction(context),
          current: _loginScreen,
          databaseScope: databaseScope,
        );
        if (!mounted) return;
        switch (result) {
          case LocalOwnerCancelled():
            setState(() => _error = '카카오 로그인을 취소했어요.');
            return;
          case LocalOwnerFailure(:final kind):
            setState(() => _error = reportOwnerFailure(kind));
            return;
          case LocalOwnerVerified(:final memberId):
            if (memberId != member) {
              setState(() => _error = '방금 로그인한 카카오 계정은 이 휴대폰 자료의 주인과 달라요.');
              return;
            }
            if (!await owner.accept(result, current: sameScope)) return;
        }
        if (!mounted) return;
        setState(() => _ownerReauthRequired = false);
      }

      final outcome = await _auth.prepareSharingOwnerLogin(
        memberId: member,
        current: _loginScreen,
        scopeCurrent: sameScope,
        localOwner: owner,
        rejectedAccessToken: rejected,
      );
      if (!mounted) return;
      switch (outcome) {
        case SharingOwnerLogin.reused:
        case SharingOwnerLogin.candidate:
          break; // Existing auth state listener continues with consent.
        case SharingOwnerLogin.reauthRequired:
          setState(() => _ownerReauthRequired = true);
        case SharingOwnerLogin.unavailable:
          setState(() => _error = '공유 서버에 연결하지 못했어요. 잠시 뒤 다시 시도해 주세요.');
        case SharingOwnerLogin.rejected:
          setState(
            () => _error = '공유에 필요한 카카오 계정을 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.',
          );
        case SharingOwnerLogin.stale:
          break;
      }
    } catch (_) {
      if (mounted) setState(() => _error = '공유 준비를 마치지 못했어요. 다시 시도해 주세요.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadPolicy() async {
    final client =
        widget.accountClient ?? _gate.accountClient;
    setState(() {
      _policyLoading = true;
      _policyError = null;
      _loginRefused = false;
      _rejectedPolicyToken = null;
    });
    final candidate = _checkedCandidate;
    String? token;
    try {
      token = candidate == null
          ? await _auth.getAccessToken()
          : await _candidateCurrent(candidate)
              ? _auth.sharingCandidateToken(candidate)
              : null;
      if (token == null || token.isEmpty) {
        throw const CommunityAccountError(
          code: 'kakao_required',
          message: '먼저 카카오 인증을 완료해 주세요.',
        );
      }
      if (candidate != null) {
        final status = await client.status(accessToken: token);
        if (!await _candidateCurrent(candidate)) return;
        if (_hasVerifiedConsent(status)) {
          setState(() => _existingConsent = status);
          return;
        }
        setState(() => _existingConsent = null);
      }
      final policy = await client.policy(accessToken: token);
      if (mounted && (candidate == null || await _candidateCurrent(candidate))) {
        setState(() => _policy = policy);
      }
    } on CommunityAccountError catch (e) {
      if (e.isAuth && candidate == null) await _recheckRejectedLogin();
      if (mounted) {
        setState(() {
          _policyError = e.message;
          _loginRefused = _refusesLogin(e);
          _rejectedPolicyToken = _loginRefused ? token : null;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _policyError = '동의 문서를 불러오지 못했어요. 잠시 뒤 다시 시도해 주세요.');
      }
    } finally {
      if (mounted) setState(() => _policyLoading = false);
    }
  }

  bool _hasVerifiedConsent(CommunityAccountStatus status) =>
      status.kakao &&
      (status.consentGrantId?.isNotEmpty ?? false) &&
      hasCurrentConsent(status.toGateInput());

  Widget _buildExistingConsent() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text(
        '이제 앱을 계속 사용할 수 있어요. 전에 동의한 자료 공유를 시작하려고 신고를 전체 확인해요. 확인된 신고부터 차례로 전송해요.',
      ),
      const SizedBox(height: 12),
      FilledButton(
        key: const Key('sharingRecoveryConfirm'),
        onPressed: _starting ? null : _saveConsentAndStart,
        child: Text(_starting ? '시작하는 중...' : '확인'),
      ),
    ],
  );

  static const _startFailed = '공유 시작을 마치지 못했어요. 다시 시도해 주세요.';

  String? _shareGateFailureCode(CommunityGate gate) {
    final state = gate.state;
    if (!state.canEnter) {
      for (final reason in state.reasons) {
        final code = RuntimeDiagnostics.knownShareStartCode(reason);
        if (code != null) return code;
      }
      return RuntimeDiagnostics.knownShareStartCode(state.state);
    }
    return RuntimeDiagnostics.knownShareStartCode(
      gate.writerConnectionBlockCode,
    );
  }

  void _showStartFailure(
    int flow,
    String stage,
    String? code, {
    String message = _startFailed,
    Object? error,
  }) {
    final safeCode =
        RuntimeDiagnostics.knownShareStartCode(code) ??
        'share_start_unexpected';
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.shareStart,
      RuntimeDiagStage.error,
      phase: stage,
      code: safeCode,
      error: error,
    );
    if (mounted && flow == _flowId) {
      setState(() => _error = '$message ($safeCode)');
    }
  }

  /// 최종 동의: 기기 확인 → 동의 저장 → 서버 확인 → 공유 시작.
  Future<void> _saveConsentAndStart() async {
    final gate = _gate;
    final client = widget.accountClient ?? gate.accountClient;
    final existing = _existingConsent;
    if (_busy || _starting || (existing == null && !_consentChecked)) return;
    final flow = ++_flowId;
    setState(() {
      _starting = true;
      _error = null;
    });
    final candidate = _checkedCandidate;
    var stage = 'share_start_session';
    try {
      final token = candidate == null
          ? await _auth.getAccessToken()
          : await _candidateCurrent(candidate)
              ? _auth.sharingCandidateToken(candidate)
              : null;
      if (token == null || token.isEmpty) {
        throw const CommunityAccountError(
          code: 'kakao_required',
          message: '먼저 카카오 인증을 완료해 주세요.',
        );
      }
      if (existing == null) {
        final policy = _policy;
        if (policy == null) {
          throw const CommunityAccountError(
            code: 'policy_missing',
            message: '동의 문서를 먼저 불러와 주세요.',
          );
        }
        // 기기 확인(Play Integrity). 시험에서는 주입된 증명을 쓴다.
        final proofPolicyVersion = policy.version;
        final proofHash = policy.consentTextSha256;
        final proofEpoch = candidate == null
            ? (await _auth.workLogIdentity())?.loginEpoch
            : _auth.sharingCandidateIdentity(candidate)?.loginEpoch;
        stage = 'share_start_proof';
        final proof = await (widget.proofBuilder?.call(policy) ??
            V3AppRuntime.consentProof(
              policy,
              auth: _auth,
              candidate: candidate,
              candidateScope: candidate == null
                  ? null
                  : () => _candidateCurrent(candidate),
            ));
        if (!mounted || flow != _flowId) return;
        final currentEpoch = candidate == null
            ? (await _auth.workLogIdentity())?.loginEpoch
            : await _candidateCurrent(candidate)
                ? _auth.sharingCandidateIdentity(candidate)?.loginEpoch
                : null;
        // 생성 중 정책·로그인 epoch이 바뀌면 버린다(서버 policy_mismatch와 같은 처리).
        // community_onboarding_screen.dart isConsentProofStale과 같은 규칙.
        if (proofPolicyVersion != (_policy ?? policy).version ||
            proofHash != (_policy ?? policy).consentTextSha256 ||
            proofEpoch != currentEpoch) {
          throw const CommunityAccountError(
            code: 'policy_mismatch',
            message: '동의 문서가 바뀌었어요. 새 문서를 확인한 뒤 다시 동의해 주세요.',
          );
        }
        stage = 'share_start_consent';
        await client.consent(
          proofId: proof,
          accessToken: token,
          policyVersion: policy.version,
          consentTextSha256: policy.consentTextSha256,
          via: 'mobile_standalone',
        );
      }
      if (!mounted || flow != _flowId) return;
      stage = 'share_start_session';
      if (candidate != null) {
        if (!await _candidateCurrent(candidate)) {
          throw const AuthFenceWait('sharing_scope_changed');
        }
        final sharing = SharingScope.service;
        if (sharing == null) {
          throw const AuthFenceWait('sharing_status_unavailable');
        }
        // Preparation reads this existing selection during protected confirmation.
        await sharing.markSharingSelected();
        if (!await _candidateCurrent(candidate) ||
            !await _auth.confirmSharingCandidate(
              candidate,
              owner: _loginScreen,
              current: () => mounted && flow == _flowId &&
                  _checkedCandidate == candidate &&
                  _candidateOfficial == _official,
            )) {
          throw const AuthFenceWait('sharing_scope_changed');
        }
        if (!mounted || flow != _flowId) return;
        _checkedCandidate = null;
      }
      // 이 휴대폰의 동의 기록을 남긴다. 실패해도 삼키지 않고 표시한다(P3-1).
      // 다음 확인 때 게이트가 다시 남긴다.
      var recordOk = true;
      if (existing == null) {
        try {
          await gate.recordConsentAccepted();
        } catch (_) {
          recordOk = false;
        }
      }
      if (mounted && flow == _flowId) {
        setState(() => _localRecordFailed = !recordOk);
      }
      stage = 'share_start_gate';
      gate.claimForThisDevice();
      // 저장 뒤 상태를 새로 읽어 확인한다(동의·연결 등록은 같은 경로로 이어진다).
      await gate.refreshAfterChange();
      if (!mounted || flow != _flowId) return;
      if (mounted) {
        setState(() => _localRecordFailed = gate.consentRecordOutstanding);
      }
      final grantId = gate.lastStatus?.consentGrantId;
      if (grantId == null || grantId.isEmpty) {
        setState(() => _error = '서버에서 동의가 확인되지 않았어요. 다시 확인해 주세요.');
        return;
      }
      stage = 'share_start_scope';
      final scope = await _buildScope(grantId);
      if (scope == null) {
        // _buildScope가 이미 구분된 이유(예: 공유 계정 읽기 실패)를 남겼으면
        // 덮지 않는다.
        if (mounted && flow == _flowId && _error == null) {
          setState(() => _error = '공유 시작 정보를 모으지 못했어요. 다시 시도해 주세요.');
        }
        return;
      }
      // 최종 동의가 서버에서 확인된 순간: 원 grant·owner·DB scope를 영속으로
      // 남긴다(전송 작업 유무와 무관한 동의 사실).
      try {
        final recorder =
            widget.recordConsent ??
            (s) async => recordLocalCaptureOrigin(
              store: widget.store ?? await CommunityStore.open(),
              scope: s,
              contributorFingerprint: gate.lastStatus?.fingerprint,
            );
        await recorder(scope);
      } catch (_) {
        // 기록에 실패하면 시작하지 않는다. 다음 기회에 다시 시도한다.
        if (mounted && flow == _flowId) {
          setState(() => _error = '공유 시작 정보를 모으지 못했어요. 다시 시도해 주세요.');
        }
        return;
      }
      stage = 'share_start_job';
      final starter = widget.starter ?? SharingStarter.starter;
      if (starter == null) {
        // 전송 작업이 아직 붙지 않았다. 진행 화면을 보이지 않고 오류로 둔다.
        // 가짜 "시작됨"·"공유하고 있어요."를 보이지 않는다.
        if (mounted && flow == _flowId) {
          setState(() {
            _error = '공유 시작을 준비하고 있어요. 다음 업데이트에서 이어서 할 수 있어요. 동의는 저장됐어요.';
          });
        }
        return;
      }
      if (candidate == null) await SharingScope.service?.markSharingSelected();
      final started = await starter(
        scope,
        reason: existing == null
            ? ShareUploadStartReason.consentGranted
            : ShareUploadStartReason.existingConsentRecoveryConfirmed,
      );
      if (!mounted || flow != _flowId) return;
      if (started == null) {
        // 전송이 시작되지 않았는데 진행 화면을 보이지 않는다(가짜 성공 금지).
        // recovery의 failed와 같은 판정이다.
        _showStartFailure(flow, stage, 'share_job_not_started');
        return;
      }
      setState(() {
        _scope = scope;
        _progress = started;
      });
      _startProgressPoll();
    } on CommunityAccountError catch (error) {
      if (error.isAuth && candidate == null) await _recheckRejectedLogin();
      if (mounted && flow == _flowId) _loginRefused = _refusesLogin(error);
      _showStartFailure(
        flow,
        stage,
        error.code,
        message: error.message,
        error: error,
      );
    } catch (error) {
      final code = switch (error) {
        AuthFenceWait(:final code) || V3Failure(:final code) => code,
        _ => null,
      };
      final gateCode =
          stage == 'share_start_job' && code == 'sharing_not_allowed'
          ? _shareGateFailureCode(gate)
          : null;
      final message = error is V3Failure && stage == 'share_start_proof'
          ? '기기 확인을 마치지 못했어요. ${error.retryable ? '잠시 뒤 다시 시도해 주세요.' : 'Play 스토어에서 설치한 앱인지 확인해 주세요.'}'
          : serverErrorMessage(gateCode, fallback: _startFailed);
      _showStartFailure(
        flow,
        stage,
        gateCode ?? code,
        message: message,
        error: error,
      );
    } finally {
      if (mounted && flow == _flowId) setState(() => _starting = false);
    }
  }

  Future<ShareUploadScope?> _buildScope(String grantId) async {
    final official =
        widget.officialUsername ??
        context.read<ReportProvider>().standaloneUsername;
    final store = widget.store ?? await CommunityStore.open();
    // 공유 범위의 owner는 서버 사용자 UUID다(세션 지문이 아니다). 주입점을 따로 두지
    // 않는다 — 시험도 [auth]로 이 기본 경로를 그대로 탄다.
    final ownerId = await _auth.sessionUserId();
    if (ownerId == null || ownerId.isEmpty) {
      // 공유 계정을 읽지 못했으니 시작하지 않는다. "연동 안 함"이 아니라
      // 읽기 실패로 보여 다음 기회에 다시 시도한다.
      if (mounted) {
        setState(() => _error = '공유 계정을 확인하지 못했어요. 다시 시도해 주세요.');
      }
      return null;
    }
    final fingerprint = await _auth.sessionFingerprint();
    if (fingerprint == null || official.isEmpty) return null;
    final localDatasetId =
        await (widget.localDatasetId?.call() ?? store.localDatasetId());
    return buildShareUploadScope(
      store: store,
      projectNamespace: projectNamespace(
        _auth.config.supabaseUrl,
      ),
      sessionOwnerId: () async => ownerId,
      datasetKey: datasetKeyForOfficialId(official),
      consentGrantId: () => grantId,
      localDatasetId: localDatasetId,
    );
  }

  Future<void> _enterProgress() async {
    final grantId = _gate.lastStatus?.consentGrantId;
    if (!mounted || grantId == null || grantId.isEmpty) return;
    final scope = await _buildScope(grantId);
    if (!mounted || scope == null) return;
    final reader = widget.progressReader ?? SharingStarter.progressReader;
    ShareUploadProgress? progress;
    try {
      progress = await reader?.call(scope);
    } catch (_) {
      // 진행을 읽지 못했다: 이미 공유 중인 사용자에게 동의 화면을 다시 보이지 않고
      // "진행을 불러오지 못함"을 따로 보인다(P3-10). 다음 확인에서 다시 읽는다.
      progress = null;
    }
    if (!mounted) return;
    setState(() {
      _scope = scope;
      _progress = progress;
      _alreadySharing = true;
    });
    _startProgressPoll();
  }

  void _startProgressPoll() {
    _progressTimer?.cancel();
    final scope = _scope;
    final reader = widget.progressReader ?? SharingStarter.progressReader;
    if (scope == null || reader == null) return;
    _progressTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
      try {
        final progress = await reader(scope);
        if (!mounted) return;
        setState(() => _progress = progress);
      } catch (_) {
        // 다음 기회에 다시 읽는다. 실패를 성공·종료로 바꾸지 않는다.
      }
    });
  }

  Future<void> _openCommunityMap() async {
    var ok = false;
    try {
      ok = await launchUrl(
        Uri.parse(SupportLinks.communityMap),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      ok = false;
    }
    if (!ok && mounted) {
      showSrSnack(context, '브라우저를 열지 못했어요. 다시 시도해 주세요.');
    }
  }

  @override
  Widget build(BuildContext context) {
    // 진행값이 실제로 있을 때만 진행 화면을 보인다. scope만 있거나 서버 허용만으로는
    // "공유하고 있어요."를 보이지 않는다(가짜 성공 금지, P2-1).
    final showProgress = _progress != null;
    // 이미 공유 중인데 진행값을 아직 못 읽었으면 동의 화면 대신 안내를 보인다(P3-10).
    final showProgressUnavailable = !showProgress && _alreadySharing;
    return Scaffold(
      appBar: AppBar(title: const Text('지도에 자료 공유하기')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (showProgress)
                _buildProgress()
              else if (showProgressUnavailable)
                Text(
                  '이미 공유하고 있어요. 진행 상황을 지금 불러오지 못했어요. 잠시 뒤 다시 확인해요.',
                  key: const Key('sharingSetupProgressUnavailable'),
                  style: Theme.of(context).textTheme.bodyMedium,
                )
              else if (_sharingCandidate != null && _checkedCandidate == null)
                _buildOwnerCheck()
              else if (!_kakaoOk)
                _buildIntro()
              else if (_existingConsent != null)
                _buildExistingConsent()
              else
                _buildConsent(),
              if (_localRecordFailed) ...[
                const SizedBox(height: 16),
                Text(
                  '동의는 서버에 저장됐어요. 이 휴대폰에 기록하지 못했어요. 다음 확인 때 다시 남겨요.',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 13,
                    height: 1.5,
                  ),
                ),
              ],
              if (_ownerReauthRequired) ...[
                const SizedBox(height: 16),
                const Text('로그인한 지 오래되었거나 연결이 끊겼어요. 자료 주인 계정으로 다시 로그인해 주세요.'),
              ],
              if (_error != null) ...[
                const SizedBox(height: 16),
                Text(
                  _error!,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 13,
                    height: 1.5,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildIntro() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          '내 신고를 지도에 함께 보여주려면 공유 설정이 필요해요.',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.5),
        ),
        const SizedBox(height: 12),
        const Text(
          '공유하면 신고 내용과 처리 결과가 서버에 올라가요.\n'
          '올린 뒤에는 신고를 전체 확인하는 과정이 한 번 시작돼요.\n'
          '공유를 철회하면 서버에 올린 자료가 지워져요. 카카오 연결을 끊으면 계정도 지워져요. 휴대폰 자료는 그대로 남아요.\n'
          '다시 공유하면 전체 자료를 다시 올려요.',
          style: TextStyle(fontSize: 13, height: 1.6),
        ),
        const SizedBox(height: 24),
        FilledButton(
          key: const Key('sharingSetupLogin'),
          onPressed: _busy ? null : () => _startLogin(),
          child: Text(
            _busy
                ? '자료 주인 계정으로 공유를 준비하고 있어요.'
                : _ownerReauthRequired
                ? '다시 로그인'
                : '공유 설정 계속하기',
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          '공유하지 않아도 앱을 계속 쓸 수 있어요.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12, height: 1.5),
        ),
      ],
    );
  }

  Widget _buildOwnerCheck() {
    final candidate = _sharingCandidate;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_busy)
          const Center(child: CircularProgressIndicator())
        else ...[
          const Text(
            '로그인한 카카오 계정이 이 휴대폰 자료의 주인과 같은지 확인하고 있어요.',
            style: TextStyle(fontSize: 14, height: 1.6),
          ),
          if (candidate?.displayName != null) ...[
            const SizedBox(height: 8),
            Text(
              '로그인한 계정: ${candidate!.displayName}',
              style: const TextStyle(fontSize: 13, height: 1.5),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildConsent() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          '공유할 내용을 확인하고 동의해 주세요.',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.5),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: context.sr.surfaceAlt,
            borderRadius: BorderRadius.circular(SrRadius.lg),
            border: Border.all(color: context.sr.border),
          ),
          child: _policyLoading
              ? const Center(child: CircularProgressIndicator())
              : Text(
                  _policy?.consentText ??
                      _policyError ??
                      '동의 문서를 불러오는 중...',
                  style: const TextStyle(fontSize: 13, height: 1.6),
                ),
        ),
        if (_policyError != null) ...[
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: _policyLoading ? null : _loadPolicy,
            child: const Text('동의 문서 다시 불러오기'),
          ),
        ],
        if (_loginRefused || _ownerReauthRequired) ...[
          const SizedBox(height: 8),
          FilledButton(
            key: const Key('sharingSetupConsentLogin'),
            onPressed: _busy ? null : () => _startLogin(),
            child: Text(
              _busy
                  ? '자료 주인 계정으로 공유를 준비하고 있어요.'
                  : _ownerReauthRequired
                  ? '다시 로그인'
                  : '공유 설정 계속하기',
            ),
          ),
        ],
        const SizedBox(height: 12),
        CheckboxListTile(
          value: _consentChecked,
          onChanged: _starting
              ? null
              : (v) => setState(() => _consentChecked = v ?? false),
          title: const Text(
            '위 내용을 확인했고, 내 신고를 지도 공유에 올리는 데 동의해요.',
            style: TextStyle(fontSize: 13, height: 1.5),
          ),
          controlAffinity: ListTileControlAffinity.leading,
          contentPadding: EdgeInsets.zero,
        ),
        const SizedBox(height: 12),
        FilledButton(
          key: const Key('sharingSetupConsent'),
          onPressed: (_consentChecked && !_starting && _policy != null)
              ? _saveConsentAndStart
              : null,
          child: Text(_starting ? '공유를 시작하는 중...' : '최종 동의하고 공유 시작'),
        ),
        const SizedBox(height: 8),
        const Text(
          '동의하면 신고를 전체 확인하는 과정이 시작되고, 확인된 신고부터 차례로 전송해요.',
          style: TextStyle(fontSize: 12, height: 1.5),
        ),
      ],
    );
  }

  Widget _buildProgress() {
    final progress = _progress;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          '공유하고 있어요.',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.5),
        ),
        const SizedBox(height: 12),
        if (progress != null) ...[
          Text(
            '신고 확인 ${progress.checkedReports}건 / '
            '전송 완료 ${progress.completedReports}건 / '
            '전송 대기 ${progress.pendingReports}건',
            style: const TextStyle(fontSize: 13, height: 1.6),
          ),
          const SizedBox(height: 8),
          if (progress.phase == ShareUploadPhase.blocked)
            Text(
              switch (progress.waitReason) {
                ShareUploadWaitReason.userPaused => '일시 멈춤 중이에요.',
                // 예전 전송 기록을 확인하지 못해 완료로 치지 않는 상태(저장소
                // 오류와 구분). 기록을 정리한 뒤 자동으로 이어서 해요.
                ShareUploadWaitReason.historicalEvidenceUnconfirmed =>
                  '예전 기록을 확인하지 못해 완료로 보지 않고 있어요. 저장 기록을 정리한 뒤 자동으로 이어서 해요.',
                _ => '잠시 멈췄어요. 앱을 열면 자동으로 이어서 해요.',
              },
              style: const TextStyle(fontSize: 12, height: 1.5),
            ),
        ] else ...[
          const Text(
            '진행 상태를 불러오는 중...',
            style: TextStyle(fontSize: 13, height: 1.5),
          ),
        ],
        const SizedBox(height: 8),
        const Text(
          '신고가 모이면 커뮤니티 지도에 보여요. 전송이 끝난 것만 "전송 완료"예요.',
          style: TextStyle(fontSize: 12, height: 1.5),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const Key('sharingSetupOpenMap'),
          onPressed: _openCommunityMap,
          icon: const Icon(Icons.open_in_new, size: 18),
          label: const Text('커뮤니티 지도 열기'),
        ),
      ],
    );
  }
}
