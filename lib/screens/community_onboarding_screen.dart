import '../widgets/writer_reconnect_notice.dart' show confirmWriterTakeover;
import '../community/v3/app_runtime.dart';
import '../community/v3/client.dart';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../community/gate/community_account_client.dart';
import '../community/gate/community_gate.dart';
import '../community/kakao_logout.dart';
import '../community/report/setup_progress_reporter.dart';
import '../widgets/community_server_account_card.dart';
import '../services/community_auth_service.dart';
import '../widgets/consent_markdown.dart';
import '../widgets/community_candidate_confirmation.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';
import '../widgets/sr_snack_bar.dart';
import '../services/app_exit.dart';

/// 필수 게이트 온보딩: `[필수] 카카오 인증` + `[필수] 신고내용 공유 동의`.
///
/// - `다음` 은 둘 다 완료 전 비활성. 서버 재검증 실패 시 이동하지 않는다.
/// - 생략·연기 동작 없음. 도움말·개인정보·로그아웃·앱 종료는 항상 가능.
/// - Android back = 앱 종료 (`SystemNavigator.pop()`). 단 설정에서 얹어 연 화면([returnable])은 이 화면만 닫는다.
/// - 동의 proof(M1b/D25): 정식 fresh·reconsent 모두에서 attestation proof를
///   만들어 보낸다. staging 분기로 proof 유무를 가리지 않는다. proof는
///   생성 시점의 정책(버전·해시)과 로그인 epoch에 묶이며, 생성 중 정책이나
///   epoch이 바뀌면 버리고 policy_mismatch로 새 본문을 다시 보인다.
bool isConsentProofStale({
  required String proofPolicyVersion,
  required String proofHash,
  required String? proofLoginEpoch,
  required CommunityPolicy currentPolicy,
  required String? currentLoginEpoch,
}) =>
    proofPolicyVersion != currentPolicy.version ||
    proofHash != currentPolicy.consentTextSha256 ||
    proofLoginEpoch != currentLoginEpoch;

class CommunityOnboardingScreen extends StatefulWidget {
  const CommunityOnboardingScreen({
    super.key,
    this.gate,
    this.auth,
    this.accountClient,
    this.onNext,
    this.privacyLauncher,
    this.onReportsWiped,
    this.clientServer,
    this.onBackToModeSelection,
    this.returnable = false,
  });

  /// 시험 주입용 proof 생성기. null이면 실제 V3 attestation proof를 만든다.
  /// 위젯 시험에서는 attestation 없이 proof 유무·무효화 경로를 검증한다.
  static Future<String> Function(CommunityPolicy policy)? proofForTest;

  final CommunityGate? gate;
  final CommunityAuthService? auth;
  final CommunityAccountClient? accountClient;
  final Future<void> Function()? onNext;
  final Future<bool> Function(Uri uri)? privacyLauncher;

  /// 카카오 로그아웃·"지우고 이 계정으로 시작"으로 신고 자료를 지운 뒤(화면 목록 갱신용).
  final Future<void> Function()? onReportsWiped;

  /// Client 모드면 서버 주소·API 키 — 서버 로그인 전 잠금에서 "서버의 커뮤니티 계정" 카드를 연다.
  final ({String baseUrl, String apiKey})? clientServer;
  final VoidCallback? onBackToModeSelection;

  /// 설정 등에서 위에 얹어 연 화면이면 true. 뒤로 가기·X가 앱을 끄지 않고 이 화면만 닫는다.
  final bool returnable;

  @override
  State<CommunityOnboardingScreen> createState() =>
      _CommunityOnboardingScreenState();
}

const _privacyUrl = 'https://safeauth.worklazy.net/privacy.html';

class _CommunityOnboardingScreenState extends State<CommunityOnboardingScreen> {
  bool _consentChecked = false;
  bool _consentSaved = false;

  /// 서버가 이 화면에서 한 동의 저장을 받아들였다(응답 성공). 게이트가 최신 확인으로 동의를 알기 전까지는
  /// 앱에 들어가는 근거가 아니다 — 들어가는 판정은 [_consentActiveOnServer]만 한다.
  bool _consentAccepted = false;

  /// 저장 뒤에 서버 응답을 받아 읽은 횟수 중 '동의가 안 보인' 횟수.
  int _unseenAfterSave = 0;
  bool _recheckBusy = false;

  /// 저장을 받아들인 계정의 지문. 계정이 바뀌면 '저장됨' 표식을 비우는 기준이다.
  String? _acceptedFingerprint;

  /// 서버는 저장을 받아들였지만 이 휴대폰의 동의 기록을 남기지 못했다(다시 확인 때 다시 남긴다).
  bool _localRecordFailed = false;

  void _resetSavedMarks() {
    _consentAccepted = false;
    _consentSaved = false;
    _unseenAfterSave = 0;
    _localRecordFailed = false;
    _acceptedFingerprint = null;
    _retryNote = null;
  }

  /// 로그아웃·계정 변경으로 다른 계정이 되면 이전 계정의 '저장됨' 표식을 버린다.
  Future<void> _dropSavedMarksIfAccountChanged() async {
    if (!_consentAccepted && !_consentSaved) return;
    var stale = !_kakaoOk;
    if (!stale) {
      try {
        stale = await _auth.sessionFingerprint() != _acceptedFingerprint;
      } catch (_) {
        // 계정을 확인하지 못하면 '저장됨' 표식을 믿지 않고 비운다(안전한 쪽). 실제 상태는 서버 확인이 다시 알려 준다.
        stale = true;
      }
    }
    if (stale && mounted) setState(_resetSavedMarks);
  }

  Future<bool> _recordLocal(CommunityGate gate) async {
    try {
      await gate.recordConsentAccepted();
      return true;
    } catch (_) {
      return false;
    }
  }
  bool _consentBusy = false;
  String? _consentError;

  /// 중앙이 내려준 지금 동의문(본문 해시 확인됨, 2026-09-27). 카카오 인증 전에는 받을 수 없다.
  CommunityPolicy? _policy;
  String? _policyError;
  bool _policyLoading = false;
  // 동의문은 처음부터 펼쳐 둔다 — 본문을 보지 않고 동의하지 않게(Codex 검수 P1).
  bool _consentExpanded = true;
  bool _nextBusy = false;
  String? _nextError;

  CommunityAuthService get _auth =>
      widget.auth ?? CommunityAuthService.instance;

  @override
  void initState() {
    super.initState();
    _auth.state.addListener(_onAuthChanged);
    _loadPolicy();
  }

  @override
  void dispose() {
    _auth.state.removeListener(_onAuthChanged);
    super.dispose();
  }

  void _onAuthChanged() {
    if (_kakaoOk && _policy == null && !_policyLoading) _loadPolicy();
    unawaited(_dropSavedMarksIfAccountChanged());
  }

  /// 동의문은 앱에 넣어 두지 않고 중앙 `policy` 로 받는다. 카카오 인증 전에는 안내만 보인다.
  Future<void> _loadPolicy() async {
    final client = widget.accountClient;
    if (!_kakaoOk || client == null) {
      if (mounted) setState(() => _policy = null);
      return;
    }
    setState(() {
      _policyLoading = true;
      _policyError = null;
    });
    try {
      final token = await _auth.getAccessToken();
      if (token == null || token.isEmpty) {
        final unavailable =
            _auth.state.value.phase == CommunityAccountPhase.connected;
        throw CommunityAccountError(
          code: unavailable ? 'cloud_unavailable' : 'kakao_required',
          message: unavailable
              ? '서버 연결이 늦어지고 있어요. 잠시 뒤 자동으로 다시 확인해요.'
              : '먼저 카카오 인증을 완료해 주세요.',
          transient: unavailable,
        );
      }
      final policy = await client.policy(accessToken: token);
      if (mounted) setState(() => _policy = policy);
    } on CommunityAccountError catch (e) {
      if (mounted) setState(() => _policyError = e.message);
    } catch (_) {
      if (mounted) {
        setState(() => _policyError = '동의 문서를 불러오지 못했어요. 잠시 뒤 다시 시도해 주세요.');
      }
    } finally {
      if (mounted) setState(() => _policyLoading = false);
    }
  }

  /// 이 계정이 이미 지금 정책(버전·동의문 해시)에 동의해 있는가 — 다른 기기·서버에서 한 동의도 같은 카카오 계정이면 이어진다.
  bool get _consentActiveOnServer {
    final st = widget.gate?.lastStatus;
    return st != null &&
        st.consentState == 'active' &&
        st.requiredPolicyVersion.isNotEmpty &&
        st.consentPolicyVersion == st.requiredPolicyVersion &&
        st.grantConsentTextSha256 == st.consentTextSha256;
  }

  /// 이 휴대폰의 동의 기록을 남기지 못했으면 서버에 동의가 보여도 끝난 것이 아니다 — 기록이 없으면 로컬 철회 표시가
  /// 남거나 소급 공유가 빠진다(게이트도 같은 이유로 열리지 않는다, `community_gate.dart` `_flushConsentRecord`).
  /// 기록을 다시 남긴 뒤에도 이번 서버 확인이 끝날 때까지 확인 카드를 유지한다.
  bool get _consentDone =>
      _kakaoOk &&
      !_consentBusy &&
      !_recheckBusy &&
      !_localRecordFailed &&
      (_consentSaved || _consentActiveOnServer);

  /// 저장은 받아들여졌지만 게이트가 아직 동의를 확인하지 못했다.
  bool get _savedAwaitingConfirm => _kakaoOk && _consentAccepted && !_consentDone;

  /// 동의가 없는 것이 아니라 상태를 못 읽었다(서버 확인 전). 이때 동의 체크·버튼을 내밀지 않는다.
  bool get _consentUnknown {
    final gate = widget.gate;
    return _kakaoOk &&
        !_consentAccepted &&
        !_consentDone &&
        gate != null &&
        gate.lastStatus == null &&
        gate.state.state == 'cloud_unavailable';
  }

  String get _docText {
    if (!_kakaoOk) return '카카오 인증을 마치면 동의 문서를 불러와요.';
    if (_policy != null) return _policy!.consentText;
    if (_policyError != null) return _policyError!;
    return '동의 문서를 불러오는 중...';
  }

  bool get _kakaoOk =>
      _auth.state.value.phase == CommunityAccountPhase.connected;

  bool get _revokePending => widget.gate?.state.state == 'revoke_pending';

  bool get _canGoNext => _kakaoOk && _consentDone && !_revokePending;

  String? get _blockedReason {
    if (_revokePending) {
      return '철회가 끝나면 카카오 로그인부터 다시 시작할 수 있어요.';
    }
    if (_kakaoOk && (_savedAwaitingConfirm || _consentUnknown)) {
      return '서버 확인이 끝나면 다음으로 넘어갈 수 있어요.';
    }
    if (!_kakaoOk && !_consentDone) {
      return '카카오 인증과 신고내용 공유 동의를 모두 마치면 다음으로 넘어갈 수 있어요.';
    }
    if (!_kakaoOk) return '카카오 인증을 마치면 다음으로 넘어갈 수 있어요.';
    if (!_consentDone) return '신고내용 공유 동의를 마치면 다음으로 넘어갈 수 있어요.';
    return null;
  }

  Future<void> _saveConsent() async {
    final gate = widget.gate;
    final client = widget.accountClient;
    if (_consentBusy) return;
    setState(() {
      _consentBusy = true;
      _consentError = null;
    });
    try {
      if (client == null || gate == null) {
        throw const CommunityAccountError(
          code: 'unconfigured',
          message: '커뮤니티 서버 설정이 없어 동의를 저장할 수 없어요.',
        );
      }
      final token = await _auth.getAccessToken();
      if (token == null || token.isEmpty) {
        final unavailable =
            _auth.state.value.phase == CommunityAccountPhase.connected;
        throw CommunityAccountError(
          code: unavailable ? 'cloud_unavailable' : 'kakao_required',
          message: unavailable
              ? '서버 연결이 늦어지고 있어요. 잠시 뒤 자동으로 다시 확인해요.'
              : '먼저 카카오 인증을 완료해 주세요.',
          transient: unavailable,
        );
      }
      if (gate.appMode == 'unselected' || gate.clientAccountLocked) {
        // 모드를 고르기 전이거나 서버와 다른 카카오 계정이면 동의를 저장하지 않는다(엉뚱한 표시·계정 방지).
        throw const CommunityAccountError(
          code: 'consent_blocked',
          message: '지금은 동의를 저장할 수 없어요. 안내에 따라 먼저 계정을 맞춰 주세요.',
        );
      }
      final fingerprintAtSave = await _auth.sessionFingerprint();
      final policy = _policy;
      if (policy == null) {
        throw const CommunityAccountError(
          code: 'policy_missing',
          message: '동의 문서를 먼저 불러와 주세요.',
        );
      }
      // 화면에 보인 본문의 (버전, 해시) 그대로 보낸다. 그 사이 중앙 정책이 바뀌었으면 policy_mismatch — 새 본문을 다시 보인다.
      // M1b/D25: 정식 fresh·reconsent 모두 proof를 만들어 보낸다. staging
      // 분기로 proof 유무를 가리지 않는다(프로토콜 선택 분리).
      final proofPolicyVersion = policy.version;
      final proofHash = policy.consentTextSha256;
      final proofEpoch = (await _auth.workLogIdentity())?.loginEpoch;
      final proofRunner =
          CommunityOnboardingScreen.proofForTest ?? V3AppRuntime.consentProof;
      final proof = await proofRunner(policy);
      // 정책 판본·epoch 무효화: 생성 중 화면 정책이나 로그인 epoch이 바뀌면
      // 이전 proof를 버린다. 서버 policy_mismatch와 같은 처리(새 본문 로드).
      final currentEpoch = (await _auth.workLogIdentity())?.loginEpoch;
      if (isConsentProofStale(
        proofPolicyVersion: proofPolicyVersion,
        proofHash: proofHash,
        proofLoginEpoch: proofEpoch,
        currentPolicy: _policy ?? policy,
        currentLoginEpoch: currentEpoch,
      )) {
        throw const CommunityAccountError(
          code: 'policy_mismatch',
          message: '동의 문서가 바뀌었어요. 새 문서를 확인한 뒤 다시 동의해 주세요.',
        );
      }
      await client.consent(
        proofId: proof,
        accessToken: token,
        policyVersion: policy.version,
        consentTextSha256: policy.consentTextSha256,
        via: gate.isStandalone ? 'mobile_standalone' : 'mobile_client',
      );
      // 설정 단계 보고(4-2): 동의 성공. Client 는 consent_ok 대신 서버 판정(client_server_checked)을 보낸다.
      if (gate.isWriter) {
        unawaited(
          SetupProgressReporter.report(
            stage: 'consent_ok',
            mode: gate.setupMode,
          ),
        );
      }
      // 서버가 저장을 받아들였다. 이 뒤로는 동의를 다시 요구하지 않고, 저장 뒤의 상태를 새로 읽어 확인한다.
      // 이 휴대폰의 기록이 실패해도 저장 실패로 알리지 않는다 — 실패는 따로 알리고 다시 확인 때 다시 남긴다.
      if (mounted) {
        setState(() {
          _consentAccepted = true;
          _unseenAfterSave = 0;
          _acceptedFingerprint = fingerprintAtSave;
        });
      }
      final recorded = await _recordLocal(gate);
      if (mounted) setState(() => _localRecordFailed = !recorded);
      // 읽기 때 게이트가 기록을 한 번 더 시도한다. 아직 못 남겼으면 게이트는 열리지 않는다.
      final read = await gate.refreshAfterChange();
      if (!mounted) return;
      setState(() => _localRecordFailed = gate.consentRecordOutstanding);
      await _applyPostSaveRead(gate, read, recheck: false);
    } on V3Failure catch (e) {
      if (mounted) {
        setState(
          () => _consentError =
              '기기 확인을 마치지 못했어요 (${e.reason ?? e.code}). ${e.retryable ? '잠시 뒤 다시 시도해 주세요.' : 'Play 스토어에서 설치한 앱인지, 휴대폰 상태가 정상인지 확인해 주세요.'}',
        );
      }
    } on CommunityAccountError catch (e) {
      if (e.code == 'policy_mismatch' || e.code == 'consent_outdated') {
        if (mounted) {
          setState(() {
            _consentChecked = false;
            _policy = null;
            _consentError = '동의 문서가 바뀌었어요. 새 문서를 확인한 뒤 다시 동의해 주세요.';
          });
        }
        await _loadPolicy();
      } else if (mounted) {
        setState(() => _consentError = e.message);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _consentError = '동의를 저장하지 못했어요. 다시 시도해 주세요.');
      }
    } finally {
      if (mounted) setState(() => _consentBusy = false);
    }
  }

  /// 저장 뒤에 읽은 결과를 화면 상태로 옮긴다. 동의 완료 판정은 정책 버전·동의문 해시까지 맞아야 한다.
  Future<void> _applyPostSaveRead(
    CommunityGate gate,
    bool read, {
    required bool recheck,
  }) async {
    if (!mounted) return;
    if (_consentActiveOnServer) {
      setState(() => _consentSaved = true);
      return;
    }
    if (!read) return;
    final st = gate.lastStatus;
    if (st != null && st.consentState == 'active') {
      // 서버에는 동의가 있지만 지금 정책의 것이 아니다 — 그 사이 동의문이 바뀌었다. 새 문서를 보인다.
      setState(() {
        _consentAccepted = false;
        _unseenAfterSave = 0;
        _consentChecked = false;
        _policy = null;
        _consentError = '동의 문서가 바뀌었어요. 새 문서를 확인한 뒤 다시 동의해 주세요.';
      });
      await _loadPolicy();
      return;
    }
    if (recheck && _unseenAfterSave + 1 >= 2) {
      // 저장 뒤 두 번 새로 읽었는데도 서버에 동의가 없다 — 서버의 최신 상태가 사실이다. 다시 동의를 받는다.
      setState(() {
        _consentAccepted = false;
        _unseenAfterSave = 0;
        _consentChecked = false;
        _consentError = '서버에서 동의가 확인되지 않았어요. 다시 동의해 주세요.';
      });
    } else {
      setState(() => _unseenAfterSave = recheck ? _unseenAfterSave + 1 : 1);
    }
  }

  /// 남은 시간(`00:26 뒤`)과 헷갈리지 않게 '오전/오후 N:MM'으로 쓴다.
  String _clockNote(String tail) {
    final now = TimeOfDay.now();
    final h12 = now.hourOfPeriod == 0 ? 12 : now.hourOfPeriod;
    final mm = now.minute.toString().padLeft(2, '0');
    final period = now.period == DayPeriod.am ? '오전' : '오후';
    return '$period $h12:$mm에 $tail';
  }

  /// 저장은 받아들여졌는데 아직 확인이 안 됐을 때 사용자가 누르는 다시 확인.
  /// 저장 뒤 두 번째로 **실제로 새로 읽었는데도** 서버에 동의가 없으면 다시 동의를 받는다.
  /// 공유 읽기 캐시를 비우고 읽으므로 캐시 응답을 읽기로 세지 않는다. 서버 대기 중이면 읽지 않는다.
  Future<void> _recheckSaved() async {
    final gate = widget.gate;
    if (gate == null || _recheckBusy) return;
    setState(() {
      _recheckBusy = true;
      _retryNote = null;
    });
    try {
      if (_localRecordFailed) {
        final recorded = await _recordLocal(gate);
        if (mounted) setState(() => _localRecordFailed = !recorded);
      }
      widget.accountClient?.statusReads?.invalidate();
      final read = await gate.refreshAfterChange();
      if (!mounted) return;
      setState(() => _localRecordFailed = gate.consentRecordOutstanding);
      await _applyPostSaveRead(gate, read, recheck: true);
      if (mounted && _savedAwaitingConfirm && (!read || _localRecordFailed)) {
        setState(
          () => _retryNote = _clockNote(
            _localRecordFailed
                ? '다시 기록했지만 아직 남기지 못했어요.'
                : '다시 확인했지만 서버에서 아직 확인하지 못했어요.',
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => _retryNote = _clockNote('다시 확인하지 못했어요. 잠시 뒤 다시 눌러 주세요.'));
      }
    } finally {
      if (mounted) setState(() => _recheckBusy = false);
    }
  }

  Future<void> _goNext() async {
    final gate = widget.gate;
    if (!_canGoNext || _nextBusy) return;
    setState(() {
      _nextBusy = true;
      _nextError = null;
    });
    try {
      if (gate != null) {
        await gate.requireFresh();
        if (!mounted) return;
        if (!gate.canEnter) {
          setState(() => _nextError = _gateRecoveryMessage(gate));
          return;
        }
      }
      await widget.onNext?.call();
      if (widget.onNext == null && widget.returnable && mounted) {
        Navigator.of(context).maybePop();
      }
    } finally {
      if (mounted) setState(() => _nextBusy = false);
    }
  }

  bool _ownerBusy = false;

  /// 재시도를 누른 뒤 확인이 끝날 때까지 true. 같은 문구만 남고 아무 반응이 없어 보이지 않게 한다.
  bool _retrying = false;

  /// 다시 확인했는데도 막혀 있으면 그 사실과 시각을 보인다.
  String? _retryNote;

  Future<void> _retry(CommunityGate gate) async {
    if (_retrying) return;
    setState(() {
      _retrying = true;
      _retryNote = null;
    });
    String? note;
    try {
      final result = await gate.refreshNow();
      if (!result.canEnter) {
        note = _clockNote('다시 확인했지만 아직 해결되지 않았어요.');
      }
    } catch (_) {
      note = '다시 확인하지 못했어요. 잠시 뒤 다시 눌러 주세요.';
    } finally {
      if (mounted) {
        setState(() {
          _retrying = false;
          _retryNote = note;
        });
      }
    }
  }
  bool _relogBusy = false;

  /// Client 서버 로그인 전 잠금: 설정의 "서버의 커뮤니티 계정" 카드(기존 start/confirm)를 바로 연다.
  /// 관리 권한 없는 키면 카드가 기존 권한 안내를 보인다.
  Future<void> _openServerAccountCard() async {
    final server = widget.clientServer;
    if (server == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          appBar: AppBar(title: const Text('연결된 기기의 카카오 계정')),
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: CommunityServerAccountCard(
              baseUrl: server.baseUrl,
              apiKey: server.apiKey,
            ),
          ),
        ),
      ),
    );
    await widget.gate?.refreshNow();
  }

  /// Client 계정 불일치(7절): 휴대폰의 카카오 세션만 지우고 곧바로 카카오 로그인을 다시 연다
  /// (서버·동의·신고 자료는 건드리지 않는다).
  Future<void> _logoutAndRelogin() async {
    if (_relogBusy) return;
    setState(() => _relogBusy = true);
    try {
      final error = await KakaoLogout.run(
        gate: widget.gate,
        auth: _auth,
        wipes: false,
      );
      if (error != null) {
        if (mounted) showSrSnack(context, error, kind: SrSnackKind.error);
        return;
      }
      await _auth.startLogin();
    } catch (_) {
      if (mounted) {
        showSrSnack(
          context,
          '로그아웃하지 못했어요. 다시 시도해 주세요.',
          kind: SrSnackKind.error,
        );
      }
    } finally {
      if (mounted) setState(() => _relogBusy = false);
    }
  }

  Widget _clientAccountLockBox(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final name = widget.gate?.clientAccountServerName;
    return Card(
      key: const Key('clientAccountMismatch'),
      color: cs.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              name == null
                  ? '서버에 연결한 카카오 계정으로 다시 로그인해 주세요.'
                  : '서버에 연결한 카카오 계정($name)으로 다시 로그인해 주세요.',
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.bold,
                color: cs.onErrorContainer,
              ),
            ),
            const SizedBox(height: 12),
            FilledButton(
              key: const Key('clientAccountRelogin'),
              onPressed: _relogBusy ? null : _logoutAndRelogin,
              child: const Text('로그아웃 후 다시 로그인'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _logout() async {
    final done = await KakaoLogout.confirmAndRun(
      context,
      gate: widget.gate,
      auth: _auth,
      afterWipe: widget.onReportsWiped,
    );
    if (done && mounted) {
      setState(() {
        _resetSavedMarks();
        _consentChecked = false;
      });
    }
  }

  Future<void> _adopt() async {
    final gate = widget.gate;
    if (gate == null || _ownerBusy) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('이 계정으로 새로 시작'),
        content: const Text(
          '이 휴대폰에 남아 있는 다른 카카오 계정의 신고를 모두 지우고, 지금 로그인한 계정으로 새로 시작해요. '
          '신고는 안전신문고에서 처음부터 다시 불러와요(감시 목록은 남아요).',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('지우고 시작'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _ownerBusy = true);
    try {
      final error = await KakaoLogout.adopt(
        gate: gate,
        auth: _auth,
        afterWipe: widget.onReportsWiped,
      );
      if (error != null && mounted) {
        showSrSnack(context, error, kind: SrSnackKind.error);
      }
    } finally {
      if (mounted) setState(() => _ownerBusy = false);
    }
  }

  Future<void> _openPrivacy() async {
    final uri = Uri.parse(_privacyUrl);
    final launcher = widget.privacyLauncher;
    try {
      final ok = launcher != null
          ? await launcher(uri)
          : await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) {
        showSrSnack(context, '브라우저를 열지 못했어요.', kind: SrSnackKind.error);
      }
    } catch (_) {
      if (mounted) {
        showSrSnack(context, '브라우저를 열지 못했어요.', kind: SrSnackKind.error);
      }
    }
  }

  void _exitOrClose() {
    if (widget.returnable) {
      Navigator.of(context).maybePop();
    } else {
      AppExit.closeThenPop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: widget.returnable,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          if (widget.onBackToModeSelection != null) {
            widget.onBackToModeSelection!();
          } else {
            AppExit.closeThenPop();
          }
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('꼭 필요한 설정'),
          automaticallyImplyLeading: widget.returnable,
          leading: widget.onBackToModeSelection == null
              ? null
              : IconButton(
                  tooltip: '로그인으로 돌아가기',
                  icon: const Icon(Icons.arrow_back),
                  onPressed: widget.onBackToModeSelection,
                ),
          actions: [
            IconButton(
              tooltip: '도움말·개인정보',
              icon: const Icon(Icons.help_outline),
              onPressed: _openPrivacy,
            ),
            IconButton(
              tooltip: widget.returnable ? '닫기' : '앱 종료',
              icon: const Icon(Icons.close),
              onPressed: _exitOrClose,
            ),
          ],
        ),
        body: ListenableBuilder(
          listenable: Listenable.merge([
            _auth.state,
            if (widget.gate != null) widget.gate!,
          ]),
          builder: (context, _) => _body(context),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final gate = widget.gate;
    final gateState = gate?.state.state;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            '카카오 인증과 신고내용 공유 동의를 모두 마치면 다음으로 넘어갈 수 있어요.',
            style: TextStyle(fontSize: 13, height: 1.5),
          ),
          const SizedBox(height: 16),
          if (gateState == 'config_invalid' ||
              (gateState == 'verification_required' &&
                  // 동의 카드가 같은 사실을 이미 알린다(같은 글이 두 번 나오지 않게).
                  !(_savedAwaitingConfirm &&
                      gate!.state.reasons.contains('consent_record_pending'))) ||
              gate?.state.state == 'suspended')
            _recoveryBox(context, gate!),
          if (gateState == 'db_owner_mismatch') _ownerMismatchBox(context),
          if (gateState == 'server_consent_required')
            Card(
              key: const Key('serverConsentRequired'),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '내 서버에서 카카오 로그인과 공유 동의를 마쳐 주세요. 서버에 저장된 자료는 지워지지 않았어요.',
                    ),
                    if (widget.clientServer != null) ...[
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        key: const Key('openServerAccountCard'),
                        icon: const Icon(
                          Icons.manage_accounts_outlined,
                          size: 16,
                        ),
                        label: const Text('연결된 기기의 카카오 계정 열기'),
                        onPressed: _openServerAccountCard,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          if (gateState == 'client_account_mismatch')
            _clientAccountLockBox(context),
          if (gateState == 'revoke_pending')
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    const Text(
                      '철회하는 중이에요. 서버에서 확인될 때까지 앱을 잠그고 자동으로 다시 시도해요. 카카오 로그인이 끊겼다면 아래에서 같은 계정으로 다시 로그인하면 철회가 끝나요.',
                    ),
                    if (gate?.revokeAccountMismatch == true)
                      Padding(
                        key: const Key('revokeAccountMismatch'),
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          '철회 중인 계정${gate?.revokeAccountName == null || gate!.revokeAccountName!.isEmpty ? '' : '(${gate.revokeAccountName})'}으로 로그인해야 철회를 마칠 수 있어요. '
                          '지금 연결된 카카오 계정은 다른 계정이에요. 아래에서 로그아웃한 뒤 철회 중인 계정으로 다시 로그인해 주세요.',
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                    TextButton(
                      onPressed: () => gate?.retryRevocation(),
                      child: const Text('철회 다시 시도'),
                    ),
                  ],
                ),
              ),
            ),
          // The login card stays available while a withdrawal is pending: a lost Kakao session must be
          // renewable, and a successful login finishes the withdrawal.
          _kakaoCard(context),
          const SizedBox(height: 12),
          // 계정 불일치 잠금 중에는 동의 카드를 보이지 않는다(엉뚱한 계정의 동의를 바꾸지 않게).
          if (gateState != 'revoke_pending' &&
              gateState != 'client_account_mismatch')
            _consentCard(context),
          const SizedBox(height: 12),
          if (gate?.writerConflict != null) _writerConflictBox(context),
          if (_kakaoOk && gate?.manifestError != null)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  gate!.manifestError!,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 13,
                  ),
                ),
              ),
            ),
          const SizedBox(height: 16),
          if (_blockedReason != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _blockedReason!,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (_nextError != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _nextError!,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          FilledButton(
            onPressed: _canGoNext && !_nextBusy ? _goNext : null,
            child: _nextBusy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('다음'),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              TextButton.icon(
                icon: const Icon(Icons.logout, size: 16),
                label: const Text('로그아웃'),
                onPressed: _logout,
              ),
              TextButton(
                onPressed: _openPrivacy,
                child: const Text('개인정보 처리 안내'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _requiredTag(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.primaryContainer,
      borderRadius: BorderRadius.circular(SrRadius.md),
    ),
    child: Text(
      '[필수]',
      style: TextStyle(
        fontSize: SrFontSize.caption,
        fontWeight: FontWeight.bold,
        color: Theme.of(context).colorScheme.onPrimaryContainer,
      ),
    ),
  );

  Widget _kakaoCard(BuildContext context) {
    final st = _auth.state.value;
    final done = _kakaoOk;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _requiredTag(context),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '카카오 인증',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                  ),
                ),
                Icon(
                  done ? Icons.check_circle : Icons.radio_button_unchecked,
                  color: done
                      ? context.semantic(SrTone.success)
                      : Theme.of(context).disabledColor,
                ),
              ],
            ),
            const SizedBox(height: 8),
            switch (st.phase) {
              CommunityAccountPhase.unconfigured => const Text(
                '이 앱에는 커뮤니티 서버 설정이 없어 연결할 수 없어요.',
                style: TextStyle(fontSize: 13),
              ),
              CommunityAccountPhase.connected => Text(
                '연결된 계정: ${st.account?.displayName ?? '카카오 사용자'}',
                style: const TextStyle(fontSize: 13),
              ),
              CommunityAccountPhase.awaitingBrowser => const Text(
                '브라우저에서 카카오 로그인을 진행 중이에요. 앱으로 돌아오지 않으면 아래 버튼으로 다시 열어 주세요.',
                style: TextStyle(fontSize: 13),
              ),
              CommunityAccountPhase.exchanging => const Row(
                children: [
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  SizedBox(width: 8),
                  Text('계정을 확인하는 중...', style: TextStyle(fontSize: 13)),
                ],
              ),
              CommunityAccountPhase.confirmRequired =>
                CommunityCandidateConfirmation(service: _auth),
              CommunityAccountPhase.preparing => Row(
                children: [
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      st.notice ?? '계정 연결을 준비하고 있어요. 잠시 뒤 다시 시도해 주세요.',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                ],
              ),
              CommunityAccountPhase.reauthRequired => const Text(
                '로그인이 만료됐어요. 다시 로그인해 주세요.',
                style: TextStyle(fontSize: 13),
              ),
              CommunityAccountPhase.disconnected => Text(
                st.notice ?? '카카오 계정으로 로그인해 주세요.',
                style: const TextStyle(fontSize: 13),
              ),
            },
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.login, size: 16),
                    label: Text(
                      done
                          ? '계정 변경'
                          : st.phase == CommunityAccountPhase.exchanging
                          ? '처리 중...'
                          // 브라우저가 닫혀도 다시 열 수 있다(버튼은 눌린다 — '처리 중'으로 보이면 아무도 누르지 않는다).
                          : st.phase == CommunityAccountPhase.awaitingBrowser
                          ? '카카오 로그인 다시 열기'
                          : '카카오 계정으로 연결',
                    ),
                    onPressed: st.phase == CommunityAccountPhase.exchanging
                        ? null
                        : () => _auth.startLogin(),
                  ),
                ),
                if (done) ...[
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: () => _auth.startLogin(),
                    child: const Text('재시도'),
                  ),
                ],
              ],
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const Key('onboardingKakaoSwitchAccount'),
                onPressed: st.phase == CommunityAccountPhase.exchanging
                    ? null
                    : () => _auth.startLogin(switchAccount: true),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('다른 카카오 계정으로 로그인'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _consentWaitCard(BuildContext context) {
    final gate = widget.gate!;
    final saved = _consentAccepted;
    final busy = _consentBusy || _recheckBusy || _retrying;
    final String text;
    if (saved && busy) {
      text = '동의는 저장됐어요. 서버에서 확인하는 중이에요. 다시 동의하지 않아도 돼요.';
    } else if (saved && _localRecordFailed) {
      text = '동의는 서버에 저장됐어요. 이 휴대폰에 기록하지 못했어요. 다시 확인을 눌러 주세요.';
    } else if (saved && !gate.serverWaitActive && _unseenAfterSave > 0) {
      text = '동의는 저장됐지만 서버에서 아직 동의가 보이지 않아요. 잠시 뒤 다시 확인을 눌러 주세요.';
    } else if (saved) {
      text = '동의는 저장됐어요. 서버 확인이 늦어지고 있어요. 다시 동의하지 않아도 돼요.';
    } else {
      text =
          '공유 동의 상태를 지금 확인하지 못했어요. 이미 동의하셨다면 다시 동의하지 않아도 돼요. 연결되면 자동으로 이어져요.';
    }
    return Card(
      key: const Key('consentWaitCard'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _requiredTag(context),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '신고내용 공유 동의',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(text, style: const TextStyle(fontSize: 13, height: 1.4)),
            if (!busy && gate.state.state == 'cloud_unavailable')
              _NextCheckLine(gate: gate),
            if (_retryNote != null && !busy) ...[
              const SizedBox(height: 4),
              Text(
                _retryNote!,
                key: const Key('consentRecheckNote'),
                style: const TextStyle(fontSize: 12.5),
              ),
            ],
            const SizedBox(height: 8),
            OutlinedButton(
              key: const Key('consentRecheck'),
              onPressed: busy
                  ? null
                  : saved
                  ? _recheckSaved
                  : () => _retry(gate),
              child: Text(busy ? '확인 중…' : '다시 확인'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _consentCard(BuildContext context) {
    if (_savedAwaitingConfirm || _consentUnknown) {
      return _consentWaitCard(context);
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _requiredTag(context),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '신고내용 공유 동의',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                  ),
                ),
                Icon(
                  _consentDone
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                  color: _consentDone
                      ? context.semantic(SrTone.success)
                      : Theme.of(context).disabledColor,
                ),
              ],
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: Icon(
                _consentExpanded ? Icons.expand_less : Icons.expand_more,
                size: 16,
              ),
              label: Text(_consentExpanded ? '동의문 접기' : '동의문 전문 보기'),
              onPressed: () =>
                  setState(() => _consentExpanded = !_consentExpanded),
            ),
            if (_consentExpanded) ...[
              const SizedBox(height: 8),
              Container(
                constraints: const BoxConstraints(maxHeight: 240),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  border: Border.all(color: Theme.of(context).dividerColor),
                  borderRadius: BorderRadius.circular(SrRadius.md),
                ),
                child: SingleChildScrollView(
                  child: ConsentMarkdown(text: _docText),
                ),
              ),
            ],
            // 불러오지 못했으면 이 화면에서 다시 받을 수 있게(네트워크·요청 한도 뒤 막히지 않게 — Codex 검수 P2)
            if (_kakaoOk &&
                _policy == null &&
                _policyError != null &&
                !_policyLoading)
              TextButton.icon(
                key: const Key('consentPolicyRetry'),
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('동의 문서 다시 불러오기'),
                onPressed: _loadPolicy,
              ),
            CheckboxListTile(
              value: _consentChecked || _consentDone,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text(
                '위 내용을 모두 읽고 공유에 동의합니다.',
                style: TextStyle(fontSize: 13),
              ),
              onChanged: _consentDone || _policy == null
                  ? null
                  : (v) => setState(() => _consentChecked = v ?? false),
            ),
            if (_consentError != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  _consentError!,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed:
                    _consentChecked &&
                        !_consentDone &&
                        _policy != null &&
                        !_consentBusy
                    ? _saveConsent
                    : null,
                child: _consentBusy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(_consentDone ? '동의 완료' : '동의하고 계속'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _writerConflictBox(BuildContext context) {
    final gate = widget.gate!;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '다른 휴대폰이 이 신고자 이름으로 공유하고 있어요.',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: gate.takingOver
                  ? null
                  : () async {
                      TakeoverOutcome? outcome;
                      if (await confirmWriterTakeover(
                                context,
                                gate,
                                onOutcome: (value) => outcome = value,
                              ) ==
                              false &&
                          context.mounted) {
                        final notice = outcome ==
                                TakeoverOutcome.ambiguousAfterSend
                            ? takeoverCheckingMessage
                            : gate.notice;
                        if (notice != null) {
                          showSrSnack(
                            context,
                            notice,
                            kind: SrSnackKind.error,
                          );
                        }
                      }
                    },
              child: const Text('이 휴대폰으로 공유 옮기기'),
            ),
          ],
        ),
      ),
    );
  }

  /// 게이트 `db_owner_mismatch`: 이 기기의 신고 자료가 지금 로그인한 카카오 계정의 것이 아니다.
  Widget _ownerMismatchBox(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const Key('communityOwnerMismatch'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.gate!.state.reasons.contains('data_owner_quarantined')
                  ? '이 휴대폰의 신고가 누구 것인지 확인할 수 없어 그대로 보관 중이에요.'
                  : '이 휴대폰의 신고는 다른 카카오 계정의 것이에요.',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: cs.error,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              '지금 계정으로 쓰려면 남아 있는 신고를 지우고 새로 시작해야 해요. '
              '원래 계정의 신고를 지키려면 로그아웃한 뒤 원래 계정으로 로그인하세요.',
              style: TextStyle(fontSize: 12.5, height: 1.4),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                FilledButton(
                  key: const Key('communityOwnerAdopt'),
                  onPressed: _ownerBusy ? null : _adopt,
                  child: const Text('신고를 지우고 이 계정으로 시작'),
                ),
                OutlinedButton(
                  key: const Key('communityOwnerLogout'),
                  onPressed: _ownerBusy ? null : _logout,
                  child: const Text('로그아웃(신고는 그대로 둠)'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _recoveryBox(BuildContext context, CommunityGate gate) {
    final s = gate.state.state;
    final title = switch (s) {
      'config_invalid' => '커뮤니티 서버 설정에 문제가 있어요.',
      'suspended' => '커뮤니티 이용이 정지된 계정이에요.',
      _ => _gateRecoveryMessage(gate),
    };
    final busy = _retrying || gate.isChecking;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
            ),
            if (gate.notice != null) ...[
              const SizedBox(height: 4),
              Text(gate.notice!, style: const TextStyle(fontSize: 12.5)),
            ],
            if (_retryNote != null && !busy) ...[
              const SizedBox(height: 4),
              Text(
                _retryNote!,
                key: const Key('communityGateRetryNote'),
                style: const TextStyle(fontSize: 12.5),
              ),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton(
                  key: const Key('communityGateRetry'),
                  onPressed: busy ? null : () => _retry(gate),
                  child: busy
                      ? const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            SizedBox(width: 8),
                            Text('확인 중…'),
                          ],
                        )
                      : const Text('재시도'),
                ),
                OutlinedButton(onPressed: _logout, child: const Text('로그아웃')),
                OutlinedButton(
                  onPressed: _exitOrClose,
                  child: Text(widget.returnable ? '닫기' : '앱 종료'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _gateRecoveryMessage(CommunityGate gate) {
    final reasons = gate.state.reasons;
    // 휴대폰 안의 문제는 서버 문제처럼 보이지 않게 먼저 가린다(2026-11-08 폴드: 서버는 정상이었다).
    if (reasons.contains('local_db_unavailable')) {
      return '이 휴대폰에 저장된 신고를 지금 열지 못했어요. 재시도를 눌러 주세요. '
          '로그아웃해도 신고는 지워지지 않아요. (local_db_unavailable)';
    }
    if (reasons.contains('local_check_failed')) {
      return '이 휴대폰에서 확인하는 중 문제가 생겼어요. 재시도를 눌러 주세요. (local_check_failed)';
    }
    if (reasons.contains('consent_record_pending')) {
      return '이 휴대폰에 동의 기록을 남기지 못했어요. 재시도를 눌러 주세요.';
    }
    if (!gate.isChecked) return '필요한 설정을 확인하고 있어요. 잠시만 기다려 주세요.';
    if (reasons.contains('data_owner_unverified')) {
      if (reasons.contains('kakao_id_missing') ||
          reasons.contains('user_mismatch')) {
        return '로그인한 카카오 계정의 회원번호를 확인하지 못했어요. 다시 시도하거나 로그아웃한 뒤 다시 로그인해 주세요.';
      }
      if (reasons.contains('auth_unavailable')) {
        return '카카오 로그인 정보를 확인하지 못했어요. 연결 상태를 확인한 뒤 다시 시도해 주세요.';
      }
      return '이 휴대폰의 신고가 로그인한 계정의 것인지 확인하지 못했어요. 다시 시도해 주세요.';
    }
    return '서버에서 필수 설정을 확인하지 못했어요. 다시 시도해 주세요.';
  }
}

/// 다음 확인까지 남은 시간. 기존 배너와 같은 형식이고, 1초마다 화면만 다시 그린다(서버 요청 없음).
class _NextCheckLine extends StatefulWidget {
  const _NextCheckLine({required this.gate});
  final CommunityGate gate;
  @override
  State<_NextCheckLine> createState() => _NextCheckLineState();
}

class _NextCheckLineState extends State<_NextCheckLine> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final at = widget.gate.nextCloudAttempt;
    if (at == null) return const SizedBox.shrink();
    final seconds = at.difference(DateTime.now()).inSeconds.clamp(0, 8640000);
    final clock =
        '${(seconds ~/ 60).toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}';
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Text(
        seconds == 0 ? '잠시 뒤 다시 확인해요.' : '$clock 뒤 다시 확인해요.',
        style: const TextStyle(fontSize: 12.5),
      ),
    );
  }
}
