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
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../community/auth/auth_commit_fence.dart'
    show AuthFenceWait, AuthTransitionRequired;
import '../community/community_store.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/gate/community_account_client.dart';
import '../community/gate/community_gate.dart';
import '../community/reconfirmation/official_account_reconfirmation.dart';
import '../community/campaign/control/legacy_adoption_intake.dart'
    show PendingAccountChangeRejected, PendingAccountChangeFailure;
import '../community/gate/account_change_contract.dart';
import '../community/sharing/first_share_confirmation.dart';
import '../community/sharing/sharing_assembly.dart';
import '../community/sharing/sharing_recovery.dart';
import '../community/sharing_recovery_texts.dart';
import '../community/sharing_restart_service.dart';
import '../community/update_requirement.dart';
import 'update_required_screen.dart';
import '../community/sharing_restart_state.dart';
import '../community/v3/app_runtime.dart' show V3AppRuntime;
import '../community/v3/client.dart' show V3Failure;
import '../providers/report_provider.dart';
import '../services/app_prefs_keys.dart';
import '../services/app_version.dart';
import '../services/support_device_info.dart';
import '../widgets/external_link.dart';
import '../services/community_auth_service.dart';
import '../services/local_owner/direct_kakao_owner.dart';
import '../services/local_owner/local_owner_identity.dart';
import '../services/local_owner/owner_failure_report.dart';
import '../services/official_ios_failure.dart';
import '../services/standalone_auth_service.dart';
import '../services/local_db_service.dart';
import '../services/server_error_message.dart' show serverErrorMessage;
import '../services/support_links.dart';
import '../services/sync_engine.dart';
import '../services/sync_operation_admission.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';
import '../widgets/sr_snack_bar.dart';
import '../widgets/local_owner_confirmation.dart';
import '../widgets/sharing_restart_notice.dart';
import '../widgets/writer_reconnect_notice.dart' show confirmWriterTakeover;
import 'sharing_reconfirmation_view.dart';
import 'sharing_account_change_view.dart';
import 'settings_screen.dart';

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
    this.reconfirmation,
    this.reconfirmationCandidate,
    this.openOfficialLogin,
    this.openNormalSharing = false,
    this.restart,
    this.openSettings,
  });

  static Future<void> open(BuildContext context, {WidgetBuilder? builder}) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute(builder: builder ?? (_) => const SharingSetupScreen()),
      );

  final OfficialAccountReconfirmation? reconfirmation;
  final ReconfirmationCandidate? reconfirmationCandidate;
  final VoidCallback? openOfficialLogin;
  final bool openNormalSharing;
  final SharingRestartService? restart;

  /// 진행 화면의 [로그인하기]·[설정 열기]가 기존 설정 화면을 여는 길. 시험 주입용.
  final Future<void> Function(BuildContext context, {required bool relogin})?
  openSettings;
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

typedef _SharingLocalScope = ({
  String official,
  String? epoch,
  int configuration,
  int credentials,
  OwnerConfirmationDb? database,
  String? member,
});

class _SharingSetupScreenState extends State<SharingSetupScreen> {
  CommunityAuthService get _auth =>
      widget.auth ?? CommunityAuthService.instance;
  CommunityGate get _gate => widget.gate ?? context.read<CommunityGate>();
  SharingRestartService get _restart =>
      widget.restart ?? SharingRestartService.instance;
  CommunityGate? _restartGate;
  SharingSetupRestartOffer? _restartOffer;
  Object? _restartAccount;
  Object? _restartReadAccount;
  int _restartGeneration = 0;
  bool _awaitedStartup = false;
  bool _recheckedStartup = false;
  bool _restartConfirming = false;

  Object _restartAccountKey() {
    final account = _auth.state.value;
    return (
      account.phase,
      account.settledSessionStamp,
      account.candidate,
      widget.officialUsername ??
          context.read<ReportProvider?>()?.standaloneUsername,
    );
  }

  Future<void> _evaluateRestart() async {
    final generation = ++_restartGeneration;
    if (const {
      SharingStartupPhase.preparing,
      SharingStartupPhase.waitingForWorker,
      SharingStartupPhase.changedFamily,
    }.contains(_restartGate?.sharingStartup)) {
      return;
    }
    final account = _restartAccountKey();
    _restartReadAccount = account;
    final offer = await _restart.evaluateForSharingSetup();
    if (!mounted ||
        generation != _restartGeneration ||
        account != _restartAccountKey()) {
      return;
    }
    setState(() {
      _restartOffer = offer;
      _restartAccount = account;
    });
  }

  void _onRestartStartupChanged() {
    switch (_restartGate?.sharingStartup) {
      case SharingStartupPhase.waitingForWorker ||
          SharingStartupPhase.preparing ||
          SharingStartupPhase.changedFamily:
        _awaitedStartup = true;
      case SharingStartupPhase.ready || SharingStartupPhase.unavailable:
        if (_awaitedStartup && !_recheckedStartup) {
          _recheckedStartup = true;
          unawaited(_evaluateRestart());
        }
      case null:
        break;
    }
  }

  Future<void> _confirmSetupRestart() async {
    final offer = _restartOffer;
    if (_restartConfirming ||
        offer == null ||
        _restartAccount != _restartAccountKey()) {
      return;
    }
    final generation = _restartGeneration;
    bool current() =>
        mounted &&
        generation == _restartGeneration &&
        _restartAccount == _restartAccountKey() &&
        identical(_restartOffer, offer);
    setState(() => _restartConfirming = true);
    try {
      if (await SharingSetupRestartNotice.ask(context) == true && current()) {
        await _restart.confirmSharedHistory(offer, current: current);
        if (current()) {
          if (_restart.state.value == null) {
            await _evaluateRestart();
          } else {
            setState(() => _restartOffer = null);
          }
        }
      }
    } finally {
      if (mounted) setState(() => _restartConfirming = false);
    }
  }

  Widget? _restartNotice(CommunityRestartState? state) {
    if (state != null && state is! CommunityRestartDeletionFirst) {
      return SharingRestartNotice(
        state: state,
        onConfirmRestart: _restart.confirm,
      );
    }
    if (_restartOffer == null || _restartAccount != _restartAccountKey()) {
      return null;
    }
    return SharingSetupRestartNotice(
      onPressed: _restartConfirming ? null : _confirmSetupRestart,
    );
  }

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

  /// 5초 진행 조회가 겹치지 않게 하는 진행 중 가드. 이전 조회가 5초를 넘겨도
  /// 다음 틱이 같은 DB를 동시에 읽지 않는다(잠금 경고·경합 누적 방지).
  bool _pollingProgress = false;
  int _flowId = 0;

  /// 같은 엔진의 다른 동기화가 개인 입장을 쥐고 있어 공유 시작이 밀린 상태.
  /// 빨간 실패가 아니라 대기 안내를 보이고, 그 동기화가 끝나면 스스로 다시 시작한다.
  bool _waitingForSync = false;
  VoidCallback? _waitOwnerListener;
  VoidCallback? _waitRunListener;
  _ShareStartWait? _pendingStartWait;
  bool _retryingStartWait = false;
  CommunityCandidate? _checkedCandidate;
  bool _isLoginScreenMounted() => mounted;
  late final _loginScreen = _isLoginScreenMounted;
  CommunityCandidate? get _sharingCandidate =>
      _auth.sharingSetupCandidate(_loginScreen);
  bool _entryStarted = false;
  bool _ownerVerificationNeeded = false;
  bool _retryBinding = false;
  bool _retryRecoveryLogin = false;
  bool _retryLoginMethod = false;
  DateTime? _bindingRetryAt;
  _SharingLocalScope? _approvedScope;
  ({String owner, String loginEpoch})? _approvedSession;
  CommunityBindingCheck? _bindingConflict;
  OwnerChangeAttempt? _ownerChange;
  OwnerChangeFailure? _ownerChangeFailure;
  Object? _bindingAttemptMarker;
  static const _bindingChanged = '로그인하는 동안 연결 정보가 바뀌었어요. 다시 확인해 주세요.';
  static const _localOwnerMismatch = '지금 로그인한 카카오 계정은 이 휴대폰에 연결된 계정과 달라요.';

  OfficialAccountReconfirmation? _reconfirmation;
  ReconfirmationCandidate? _reconfirmationCandidate;
  ReconfirmationResult? _pendingReconfirmation;
  bool _pendingOfficialChange = false;
  bool _keptSameAccount = false;
  bool _finishedOfficialChange = false;
  bool _checkingOfficialChange = false;
  PendingAccountChangeFailure? _changeReadFailure;
  PendingOfficialChangeReview? _changeReview;
  OfficialAccountChangeInquiry? _officialChangeInquiry;
  String? _previousOfficialUsername;
  bool _inquiryFailed = false;
  bool _readingReconfirmation = true;

  Future<void> _readReconfirmation() async {
    _reconfirmation = widget.reconfirmation;
    _reconfirmationCandidate = widget.reconfirmationCandidate;
    if (_reconfirmation == null && !widget.openNormalSharing &&
        widget.auth == null && widget.officialUsername == null) {
      final provider = context.read<ReportProvider?>();
      if (provider != null) {
        _reconfirmation = context.read<OfficialAccountReconfirmation?>() ??
            OfficialAccountReconfirmation(provider: provider);
        _reconfirmationCandidate = await _reconfirmation?.candidate();
        if (_reconfirmationCandidate == null && mounted) {
          try {
            _keptSameAccount = await _reconfirmation!.resumeKeptSameAccount();
            _finishedOfficialChange = !_keptSameAccount &&
                await _reconfirmation!.resumeFinishedOfficialChange();
            if (!_keptSameAccount && !_finishedOfficialChange) {
              await _readPendingOfficialChange();
            }
          } on FormatException {
            _changeReadFailure = PendingAccountChangeFailure.invalid;
          } on Exception {
            _changeReadFailure = PendingAccountChangeFailure.unavailable;
          }
        }
      }
    }
    if (!mounted) return;
    setState(() => _readingReconfirmation = false);
    _onAuthChanged();
  }

  Future<void> _readPendingOfficialChange() async {
    try {
      _pendingOfficialChange =
          await _reconfirmation?.pendingOfficialChange() != null;
      _changeReadFailure = null;
    } on PendingAccountChangeRejected catch (error) {
      if (error.failure == PendingAccountChangeFailure.personalPending) {
        _pendingReconfirmation =
            const ReconfirmationResult(ReconfirmationOutcome.pending);
        return;
      }
      _changeReadFailure = error.failure;
    } on Exception {
      _changeReadFailure = PendingAccountChangeFailure.unavailable;
    }
  }

  Future<void> _checkPendingOfficialChange() async {
    if (_checkingOfficialChange || _reconfirmation == null) return;
    setState(() => _checkingOfficialChange = true);
    bool current() => mounted;
    try {
      await _readPendingOfficialChange();
      if (!current() || !_pendingOfficialChange || _changeReadFailure != null) return;
      final result = await _reconfirmation!.checkPendingOfficialChange(
        viewCurrent: current,
        chooseMethod: (talk) => current()
            ? localOwnerInteraction(context).chooseMethod(talk)
            : Future.value(),
      );
      if (!current()) return;
      if (result != null && !result.isCurrent) {
        _changeReadFailure = PendingAccountChangeFailure.unavailable;
      } else {
        _changeReview = result;
        _previousOfficialUsername = result?.result is AccountChangeReady
            ? await _reconfirmation!.previousUsernameFor(result!)
            : null;
        if (result?.result is AccountChangeAlreadyCompleted) {
          await _finishReviewedChange(result!, confirmed: false);
        }
      }
    } on PendingAccountChangeRejected catch (error) {
      _changeReadFailure = error.failure;
    } on Exception {
      _changeReadFailure = PendingAccountChangeFailure.unavailable;
    } finally {
      if (mounted) setState(() => _checkingOfficialChange = false);
    }
  }

  Future<void> _keepPendingSameAccount() async {
    final review = _changeReview;
    if (review == null || _checkingOfficialChange || _reconfirmation == null) return;
    setState(() => _checkingOfficialChange = true);
    try {
      final kept = await _reconfirmation!.keepPendingSameAccount(
        review, viewCurrent: () => mounted && identical(_changeReview, review),
      );
      if (!mounted) return;
      if (!kept) {
        setState(() => _changeReadFailure = PendingAccountChangeFailure.unavailable);
        return;
      }
      await _auth.load();
      if (!mounted) return;
      await Navigator.of(context).pushReplacement<void, void>(MaterialPageRoute(
        builder: (_) => const SharingSetupScreen(openNormalSharing: true),
      ));
    } on Exception {
      if (mounted) setState(() => _changeReadFailure = PendingAccountChangeFailure.unavailable);
    } finally {
      if (mounted) setState(() => _checkingOfficialChange = false);
    }
  }

  Future<void> _finishReviewedChange(
    PendingOfficialChangeReview review, {required bool confirmed}
  ) async {
    final kept = await _reconfirmation!.finishOfficialChange(
      review, confirmed: confirmed,
      viewCurrent: () => mounted && identical(_changeReview, review),
    );
    if (!mounted) return;
    if (!kept) {
      setState(() => _changeReadFailure = PendingAccountChangeFailure.unavailable);
      return;
    }
    await _auth.load();
    if (!mounted) return;
    await Navigator.of(context).pushReplacement<void, void>(MaterialPageRoute(
      builder: (_) => const SharingSetupScreen(openNormalSharing: true),
    ));
  }

  Future<void> _confirmReviewedChange() async {
    final review = _changeReview;
    if (review == null || _checkingOfficialChange) return;
    setState(() => _checkingOfficialChange = true);
    try {
      await _finishReviewedChange(review, confirmed: true);
    } on PendingAccountChangeRejected catch (error) {
      if (mounted) setState(() => _changeReadFailure = error.failure);
    } on Exception {
      if (mounted) {
        setState(() => _changeReadFailure = PendingAccountChangeFailure.unavailable);
      }
    } finally {
      if (mounted) setState(() => _checkingOfficialChange = false);
    }
  }

  Future<void> _requestOfficialChangeInquiry() async {
    if (_checkingOfficialChange || _reconfirmation == null) return;
    setState(() {
      _checkingOfficialChange = true;
      _inquiryFailed = false;
    });
    try {
      final inquiry = await _reconfirmation!.inquireOfficialChange(
        review: _changeReview, viewCurrent: () => mounted,
        chooseMethod: (talk) => mounted
            ? localOwnerInteraction(context).chooseMethod(talk)
            : Future.value(),
      );
      if (mounted) setState(() => _officialChangeInquiry = inquiry);
    } on Exception {
      if (mounted) setState(() => _inquiryFailed = true);
    } finally {
      if (mounted) setState(() => _checkingOfficialChange = false);
    }
  }

  Future<void> _openOfficialChangeForm(OfficialAccountChangeInquiry inquiry) async {
    final device = await SupportDeviceInfo.read();
    if (!mounted || !inquiry.isCurrent() || !identical(_officialChangeInquiry, inquiry)) return;
    await openExternalOrCopy(context, SupportLinks.accountChangeInquiry(
      inquiryCode: inquiry.code, deviceModel: device.model,
      appVersion: AppVersion.value ?? '',
    ));
  }

  Widget _buildPendingOfficialChange() {
    final inquiry = _officialChangeInquiry;
    if (inquiry != null && inquiry.isCurrent()) {
      return OfficialAccountChangeInquiryView(
        code: inquiry.code,
        currentUsername: inquiry.currentUsername,
        previousUsername: inquiry.previousUsername,
        copy: () => Clipboard.setData(ClipboardData(text: inquiry.code)),
        openForm: () => _openOfficialChangeForm(inquiry),
      );
    }
    final review = _changeReview;
    return PendingOfficialChangeView(
      result: review?.result,
      currentUsername: review?.currentOfficialUsername ?? '',
      previousUsername: _previousOfficialUsername,
      localConnectionId: review?.source.source.context['connection_id'] as String?,
      failure: _changeReadFailure,
      checking: _checkingOfficialChange,
      inquiryFailed: _inquiryFailed,
      check: _checkPendingOfficialChange,
      keep: _keepPendingSameAccount,
      finish: _confirmReviewedChange,
      inquire: _requestOfficialChangeInquiry,
    );
  }

  @override
  void initState() {
    super.initState();
    _auth.state.addListener(_onAuthChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _restartGate = widget.gate ?? context.read<CommunityGate?>();
      _restartGate?.addListener(_onRestartStartupChanged);
      _onRestartStartupChanged();
      unawaited(_evaluateRestart());
      unawaited(_readReconfirmation());
    });
  }

  @override
  void dispose() {
    _progressTimer?.cancel();
    _cancelSyncWait();
    _restartGate?.removeListener(_onRestartStartupChanged);
    _auth.state.removeListener(_onAuthChanged);
    unawaited(_auth.cancelSharingRecovery(_loginScreen));
    unawaited(_auth.cancelSharingSetupLogin(_loginScreen));
    super.dispose();
  }

  void _onAuthChanged() {
    if (_waitingForSync &&
        (_pendingStartWait?.accountKey != _restartAccountKey() ||
            _auth.state.value.phase == CommunityAccountPhase.reauthRequired ||
            _auth.state.value.phase == CommunityAccountPhase.disconnected)) {
      _cancelSyncWait();
      _flowId++;
      if (mounted) setState(() => _waitingForSync = false);
    }
    if (_restartReadAccount != null &&
        _restartReadAccount != _restartAccountKey()) {
      _restartGeneration++;
      setState(() => _restartOffer = null);
      unawaited(_evaluateRestart());
    }
    if (_readingReconfirmation ||
        _reconfirmationCandidate != null ||
        _pendingReconfirmation != null ||
        _pendingOfficialChange ||
        _changeReadFailure != null) {
      return;
    }
    final phase = _auth.state.value.phase;
    if (_approvedScope != null && _checkedCandidate == null &&
        (phase == CommunityAccountPhase.reauthRequired ||
            phase == CommunityAccountPhase.disconnected)) {
      setState(() {
        _approvedScope = null;
        _existingConsent = null;
        _policy = null;
        _ownerReauthRequired = true;
      });
    }
    if (_entryStarted || _busy || _starting || _waitingForSync) return;
    if (phase == CommunityAccountPhase.connected ||
        phase == CommunityAccountPhase.reauthRequired) {
      unawaited(_startLogin(interactive: false));
    }
  }

  String get _official =>
      widget.officialUsername ?? context.read<ReportProvider>().standaloneUsername;

  Future<_SharingLocalScope> _readLocalScope() async {
    final official = _official;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final epoch = prefs.getString(AppPrefsKeys.officialSessionEpoch);
    if (widget.officialUsername == null) {
      final session = await StandaloneAuthService.storedSession();
      if (session == null || !session.ready ||
          session.username != official || session.epoch != (epoch ?? '')) {
        throw const CommunityAccountError(
          code: 'official_account_required',
          message: '안전신문고에 다시 로그인해 주세요.',
        );
      }
    }
    if (official.trim().isEmpty) {
      throw const CommunityAccountError(
        code: 'official_account_required',
        message: '안전신문고에 다시 로그인해 주세요.',
      );
    }
    if (prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) == true) {
      throw const CommunityAccountError(
        code: 'data_owner_quarantined',
        message: '예전 자료에 연결된 카카오 계정을 확인하지 못해 그대로 두었어요. 백업에서 복원하거나 문의하기로 알려 주세요.',
      );
    }
    final database = widget.dbOwner == null
        ? await LocalDbService.ownerConfirmationScope()
        : null;
    final member = await (widget.dbOwner ?? LocalDbService.dbOwner)();
    return (
      official: official,
      epoch: epoch,
      configuration: prefs.getInt('native_config_generation') ?? 0,
      credentials: StandaloneAuthService.credentialGeneration,
      database: database,
      member: member == null || member.isEmpty ? null : member,
    );
  }

  Future<bool> _localScopeCurrent(_SharingLocalScope scope) async {
    if (!mounted) return false;
    final snapshot = await _readLocalScope();
    return mounted && snapshot == scope;
  }

  Future<bool> _bindingCurrent() async {
    final scope = _approvedScope;
    if (scope == null || !await _localScopeCurrent(scope)) return false;
    final candidate = _checkedCandidate;
    if (candidate != null) {
      return identical(_sharingCandidate, candidate) &&
          candidate.kakaoId == scope.member;
    }
    return await _auth.workLogIdentity() == _approvedSession &&
        _approvedSession != null && mounted;
  }

  Future<bool> _candidateCurrent(CommunityCandidate candidate) async =>
      identical(candidate, _checkedCandidate) &&
      identical(candidate, _sharingCandidate) &&
      candidate.kakaoId == _approvedScope?.member &&
      await _bindingCurrent();

  static bool _refusesLogin(CommunityAccountError e) =>
      e.isAuth || e.code == 'kakao_required';

  Future<void> _recheckRejectedLogin() async {
    if (!mounted) return;
    await _gate.refreshNow(silent: true);
  }

  DirectKakaoOwner get _localOwner => widget.localOwner ?? DirectKakaoOwner.instance;
  CommunityAccountClient get _client => widget.accountClient ?? _gate.accountClient;

  bool get _bindingWaiting => _bindingRetryAt?.isAfter(DateTime.now()) ?? false;

  void _showOwnerLoginFailure(String message) {
    setState(() {
      _error = message;
      _retryLoginMethod = true;
    });
  }

  void _showBindingError(CommunityAccountError error) {
    if (!mounted) return;
    if (error.httpStatus == 429 || error.code == 'rate_limited') {
      final advertised = error.retryAfterSeconds;
      final seconds = advertised != null && advertised.isFinite && advertised > 0
          ? advertised.ceil()
          : 60;
      _bindingRetryAt = DateTime.now().add(Duration(seconds: seconds));
      setState(() => _error = '계정을 여러 번 확인했어요. 잠시 뒤 다시 확인해 주세요.');
      return;
    }
    setState(() => _error = error.message == '' ? '연결 정보를 확인하지 못했어요. 다시 시도해 주세요.' : error.message);
  }

  Future<bool> _confirmLocalOwner(_SharingLocalScope scope, int flow) async {
    if (!mounted || flow != _flowId) return false;
    final result = await _localOwner.verify(
      interaction: localOwnerInteraction(context),
      current: () => mounted && flow == _flowId,
      databaseScope: () async => (await _readLocalScope()).database,
    );
    if (!mounted || flow != _flowId) return false;
    switch (result) {
      case LocalOwnerCancelled():
        _showOwnerLoginFailure('카카오 로그인을 취소했어요.');
        return false;
      case LocalOwnerFailure(:final kind):
        _showOwnerLoginFailure(reportOwnerFailure(kind));
        return false;
      case LocalOwnerVerified(:final memberId):
        if (scope.member != null && memberId != scope.member) {
          setState(() => _error = _localOwnerMismatch);
          return false;
        }
        final accepted = await _localOwner.accept(
          result,
          current: () => _localScopeCurrent(scope),
          recordOwner: scope.member != null ? null : () async {
            if (!await _localScopeCurrent(scope) || flow != _flowId) return false;
            return await LocalDbService.adoptOwnerIfEmpty(
              memberId,
              expectedDatabase: scope.database,
              checkScope: () {
                if (!mounted || flow != _flowId ||
                    scope.credentials != StandaloneAuthService.credentialGeneration ||
                    scope.official != _official) {
                  throw const AuthFenceWait('sharing_scope_changed');
                }
              },
            ) == 'ok';
          },
        );
        return accepted;
    }
  }

  Future<void> _startLogin({bool interactive = true}) async {
    if (_busy || _starting) return;
    if (_bindingWaiting) {
      setState(() => _error = '계정을 여러 번 확인했어요. 잠시 뒤 다시 확인해 주세요.');
      return;
    }
    _cancelSyncWait();
    final flow = ++_flowId;
    _entryStarted = true;
    final reauthenticate = interactive && _ownerReauthRequired;
    final rejected = _rejectedPolicyToken;
    _bindingAttemptMarker = null;
    setState(() {
      _busy = true;
      _waitingForSync = false;
      _error = null;
      _bindingConflict = null;
      _ownerChange = null;
      _ownerChangeFailure = null;
      _retryBinding = false;
      _retryRecoveryLogin = false;
      _retryLoginMethod = false;
      _approvedScope = null;
      _checkedCandidate = null;
      _policy = null;
      _existingConsent = null;
      _consentChecked = false;
      _loginRefused = false;
    });
    try {
      await _auth.cancelSharingSetupLogin(_loginScreen);
      if (!mounted || flow != _flowId) return;
      var scope = await _readLocalScope();
      if (!mounted || flow != _flowId) return;
      _ownerVerificationNeeded = scope.member == null;
      if (scope.member == null && !interactive) return;
      if (scope.member == null || reauthenticate) {
        if (!await _confirmLocalOwner(scope, flow)) return;
        if (!mounted || flow != _flowId) return;
        scope = await _readLocalScope();
      }
      final member = scope.member;
      if (member == null || !mounted || flow != _flowId) return;
      _ownerReauthRequired = false;
      _ownerVerificationNeeded = false;
      final outcome = await _auth.prepareSharingOwnerLogin(
        memberId: member,
        current: _loginScreen,
        scopeCurrent: () => _localScopeCurrent(scope),
        localOwner: _localOwner,
        rejectedAccessToken: rejected,
      );
      if (!mounted || flow != _flowId) return;
      switch (outcome) {
        case SharingOwnerLogin.reused:
        case SharingOwnerLogin.candidate:
          await _checkBinding(scope, flow: flow, candidate: _sharingCandidate);
        case SharingOwnerLogin.reauthRequired:
          setState(() => _ownerReauthRequired = true);
        case SharingOwnerLogin.unavailable:
          setState(() => _error = '공유 서버에 연결하지 못했어요. 잠시 뒤 다시 시도해 주세요.');
        case SharingOwnerLogin.wrongOwner:
          setState(() => _error = _localOwnerMismatch);
        case SharingOwnerLogin.rejected:
          setState(() => _ownerReauthRequired = true);
          _showOwnerLoginFailure('카카오 계정을 확인하지 못했어요. 다시 로그인해 주세요.');
        case SharingOwnerLogin.stale:
          break;
      }
    } on CommunityAccountError catch (error) {
      _showBindingError(error);
    } on OwnerChangeRejected catch (error) {
      if (mounted) _showOwnerChangeRejection(error);
    } catch (_) {
      if (mounted) setState(() => _error = '공유 준비를 마치지 못했어요. 다시 시도해 주세요.');
    } finally {
      if (mounted && flow == _flowId) setState(() => _busy = false);
    }
  }

  Future<void> _checkBinding(
    _SharingLocalScope scope, {
    required int flow,
    CommunityCandidate? candidate,
    bool afterConflict = false,
  }) async {
    final session = candidate == null ? await _auth.workLogIdentity() : null;
    final token = candidate == null
        ? await _auth.getAccessToken()
        : _auth.sharingCandidateToken(candidate);
    Future<bool> current() async {
      if (!mounted || flow != _flowId || !await _localScopeCurrent(scope)) {
        return false;
      }
      return candidate == null
          ? session != null && session == await _auth.workLogIdentity()
          : identical(_sharingCandidate, candidate) && candidate.kakaoId == scope.member;
    }
    if (token == null || !await current()) {
      throw const AuthFenceWait('sharing_scope_changed');
    }
    final key = datasetKeyForOfficialId(scope.official);
    final CommunityBindingCheck binding;
    try {
      binding = await _client.bindingCheck(accessToken: token, datasetKey: key);
    } on CommunityAccountError catch (error) {
      if (error.isAuth && candidate == null && await current()) {
        _rejectedPolicyToken = token;
        await _recheckRejectedLogin();
        if (mounted && _auth.state.value.phase == CommunityAccountPhase.reauthRequired) {
          setState(() => _ownerReauthRequired = true);
        }
      }
      rethrow;
    }
    if (!await current()) return;
    switch (binding.state) {
      case CommunityBindingState.mine:
      case CommunityBindingState.unbound:
        if (afterConflict) {
          setState(() => _error = _bindingChanged);
          return;
        }
        _approveBinding(scope, candidate, session);
        if (binding.state == CommunityBindingState.mine &&
            candidate == null && _gate.canEnter &&
            !_gate.writerConnectionDelayed &&
            _gate.writerConnectionBlockCode == null && !_gate.writerSuperseded) {
          await _enterProgress();
        } else {
          await _loadPolicy();
        }
      case CommunityBindingState.other:
        final marker = Object();
        _bindingAttemptMarker = marker;
        setState(() {
          _bindingConflict = binding;
          _retryBinding = false;
        });
        try {
          final attempt = await LocalOwnerChange.capture(
            datasetKey: key,
            authenticatedMember: scope.member!,
            conflict: binding.raw,
            current: () => mounted && identical(_bindingAttemptMarker, marker),
            owner: _localOwner,
            scopeRoot: widget.store?.creationScopeRoot,
          );
          if (!await current()) {
            RuntimeDiagnostics.emit(
              RuntimeDiagEvent.owner,
              RuntimeDiagStage.error,
              code: mounted && flow == _flowId
                  ? 'owner_change_screen_scope_changed'
                  : 'owner_change_screen_lost',
            );
            throw const OwnerChangeRejected(OwnerChangeFailure.scopeChanged);
          }
          _ownerChange = attempt;
        } on OwnerChangeRejected catch (error) {
          if (mounted && flow == _flowId) _showOwnerChangeRejection(error);
          return;
        } catch (error) {
          if (!isOfficialIosFailure(error)) rethrow;
          if (mounted && flow == _flowId) {
            setState(() => _error = officialFailureMessage(error, fallback: _startFailed));
          }
          return;
        }
        if (mounted && flow == _flowId) setState(() {});
      case CommunityBindingState.accountBoundElsewhere:
        setState(() => _error = officialAccountErrorMessage('official_account_mismatch'));
      default:
        throw const AuthFenceWait('binding_check_invalid');
    }
  }

  void _approveBinding(
    _SharingLocalScope scope,
    CommunityCandidate? candidate,
    ({String owner, String loginEpoch})? session,
  ) {
    setState(() {
      _approvedScope = scope;
      _approvedSession = session;
      _checkedCandidate = candidate;
      _bindingConflict = null;
      _ownerChange = null;
      _ownerChangeFailure = null;
      _error = null;
    });
  }

  void _showOwnerChangeRejection(OwnerChangeRejected error) {
    setState(() {
      _error = error.toString();
      _ownerChangeFailure = error.failure;
      _retryBinding = error.failure == OwnerChangeFailure.bindingChanged ||
          error.failure == OwnerChangeFailure.busy;
    });
  }

  Future<void> _startOwnerRecovery() async {
    final attempt = _ownerChange;
    final conflict = _bindingConflict;
    if (_busy || _starting || attempt == null || conflict == null) return;
    if (_bindingWaiting) {
      setState(() => _error = '계정을 여러 번 확인했어요. 잠시 뒤 다시 확인해 주세요.');
      return;
    }
    _cancelSyncWait();
    final flow = ++_flowId;
    final marker = _bindingAttemptMarker;
    bool current() => mounted && flow == _flowId && identical(_bindingAttemptMarker, marker);
    setState(() {
      _busy = true;
      _waitingForSync = false;
      _error = null;
      _retryRecoveryLogin = true;
      _retryLoginMethod = false;
    });
    try {
      final direct = await _localOwner.authenticateCandidate(
        chooseMethod: localOwnerInteraction(context).chooseMethod,
        current: current,
        databaseScope: () async => (await _readLocalScope()).database,
      );
      if (!current()) return;
      if (direct == null) {
        _showOwnerLoginFailure('카카오 로그인을 취소했어요.');
        return;
      }
      final recovery = await _auth.prepareSharingRecovery(
        direct: direct,
        screen: _loginScreen,
        current: current,
      );
      if (!current()) return;
      if (recovery == null) {
        _showOwnerLoginFailure('카카오 계정을 확인하지 못했어요. 다시 로그인해 주세요.');
        return;
      }
      final review = await LocalOwnerChange.review(
        attempt,
        candidate: direct,
        session: OwnerChangeSession(
          kakaoMember: recovery.kakaoMember,
          isCurrent: () => current() && _auth.isSharingRecoveryCurrent(recovery),
          recheck: ({required datasetKey, required expectedBindingRevision}) async =>
              (await _auth.recheckSharingRecovery(
                candidate: recovery,
                client: _client,
                datasetKey: datasetKey,
                expectedBindingRevision: expectedBindingRevision,
              )).raw,
        ),
      );
      if (!mounted || !current()) return;
      final accountLabel = review.account.maskedEmail ??
          '앱 회원번호 ${review.account.memberId}';
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          content: Text(
            '이 휴대폰에 연결된 카카오 계정을 아래 계정으로 바꿉니다.\n$accountLabel\n\n신고와 메모는 그대로 남아요. 변경 전 백업은 이전 카카오 계정으로만 복원할 수 있어요.',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('취소')),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('연결 계정 변경'),
            ),
          ],
        ),
      );
      if (confirmed != true || !current()) return;
      await LocalOwnerChange.commit(review);
      if (!current()) return;
      final scope = await _readLocalScope();
      final candidate = await _auth.promoteSharingRecovery(
        candidate: recovery,
        localOwner: _localOwner,
        committedOwnerCurrent: () async => current() &&
            scope.member == recovery.kakaoMember && await _localScopeCurrent(scope),
      );
      if (!current()) return;
      if (candidate == null) {
        setState(() {
          _bindingConflict = null;
          _ownerChange = null;
          _error = '공유 준비를 마치지 못했어요. 다시 시도해 주세요.';
        });
        return;
      }
      _approveBinding(scope, candidate, null);
      await _loadPolicy();
    } on OwnerChangeRejected catch (error) {
      if (current()) _showOwnerChangeRejection(error);
    } on LocalOwnerFailure catch (error) {
      if (current()) _showOwnerLoginFailure(reportOwnerFailure(error.kind));
    } on SharingKakaoIdentityMismatch {
      if (current()) setState(() => _error = _localOwnerMismatch);
    } on CommunityAccountError catch (error) {
      if (current()) _showBindingError(error);
    } catch (error) {
      if (current()) {
        const fallback = '연결 계정 변경을 확인하지 못했어요. 다시 시도해 주세요.';
        setState(() => _error = isOfficialIosFailure(error)
            ? officialFailureMessage(error, fallback: fallback)
            : fallback);
      }
    } finally {
      await _auth.cancelSharingRecovery(_loginScreen);
      if (mounted && flow == _flowId) setState(() => _busy = false);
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
      if (!await _bindingCurrent()) return;
      token = candidate == null
          ? await _auth.getAccessToken()
          : _auth.sharingCandidateToken(candidate);
      if (token == null || token.isEmpty) {
        throw const CommunityAccountError(
          code: 'kakao_required',
          message: '먼저 카카오 인증을 완료해 주세요.',
        );
      }
      if (!await _bindingCurrent()) return;
      final status = await client.status(accessToken: token);
      await UpdateRequirement.applyStatus(status.raw);
      if (!await _bindingCurrent()) return;
      if (UpdateRequirement.isLocked) return;
      if (_hasVerifiedConsent(status)) {
        setState(() => _existingConsent = status);
        return;
      }
      setState(() => _existingConsent = null);
      final policy = await client.policy(accessToken: token);
      if (await _bindingCurrent()) {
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

  Widget _buildExistingConsent({bool restartBlocked = false}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text(
        '이제 앱을 계속 사용할 수 있어요. 전에 동의한 자료 공유를 시작하려고 신고를 전체 확인해요. 확인된 신고부터 차례로 전송해요.',
      ),
      const SizedBox(height: 12),
      FilledButton(
        key: const Key('sharingRecoveryConfirm'),
        onPressed: _busy || _starting || _waitingForSync || restartBlocked
            ? null
            : _saveConsentAndStart,
        child: Text(_starting ? '시작하는 중...' : '확인'),
      ),
    ],
  );

  static const _startFailed = '공유 시작을 마치지 못했어요. 다시 시도해 주세요.';
  static const _syncBlocksStart =
      '동기화 중에는 공유를 시작할 수 없어요. 동기화가 끝난 뒤 다시 눌러 주세요.';

  bool get _syncOwnsAdmission =>
      SyncEngine.isRunning && SyncOperationAdmission.hasOwner;

  String? _shareGateFailureCode(CommunityGate gate, {bool atStartGate = false}) {
    final state = gate.state;
    if (!(atStartGate ? gate.canEnter : state.canEnter)) {
      for (final reason in state.reasons) {
        final code = RuntimeDiagnostics.knownShareStartCode(reason);
        if (code != null) return code;
      }
      return RuntimeDiagnostics.knownShareStartCode(state.state);
    }
    final blocked = gate.writerConnectionBlockCode;
    final code = atStartGate
        ? gate.writerConnectionFailureCode ??
            blocked ??
            (gate.writerSuperseded ? 'writer_superseded' : null)
        : blocked;
    return RuntimeDiagnostics.knownShareStartCode(code);
  }

  void _showStartFailure(
    int flow,
    String stage,
    String? code, {
    String message = _startFailed,
    bool showCode = true,
    Object? error,
    String? target,
  }) {
    final safeCode =
        RuntimeDiagnostics.knownShareStartCode(code) ??
        'share_start_unexpected';
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.shareStart,
      RuntimeDiagStage.error,
      phase: stage,
      code: safeCode,
      target: target,
      error: error,
    );
    if (mounted && flow == _flowId) {
      setState(() => _error = showCode ? '$message ($safeCode)' : message);
      unawaited(_evaluateRestart());
    }
  }

  bool _registrationConflict(CommunityGate gate) =>
      const {'official_account_taken', 'official_account_mismatch'}.contains(gate.state.state) ||
      const {'official_account_taken', 'official_account_mismatch'}.contains(gate.writerConnectionBlockCode);

  Future<void> _readBindingAfterRegistrationConflict(int flow) async {
    final scope = _approvedScope;
    if (scope == null || !mounted || flow != _flowId) return;
    setState(() {
      _approvedScope = null;
      _checkedCandidate = null;
      _existingConsent = null;
      _policy = null;
      _retryBinding = true;
    });
    if (!_bindingWaiting) {
      await _checkBinding(scope, flow: flow, afterConflict: true);
    }
  }

  Future<bool> _confirmWriterTransfer(
    CommunityGate gate,
    int flow, {
    required Future<String?> Function(String?) rememberStart,
    required Future<void> Function() forgetStart,
  }) async {
    final generation = gate.generation;
    final expected = await gate.prepareTakeoverTarget();
    if (!await _bindingCurrent() ||
        !mounted ||
        flow != _flowId ||
        generation != gate.generation) {
      return false;
    }
    if (expected == null) {
      setState(() => _error = gate.notice ?? '공유 상태를 다시 확인해 주세요.');
      return false;
    }
    final selected = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('이 휴대폰으로 공유를 옮길까요?'),
        content: const Text(
          '지금 다른 휴대폰에서 신고 내용을 공유하고 있어요. '
          '옮기면 그 휴대폰의 공유는 멈추고, 이 휴대폰에서 이어서 보내요.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('옮기기'),
          ),
        ],
      ),
    );
    if (selected != true) {
      await gate.declineWriterTransfer(generation);
      return false;
    }
    if (!await _bindingCurrent() ||
        generation != gate.generation ||
        !mounted ||
        flow != _flowId) {
      return false;
    }
    final outcome = await gate.requestTakeoverOutcome(
      expected: expected,
      confirmationCurrent: () async =>
          mounted && flow == _flowId && await _bindingCurrent(),
      onBeforeSend: rememberStart,
    );
    if (outcome == TakeoverOutcome.rejectedBeforeCommit) await forgetStart();
    final taken = outcome == TakeoverOutcome.succeeded;
    if (!mounted || flow != _flowId) return false;
    if (!taken) {
      if (_registrationConflict(gate)) {
        await _readBindingAfterRegistrationConflict(flow);
      } else {
        // 서버가 요청을 받은 뒤(ambiguousAfterSend)에는 gate.notice가 비어 있어도
        // 「못했어요」로 말하지 않는다. 결과 종류로 문구를 정한다.
        setState(
          () => _error = outcome == TakeoverOutcome.ambiguousAfterSend
              ? takeoverCheckingMessage
              : gate.notice ?? '다시 연결하지 못했어요. 잠시 뒤 다시 시도해 주세요.',
        );
      }
    }
    return taken;
  }

  /// 시작 작업을 실제로 만들고 진행 화면으로 넘긴다. 실패는 호출자의 catch가
  /// 처리한다(대기 재시도와 첫 시작이 같은 규칙을 쓰도록 한 곳에 둔다).
  Future<void> _beginShareJob(_ShareStartWait wait) async {
    final starter = widget.starter ?? SharingStarter.starter;
    if (starter == null) {
      // 전송 작업이 아직 붙지 않았다. 진행 화면을 보이지 않고 오류로 둔다.
      // 가짜 "시작됨"·"공유하고 있어요."를 보이지 않는다.
      if (mounted && wait.flow == _flowId) {
        setState(() {
          _error = '공유 시작을 준비하고 있어요. 다음 업데이트에서 이어서 할 수 있어요. 동의는 저장됐어요.';
        });
      }
      return;
    }
    if (wait.markSelected) await SharingScope.service?.markSharingSelected();
    final started = await starter(wait.scope, reason: wait.reason);
    if (!mounted || wait.flow != _flowId) return;
    if (started == null) {
      // 전송이 시작되지 않았는데 진행 화면을 보이지 않는다(가짜 성공 금지).
      // recovery의 failed와 같은 판정이다.
      _showStartFailure(wait.flow, 'share_start_job', 'share_job_not_started');
      return;
    }
    if (wait.confirmedStart != null) {
      await wait.confirmedStart!.forget(wait.startStore!);
    }
    if (wait.existingConsent) {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted || wait.flow != _flowId) return;
      await prefs.setString(SharingRecovery.grantKey, wait.grantId!);
    }
    if (!mounted || wait.flow != _flowId) return;
    setState(() {
      _scope = wait.scope;
      _progress = started;
    });
    _startProgressPoll();
  }

  /// 같은 엔진의 동기화가 끝날 때까지 기다렸다가 시작을 다시 시도한다.
  void _waitForSyncThenStart(_ShareStartWait wait) {
    _cancelSyncWait();
    _pendingStartWait = wait;
    void check() => unawaited(_onSyncWaitTick(wait.flow));
    _waitOwnerListener = check;
    _waitRunListener = check;
    SyncOperationAdmission.ownerChanges.addListener(check);
    SyncEngine.runStateChanges.addListener(check);
    if (mounted) {
      setState(() {
        _waitingForSync = true;
        _error = null;
      });
    }
    // 등록 직후 이미 풀린 경합 창도 바로 처리한다.
    check();
  }

  Future<void> _onSyncWaitTick(int flow) async {
    if (!mounted || flow != _flowId || _pendingStartWait == null) {
      _cancelSyncWait();
      if (mounted && _waitingForSync) {
        setState(() => _waitingForSync = false);
      }
      return;
    }
    if (SyncOperationAdmission.hasOwner || SyncEngine.isRunning) return;
    if (_retryingStartWait) return;
    final wait = _pendingStartWait!;
    _retryingStartWait = true;
    var rearm = false;
    try {
      // 듣기만 먼저 풀고, 재시도 중에도 같은 계정 대조용 _pendingStartWait는 유지한다.
      _detachSyncWaitListeners();
      rearm = await _retryShareStart(wait);
    } finally {
      _retryingStartWait = false;
      if (!rearm && identical(_pendingStartWait, wait)) {
        _pendingStartWait = null;
      }
    }
    if (rearm && mounted && flow == _flowId) {
      _waitForSyncThenStart(wait);
    }
  }

  Future<bool> _retryShareStart(_ShareStartWait wait) async {
    try {
      if (!await _bindingCurrent()) {
        if (!mounted || wait.flow != _flowId) return false;
        throw const AuthFenceWait('sharing_scope_changed');
      }
      if (!mounted || wait.flow != _flowId) return false;
      await _beginShareJob(wait);
      if (mounted && wait.flow == _flowId) {
        setState(() => _waitingForSync = false);
      }
      return false;
    } on CommunityAccountError catch (error) {
      if (!mounted || wait.flow != _flowId) return false;
      setState(() => _waitingForSync = false);
      _showStartFailure(
        wait.flow,
        'share_start_job',
        error.code,
        message: error.message.isEmpty ? _startFailed : error.message,
        error: error,
      );
      return false;
    } catch (error) {
      if (!mounted || wait.flow != _flowId) return false;
      final code = switch (error) {
        AuthFenceWait(:final code) || V3Failure(:final code) => code,
        _ => null,
      };
      if (code == 'sharing_job_admission_busy' &&
          (SyncOperationAdmission.hasOwner || SyncEngine.isRunning)) {
        return true;
      }
      setState(() => _waitingForSync = false);
      final gate = _gate;
      final gateCode = code == 'sharing_not_allowed'
          ? _shareGateFailureCode(gate)
          : null;
      _showStartFailure(
        wait.flow,
        'share_start_job',
        gateCode ?? code,
        message: serverErrorMessage(gateCode, fallback: _startFailed),
        error: error,
      );
      return false;
    }
  }

  /// 대기 듣기만 해제한다(_pendingStartWait는 재시도 중 계정 대조를 위해 유지).
  void _detachSyncWaitListeners() {
    final owner = _waitOwnerListener;
    final run = _waitRunListener;
    if (owner != null) SyncOperationAdmission.ownerChanges.removeListener(owner);
    if (run != null) SyncEngine.runStateChanges.removeListener(run);
    _waitOwnerListener = null;
    _waitRunListener = null;
  }

  /// 대기 듣기와 보류 중인 대기 정보를 모두 해제한다. 대기 표시는 부르는 쪽이 상황에 맞게 지운다.
  void _cancelSyncWait() {
    _detachSyncWaitListeners();
    _pendingStartWait = null;
  }

  /// 최종 동의: 기기 확인 → 동의 저장 → 서버 확인 → 공유 시작.
  Future<void> _saveConsentAndStart() async {
    final gate = _gate;
    final client = widget.accountClient ?? gate.accountClient;
    final existing = _existingConsent;
    if (_busy || _starting || _waitingForSync || (existing == null && !_consentChecked)) {
      return;
    }
    _cancelSyncWait();
    final flow = ++_flowId;
    setState(() {
      _starting = true;
      _waitingForSync = false;
      _error = null;
    });
    final candidate = _checkedCandidate;
    Future<({String owner, String loginInstance})?> consentIdentity() async {
      if (candidate != null) {
        if (!await _candidateCurrent(candidate)) return null;
        final identity = _auth.sharingCandidateIdentity(candidate);
        return identity == null ? null : (
          owner: identity.owner, loginInstance: identity.loginEpoch,
        );
      }
      final identity = await _auth.externalAuthSession();
      final owner = identity?.ownerId;
      final login = identity?.loginInstance;
      if (identity?.usable != true || owner == null || login == null) return null;
      return (owner: owner, loginInstance: login);
    }

    CaptureConsentAttempt? consentAttempt;
    CommunityConsentResult? consentReply;
    CommunityStore? startStore;
    FirstShareConfirmation? confirmedStart;
    Future<void> rememberStart() async {
      if (widget.recordConsent != null) return;
      final grant = existing?.consentGrantId ?? consentReply?.grantId;
      if (grant == null || grant.isEmpty) {
        throw const AuthFenceWait('share_start_consent_missing');
      }
      final identity = await _auth.externalAuthSession();
      final login = identity?.loginInstance;
      final scope = await _buildScope(grant);
      if (scope == null) {
        throw const AuthFenceWait('share_start_scope_missing');
      }
      if (identity?.usable != true) {
        throw const AuthFenceWait('share_start_session_unusable');
      }
      if (identity?.ownerId != scope.ownerId) {
        throw const AuthFenceWait('share_start_owner_mismatch');
      }
      if (login == null || login.isEmpty) {
        throw const AuthFenceWait('share_start_login_instance_missing');
      }
      if (!await _bindingCurrent() || flow != _flowId) {
        throw const AuthFenceWait('share_start_binding_changed');
      }
      final generation = gate.generation;
      final store = startStore ??= widget.store ?? await CommunityStore.open();
      try {
        confirmedStart = await FirstShareConfirmation.remember(
          store,
          scope,
          login: login,
          consent: consentReply?.created == true ? consentAttempt : null,
          current: () => mounted && flow == _flowId && gate.generation == generation,
        );
      } on AuthFenceWait catch (error) {
        if (error.code != 'sharing_scope_changed') rethrow;
        throw const AuthFenceWait('share_start_binding_changed');
      }
    }
    var stage = 'share_start_session';
    ShareUploadScope? jobScope;
    String? jobGrantId;
    final jobMarkSelected = candidate == null;
    CommunityAccountStatus? verifiedConsent;
    try {
      if (!await _bindingCurrent()) throw const AuthFenceWait('sharing_scope_changed');
      if (!mounted || flow != _flowId) return;
      if (candidate != null && _syncOwnsAdmission) {
        setState(() => _error = _syncBlocksStart);
        return;
      }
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
        final proofIdentity = await consentIdentity();
        if (proofIdentity == null) throw const AuthFenceWait('sharing_scope_changed');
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
        final currentIdentity = await consentIdentity();
        // 생성 중 정책·로그인 epoch이 바뀌면 버린다(서버 policy_mismatch와 같은 처리).
        // community_onboarding_screen.dart isConsentProofStale과 같은 규칙.
        if (proofPolicyVersion != (_policy ?? policy).version ||
            proofHash != (_policy ?? policy).consentTextSha256 ||
            proofIdentity != currentIdentity) {
          throw const CommunityAccountError(
            code: 'policy_mismatch',
            message: '동의 문서가 바뀌었어요. 새 문서를 확인한 뒤 다시 동의해 주세요.',
          );
        }
        if (!await _bindingCurrent() || flow != _flowId) return;
        stage = 'share_start_consent';
        if (widget.recordConsent == null) {
          consentAttempt = await CaptureConsentAttempt.begin(
            widget.store ?? await CommunityStore.open(),
            proofIdentity,
          );
          if (consentAttempt == null ||
              !await _bindingCurrent() ||
              await consentIdentity() != proofIdentity ||
              !mounted ||
              flow != _flowId) {
            throw const AuthFenceWait('sharing_scope_changed');
          }
        }
        consentReply = await client.consent(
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
                  _approvedScope?.official == _official,
            )) {
          throw const AuthFenceWait('sharing_scope_changed');
        }
        if (!mounted || flow != _flowId) return;
        _approvedSession = await _auth.workLogIdentity();
        _checkedCandidate = null;
      }
      if (!await _bindingCurrent() || flow != _flowId) return;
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
      final retainedRecovery =
          !widget.openNormalSharing &&
          !_keptSameAccount &&
          !_finishedOfficialChange &&
          await gate.prepareRetainedWriterRecovery();
      final pending =
          widget.openNormalSharing ||
              _keptSameAccount ||
              _finishedOfficialChange ||
              retainedRecovery
          ? null
          : await gate.continuePendingReconfirmation();
      if (pending != null && pending.outcome != ReconfirmationOutcome.saved) {
        final recovery = switch (pending.outcome) {
          ReconfirmationOutcome.pending || ReconfirmationOutcome.evidence =>
            await _reconfirmation?.candidate(),
          _ => null,
        };
        final candidate = pending.outcome == ReconfirmationOutcome.pending ||
                recovery?.isPostBindReapproval == true
            ? recovery
            : null;
        if (!mounted || flow != _flowId) return;
        setState(() {
          _reconfirmationCandidate = candidate;
          _pendingReconfirmation = candidate == null ? pending : null;
        });
        return;
      }
      if (pending != null && (!await _bindingCurrent() || flow != _flowId)) {
        throw const AuthFenceWait('share_start_binding_changed');
      }
      final needsTransfer =
          gate.writerConflict != null ||
          gate.writerSuperseded ||
          await gate.hasPendingTakeover();
      if (!needsTransfer) {
        await rememberStart();
        // 저장 뒤 상태를 새로 읽어 확인한다(동의·연결 등록은 같은 경로로 이어진다).
        await gate.refreshForSharingStart();
      }
      if (!mounted || flow != _flowId) return;
      if (mounted) {
        setState(() => _localRecordFailed = gate.consentRecordOutstanding);
      }
      if (_registrationConflict(gate)) {
        await _readBindingAfterRegistrationConflict(flow);
        return;
      }
      // 시작이 진행 중일 때는 화면을 기존 동의 복구로 뒤집지 않는다. 서버가
      // 확인한 동의는 시작이 실패·취소·조기 종료되어 진행 화면으로 못 넘어간
      // 경우에만 finally에서 반영한다(그때는 복구 재시도가 이어진다).
      final confirmedConsent = gate.lastStatus;
      if (confirmedConsent != null && _hasVerifiedConsent(confirmedConsent)) {
        verifiedConsent = confirmedConsent;
      }
      if (gate.writerConflict != null || needsTransfer) {
        // The refused ordinary registration grants no permission to move
        // sharing even if the other phone stops while the dialog is open.
        if (confirmedStart != null) await confirmedStart!.forget(startStore!);
        confirmedStart = null;
        if (!await _confirmWriterTransfer(
          gate,
          flow,
          rememberStart: (prior) async {
            if (prior != null) {
              final store = startStore ??=
                  widget.store ?? await CommunityStore.open();
              final saved = await FirstShareConfirmation.read(store);
              if (saved?.id == prior) confirmedStart = saved;
              return prior;
            }
            await rememberStart();
            return confirmedStart?.id;
          },
          forgetStart: () async {
            if (confirmedStart != null) {
              await confirmedStart!.forget(startStore!);
            }
          },
        )) {
          return;
        }
      }
      if (!await _bindingCurrent() || flow != _flowId) return;
      if (!gate.canEnter || gate.writerConnectionDelayed ||
          gate.writerConnectionBlockCode != null || gate.writerSuperseded) {
        _showStartFailure(
          flow,
          stage,
          _shareGateFailureCode(gate, atStartGate: true),
          message: gate.notice ?? _startFailed,
          target: 'share_start_gate_decision',
        );
        return;
      }
      // Register/rebind can succeed after status was read. Get a status
      // observation of the active connection before recording its grant.
      if (widget.recordConsent == null && !gate.hasConfirmedCaptureWriter) {
        final confirmed = await gate.refreshForSharingStart();
        if (!await _bindingCurrent() || !mounted || flow != _flowId) return;
        if (!confirmed || !gate.hasConfirmedCaptureWriter || !gate.canEnter ||
            gate.writerConnectionDelayed || gate.writerConnectionBlockCode != null ||
            gate.writerSuperseded) {
          _showStartFailure(
            flow,
            stage,
            _shareGateFailureCode(gate, atStartGate: true) ?? 'verification_required',
            message: gate.notice ?? _startFailed,
            target: 'share_start_writer_proof',
          );
          return;
        }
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
        final recorder = widget.recordConsent;
        if (recorder != null) {
          await recorder(scope);
        } else {
          final reply = consentReply;
          if ((reply != null && reply.grantId != grantId) ||
              await gate.recordConfirmedCaptureOrigin(
                    widget.store ?? await CommunityStore.open(),
                    scope,
                    consent: reply?.created == true ? consentAttempt : null,
                    flowCurrent: () => mounted && flow == _flowId,
                  ) ==
                  CaptureOriginRecordResult.refused) {
            throw const AuthFenceWait('sharing_scope_changed');
          }
        }
      } catch (_) {
        // 기록에 실패하면 시작하지 않는다. 다음 기회에 다시 시도한다.
        if (mounted && flow == _flowId) {
          setState(() => _error = '공유 시작 정보를 모으지 못했어요. 다시 시도해 주세요.');
        }
        return;
      }
      stage = 'share_start_job';
      jobScope = scope;
      jobGrantId = grantId;
      await _beginShareJob(
        _ShareStartWait(
          flow: flow,
          accountKey: _restartAccountKey(),
          scope: scope,
          reason: existing == null
              ? ShareUploadStartReason.consentGranted
              : ShareUploadStartReason.existingConsentRecoveryConfirmed,
          markSelected: jobMarkSelected,
          confirmedStart: confirmedStart,
          startStore: startStore,
          grantId: grantId,
          existingConsent: existing != null,
        ),
      );
    } on CommunityAccountError catch (error) {
      if (stage == 'share_start_gate' && _registrationConflict(gate)) {
        try {
          await _readBindingAfterRegistrationConflict(flow);
        } on CommunityAccountError catch (recheckError) {
          _showBindingError(recheckError);
        }
        return;
      }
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
      // 같은 엔진의 다른 동기화가 개인 입장을 쥐고 있으면, 시작은 그 동기화에
      // 밀린 것뿐이다. 빨간 실패가 아니라 대기 안내를 보이고 끝나면 다시 시작한다.
      if (stage == 'share_start_job' &&
          code == 'sharing_job_admission_busy' &&
          jobScope != null &&
          (SyncOperationAdmission.hasOwner || SyncEngine.isRunning)) {
        _waitForSyncThenStart(
          _ShareStartWait(
            flow: flow,
            accountKey: _restartAccountKey(),
            scope: jobScope,
            reason: existing == null
                ? ShareUploadStartReason.consentGranted
                : ShareUploadStartReason.existingConsentRecoveryConfirmed,
            markSelected: jobMarkSelected,
            confirmedStart: confirmedStart,
            startStore: startStore,
            grantId: jobGrantId,
            existingConsent: existing != null,
          ),
        );
        return;
      }
      final syncBlocked = stage == 'share_start_session' &&
          candidate != null &&
          error is AuthTransitionRequired &&
          error.blockedByLocalAdmission &&
          _syncOwnsAdmission;
      if (error is AuthFenceWait && code == 'legacy_trace_present') {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.shareStart,
          RuntimeDiagStage.error,
          phase: stage,
          code: 'legacy_trace_present',
          error: error,
        );
        await _evaluateRestart();
        if (mounted && flow == _flowId) {
          final hasRestartNotice =
              _restartNotice(_restart.state.value) != null;
          setState(() {
            if (hasRestartNotice) {
              _error = null;
            } else if (_restart.setupBlockedByObligations.value) {
              _error = controlUnfinishedSharedHistoryText;
            } else {
              _error = controlUnverifiableText;
            }
          });
        }
        return;
      }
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
        message: syncBlocked ? _syncBlocksStart : message,
        showCode: !syncBlocked,
        error: error,
      );
    } finally {
      if (mounted && flow == _flowId) {
        setState(() {
          // 진행 화면으로 넘어가지 못했으면 서버가 확인한 기존 동의를 남긴다.
          if (verifiedConsent != null && _progress == null) {
            _existingConsent = verifiedConsent;
          }
          _starting = false;
        });
      }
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
      if (_pollingProgress) return;
      _pollingProgress = true;
      try {
        final progress = await reader(scope);
        // 화면이 닫혔거나 범위가 바뀌었으면 늦게 온 값을 반영하지 않는다.
        if (!mounted || _scope != scope) return;
        setState(() => _progress = progress);
      } catch (_) {
        // 다음 기회에 다시 읽는다. 실패를 성공·종료로 바꾸지 않는다.
      } finally {
        _pollingProgress = false;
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
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      _restart.state,
      _restart.setupBlockedByObligations,
    ]),
    builder: (context, _) =>
        _buildSetup(context, _restartNotice(_restart.state.value)),
  );

  Widget _buildSetup(BuildContext context, Widget? restartNotice) {
    final recovery = _reconfirmationCandidate;
    final pendingReconfirmation = _pendingReconfirmation;
    if (!_readingReconfirmation && recovery == null && pendingReconfirmation == null &&
        (_pendingOfficialChange || _changeReadFailure != null)) {
      return _buildPendingOfficialChange();
    }
    if (_readingReconfirmation || recovery != null || pendingReconfirmation != null) {
      return Scaffold(
        appBar: AppBar(title: const Text('지도에 자료 공유하기')),
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ?restartNotice,
                if (recovery == null && pendingReconfirmation == null)
                  const LinearProgressIndicator()
                else
                  SharingReconfirmationView(
                    maskedUsername: recovery?.maskedUsername ?? '',
                    postBindReapproval: recovery?.isPostBindReapproval == true,
                    initialResult: pendingReconfirmation,
                    confirm: (current) => recovery == null
                        ? _retryPendingReconfirmation()
                        : _reconfirmation!.confirm(
                            recovery,
                            current: current,
                            chooseMethod: (talk) => current()
                                ? localOwnerInteraction(context).chooseMethod(talk)
                                : Future.value(),
                          ),
                    reload: recovery == null ? null : () async {
                      final next = await _reconfirmation!.candidate();
                      if (!mounted || next == null) return false;
                      setState(() => _reconfirmationCandidate = next);
                      return true;
                    },
                    openSharing: () => SharingSetupScreen.open(
                      context,
                      builder: (_) => const SharingSetupScreen(openNormalSharing: true),
                    ),
                    openSupport: () => launchUrl(
                      Uri.parse(SupportLinks.issueList),
                      mode: LaunchMode.externalApplication,
                    ),
                    openOfficialLogin: widget.openOfficialLogin == null
                        ? () => Navigator.of(context).push<void>(
                            MaterialPageRoute(builder: (_) => const SettingsScreen(
                              openReloginOnStart: true,
                            )),
                          )
                        : () {
                            widget.openOfficialLogin!();
                            Navigator.maybePop(context);
                          },
                  ),
              ],
            ),
          ),
        ),
      );
    }
    // 진행값이 실제로 있을 때만 진행 화면을 보인다. scope만 있거나 서버 허용만으로는
    // "공유하고 있어요."를 보이지 않는다(가짜 성공 금지, P2-1).
    final showProgress = _progress != null;
    // 이미 공유 중인데 진행값을 아직 못 읽었으면 동의 화면 대신 안내를 보인다(P3-10).
    final showProgressUnavailable = !showProgress && _alreadySharing;
    final restartActive = restartNotice != null;
    final obligationsBlocked =
        !restartActive &&
        !showProgress &&
        !showProgressUnavailable &&
        _restart.setupBlockedByObligations.value;
    final setupBlocked = restartActive || obligationsBlocked;
    final displayedError = obligationsBlocked
        ? controlUnfinishedSharedHistoryText
        : _error;
    return Scaffold(
      appBar: AppBar(title: const Text('지도에 자료 공유하기')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (restartNotice != null) ...[
                restartNotice,
                const SizedBox(height: 16),
              ],
              if (showProgress)
                _buildProgress()
              else if (showProgressUnavailable)
                Text(
                  '이미 공유하고 있어요. 진행 상황을 지금 불러오지 못했어요. 잠시 뒤 다시 확인해요.',
                  key: const Key('sharingSetupProgressUnavailable'),
                  style: Theme.of(context).textTheme.bodyMedium,
                )
              else if (_bindingConflict != null)
                _buildBindingConflict()
              else if (_approvedScope == null)
                _buildIntro(restartBlocked: setupBlocked)
              else if (_existingConsent != null)
                _buildExistingConsent(restartBlocked: setupBlocked)
              else
                _buildConsent(restartBlocked: setupBlocked),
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
              if (_waitingForSync) ...[
                const SizedBox(height: 16),
                Text(
                  '동기화가 끝나면 이어서 공유를 시작해요.',
                  key: const Key('sharingSetupSyncWait'),
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.primary,
                    fontSize: 13,
                    height: 1.5,
                  ),
                ),
              ],
              if (_ownerReauthRequired) ...[
                const SizedBox(height: 16),
                const Text('로그인한 지 오래되었거나 연결이 끊겼어요. 이 휴대폰에 연결된 카카오 계정으로 다시 로그인해 주세요.'),
              ],
              if (displayedError != null && !restartActive) ...[
                const SizedBox(height: 16),
                Text(
                  displayedError,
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

  Future<ReconfirmationResult> _retryPendingReconfirmation() async {
    final result = await _gate.continuePendingReconfirmation();
    if (mounted && (result == null || result.outcome == ReconfirmationOutcome.saved)) {
      setState(() => _pendingReconfirmation = null);
    }
    return result ?? const ReconfirmationResult(ReconfirmationOutcome.saved);
  }

  Widget _buildIntro({bool restartBlocked = false}) {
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
          '공유를 철회하면 지도에서 내려가고, 서버에 보관한 백업 자료(처리 중·취하 포함)도 모두 지워져요. 카카오 연결을 끊으면 계정도 지워져요. 휴대폰의 신고는 그대로 남아요.\n'
          '다시 공유하면 전체 자료를 다시 올려요.',
          style: TextStyle(fontSize: 13, height: 1.6),
        ),
        const SizedBox(height: 24),
        FilledButton(
          key: const Key('sharingSetupLogin'),
          onPressed: _busy || restartBlocked ? null : () => _startLogin(),
          child: Text(
            _busy
                ? '연결된 카카오 계정으로 공유를 준비하고 있어요.'
                : _retryBinding
                ? '연결 정보 확인'
                : _ownerVerificationNeeded || _retryLoginMethod
                ? '로그인 방법 선택'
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

  Widget _buildBindingConflict() {
    final conflict = _bindingConflict!;
    final recheck = _retryBinding || _ownerChange == null;
    final blocked = _ownerChangeFailure == OwnerChangeFailure.sharingHistory ||
        _ownerChangeFailure == OwnerChangeFailure.officialLoginRequired;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(blocked
            ? '이 안전신문고 아이디에 이미 연결한 카카오 계정이 있어요.'
            : '이 안전신문고 아이디에 이미 연결한 카카오 계정이 있어요. 그 계정으로 로그인해 주세요.'),
        if (conflict.maskedEmail case final email?) Text('이메일 $email'),
        const SizedBox(height: 16),
        if (!blocked)
          FilledButton(
            key: const Key('sharingBindingRecovery'),
            onPressed: _busy ? null : recheck ? _startLogin : _startOwnerRecovery,
            child: Text(recheck
                ? _ownerChangeFailure == OwnerChangeFailure.busy
                    ? '다시 확인'
                    : '연결 정보 확인'
                : _retryLoginMethod ? '로그인 방법 선택'
                : _retryRecoveryLogin ? '다시 로그인' : '연결한 계정으로 로그인'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('나중에'),
        ),
      ],
    );
  }

  Widget _buildConsent({bool restartBlocked = false}) {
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
            onPressed: _busy || restartBlocked ? null : () => _startLogin(),
            child: Text(
              _busy
                  ? '연결된 카카오 계정으로 공유를 준비하고 있어요.'
                  : _ownerReauthRequired
                  ? '다시 로그인'
                  : '공유 설정 계속하기',
            ),
          ),
        ],
        const SizedBox(height: 12),
        CheckboxListTile(
          value: _consentChecked,
          onChanged: _busy || _starting || _waitingForSync || restartBlocked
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
          onPressed: (_consentChecked &&
                  !_busy &&
                  !_starting &&
                  !_waitingForSync &&
                  !restartBlocked &&
                  _policy != null)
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

  /// 단계별 제목·설명. 값은 영속 진행 상태에서만 읽는다. 전체 건수(분모)는
  /// 지금 모델에 검증된 값이 없어 보이지 않고 「알 수 없어요」로 말한다.
  (String, String) _progressWords(ShareUploadProgress p) {
    final n = p.checkedReports;
    final k = p.pendingReports;
    final waitReason = p.waitReason;
    if (p.phase == ShareUploadPhase.complete && k == 0) {
      return ('공유를 마쳤어요', '확인한 $n건을 모두 보냈어요. 새 신고는 동기화할 때 자동으로 이어져요.');
    }
    if (waitReason != null &&
        (p.phase == ShareUploadPhase.paused ||
            p.phase == ShareUploadPhase.blocked ||
            p.phase == ShareUploadPhase.waiting)) {
      return switch (waitReason) {
        ShareUploadWaitReason.userPaused => (
          '잠시 멈춰 있어요',
          '직접 멈춘 상태예요. 확인한 $n건, 남은 전송 $k건은 그대로 있어요.',
        ),
        ShareUploadWaitReason.otherSyncRunning => (
          '다른 작업이 끝나길 기다려요',
          '동기화가 끝나면 자동으로 이어서 해요.',
        ),
        ShareUploadWaitReason.officialRateLimited => (
          '잠시 기다리고 있어요',
          '안전신문고가 요청을 일시적으로 받지 않아요. 시간이 지나면 자동으로 이어서 해요.',
        ),
        ShareUploadWaitReason.networkUnavailable => (
          '인터넷이 연결되면 이어서 해요',
          '연결이 돌아오면 자동으로 이어져요.',
        ),
        ShareUploadWaitReason.authenticationRequired => (
          '다시 확인이 필요해요',
          '로그인을 다시 해 주세요.',
        ),
        ShareUploadWaitReason.connectionRequired => (
          '다시 확인이 필요해요',
          '이 휴대폰에서 다시 연결해 주세요.',
        ),
        ShareUploadWaitReason.consentRequired => (
          '다시 확인이 필요해요',
          '공유 동의를 다시 확인해 주세요.',
        ),
        ShareUploadWaitReason.sharingNotSelected => (
          '공유가 꺼져 있어요',
          '공유를 켜면 이어서 해요.',
        ),
        ShareUploadWaitReason.scopeChanged => (
          '공유 대상이 바뀌었어요',
          '계정이나 설정이 바뀌어 처음부터 다시 확인해야 해요.',
        ),
        ShareUploadWaitReason.storageUnavailable => (
          '저장 공간을 읽지 못했어요',
          '잠시 뒤 자동으로 다시 해요. 계속 멈춰 있으면 휴대폰 저장 공간이 남아 있는지 확인해 주세요.',
        ),
        ShareUploadWaitReason.causeUnknown => (
          '잠시 멈췄어요',
          '자동으로 다시 시도해요. 계속 멈춰 있으면 설정의 도움·문의로 알려 주세요.',
        ),
        ShareUploadWaitReason.updateRequired => (
          '앱 업데이트가 필요해요',
          'Play 스토어에서 업데이트하면 이어서 해요.',
        ),
        // 예전 전송 기록을 확인하지 못해 완료로 치지 않는 상태(저장소 오류와 구분).
        ShareUploadWaitReason.historicalEvidenceUnconfirmed => (
          '예전 전송 기록을 확인하는 중이에요',
          '확인이 끝나기 전에는 완료로 세지 않아요. 끝나면 자동으로 이어서 해요.',
        ),
      };
    }
    if (p.phase == ShareUploadPhase.blocked) {
      return ('잠시 멈췄어요', '앱을 열면 자동으로 이어서 해요.');
    }
    if (p.collectionComplete && k > 0) {
      // 저장 확인 중은 서버가 이미 받았다는 영수증 근거가 있을 때만 쓴다.
      if (p.serverProcessingReports == k) {
        return (
          '저장됐는지 확인하고 있어요',
          '보낸 신고가 서버에 저장됐는지 확인하는 중이에요. 잠시 걸릴 수 있어요.',
        );
      }
      return ('신고 확인은 끝났어요', '$k건을 차례로 보내고 있어요. 다 보내면 지도에 보여요.');
    }
    if (p.phase == ShareUploadPhase.queued) {
      return ('곧 시작해요', '신고 확인을 준비하고 있어요.');
    }
    return ('신고를 확인하고 있어요', '지금까지 $n건을 확인했어요. 전체가 몇 건인지는 아직 알 수 없어요.');
  }

  /// 멈춤 사유에 맞는 기존 화면으로 가는 버튼. 새 화면은 만들지 않는다.
  /// 동의 확인(consentRequired)은 따로 열 화면이 없어 버튼을 두지 않는다.
  (String, Future<void> Function())? _progressAction(ShareUploadProgress p) {
    if (p.phase != ShareUploadPhase.paused &&
        p.phase != ShareUploadPhase.blocked &&
        p.phase != ShareUploadPhase.waiting) {
      return null;
    }
    Future<void> settings(bool relogin) async {
      final open = widget.openSettings;
      if (open != null) return open(context, relogin: relogin);
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => SettingsScreen(openReloginOnStart: relogin),
        ),
      );
    }

    return switch (p.waitReason) {
      ShareUploadWaitReason.authenticationRequired => (
        '로그인하기',
        () => settings(true),
      ),
      ShareUploadWaitReason.scopeChanged => (
        '설정 열기',
        () => settings(false),
      ),
      ShareUploadWaitReason.updateRequired => (
        '업데이트하기',
        () async {
          final requirement = UpdateRequirement.current.value;
          await Navigator.of(context).push<void>(
            MaterialPageRoute(
              builder: (_) => UpdateRequiredScreen(requirement: requirement),
            ),
          );
        },
      ),
      ShareUploadWaitReason.connectionRequired => (
        '다시 연결하기',
        () async {
          await confirmWriterTakeover(context, _gate);
        },
      ),
      _ => null,
    };
  }

  Widget _buildProgress() {
    final progress = _progress;
    final words = progress == null ? null : _progressWords(progress);
    return Column(
      key: const Key('sharingProgress'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          words?.$1 ?? '진행 상태를 불러오는 중이에요',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.5),
        ),
        const SizedBox(height: 12),
        if (progress != null) ...[
          Text(
            words!.$2,
            style: const TextStyle(fontSize: 13, height: 1.5),
          ),
          const SizedBox(height: 8),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final line in sharingProgressCountLines(progress))
                Text(
                  line,
                  style: const TextStyle(fontSize: 13, height: 1.6),
                ),
            ],
          ),
        ],
        const SizedBox(height: 8),
        const Text(
          '모든 신고(처리 중·취하 포함)를 서버에 백업하고, 답변이 끝난 신고만 지도에 공개해요.',
          style: TextStyle(fontSize: 12, height: 1.5),
        ),
        const SizedBox(height: 16),
        if (progress != null && _progressAction(progress) != null) ...[
          OutlinedButton(
            key: const Key('sharingProgressAction'),
            onPressed: _progressAction(progress)!.$2,
            child: Text(_progressAction(progress)!.$1),
          ),
          const SizedBox(height: 8),
        ],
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

/// D540: reports that can never be sent stay out of the "전송 대기" count and
/// get their own plain-language line instead.
List<String> sharingProgressCountLines(ShareUploadProgress progress) => [
  '신고 확인 ${progress.checkedReports}건 / '
      '서버 보관 완료 ${progress.completedReports}건 '
      '(지도 공개 ${progress.publishedReports}건) / '
      '전송 대기 ${progress.pendingReports}건',
  if (progress.cannotSendReports > 0)
    '확인 필요 ${progress.cannotSendReports}건',
];

/// 대기 뒤 다시 시작할 때 필요한 값. 동기화가 끝나면 이 값 그대로 시작을 재시도한다.
class _ShareStartWait {
  const _ShareStartWait({
    required this.flow,
    required this.accountKey,
    required this.scope,
    required this.reason,
    required this.markSelected,
    required this.confirmedStart,
    required this.startStore,
    required this.grantId,
    required this.existingConsent,
  });

  final int flow;
  final Object accountKey;
  final ShareUploadScope scope;
  final ShareUploadStartReason reason;
  final bool markSelected;
  final FirstShareConfirmation? confirmedStart;
  final CommunityStore? startStore;
  final String? grantId;
  final bool existingConsent;
}
