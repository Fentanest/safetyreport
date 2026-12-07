import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community/report/setup_progress_reporter.dart';
import '../community/diagnostics/runtime_diagnostics.dart'
    show RuntimeDiagEvent, RuntimeDiagStage, RuntimeDiagnostics;
import '../community/gate/community_gate.dart';
import '../community/sharing/sharing_assembly.dart';
import '../providers/report_provider.dart';
import '../models/app_mode.dart';
import '../services/app_prefs_keys.dart';
import '../services/community_auth_service.dart';
import '../services/control_bootstrap_inspection.dart'
    show hasCommunityStoreSharedHistory;
import '../services/local_database_exchange.dart';
import '../services/local_db_service.dart';
import '../services/local_owner/local_owner_identity.dart';
import '../services/local_owner/owner_failure_report.dart';
import '../services/db_failure.dart';
import '../services/file_storage.dart' show DatabaseStorageBusy;
import '../widgets/app_splash.dart';
import '../widgets/community_candidate_confirmation.dart';
import '../widgets/official_account_reset_dialog.dart';
import '../widgets/local_owner_confirmation.dart';
import '../services/pending_db_import_action.dart';
import '../services/local_owner/direct_kakao_owner.dart';
import '../services/pending_standalone_credentials.dart';
import '../services/server_connection_service.dart';
import '../services/server_restore_client.dart';
import '../services/server_restore_entry.dart';
import '../services/server_restore_service.dart';
import '../services/local_owner/restore_token_holder.dart';
import '../services/standalone_auth_service.dart';
import '../theme/sr_colors.dart';
import '../widgets/sr_snack_bar.dart';
import '../theme/sr_tokens.dart';

enum _Step { selectMode, serverConfig, standaloneConfig }

class SetupScreen extends StatefulWidget {
  const SetupScreen({
    super.key,
    this.initialMode,
    this.onModeSelected,
    this.initialNotice,
    this.accountRecovery = false,
    this.offerKakaoSwitch = false,
    this.credentials,
    this.localOwnerIdentity,
  });

  /// 첫 화면(로그인, [onModeSelected] 있음)에서는 입력한 Standalone 자격을 여기에 메모리로만 남긴다.
  /// 게이트·권한 뒤 [initialMode] 가 standalone 으로 다시 열릴 때 값이 있으면 같은 로그인 경로를 자동 실행한다.
  final PendingStandaloneCredentials? credentials;

  final String? initialNotice;
  final bool accountRecovery;

  /// official_account_taken: 다른 카카오 계정으로 다시 로그인하는 버튼을 보인다.
  final bool offerKakaoSwitch;

  /// 직접 카카오 주인 확인. 비우면 제품 확인자 [DirectKakaoOwner.instance]를 쓴다.
  /// 시험은 이 인자로 가짜(또는 가짜 backend의 실제 확인자)를 넣는다. 주입 자리는
  /// 이 인자 하나다.
  final LocalOwnerIdentity? localOwnerIdentity;

  /// 테스트에서만: 폰 DB 주인 대조·기록을 바꿔 끼운다. null 이면 실제 [LocalDbService].
  /// 위젯 시험(FakeAsync zone)에서 실제 SQLite I/O가 멈추는 것을 피한다.
  /// 실제 DB 동작은 `test/storage/account_owner_test.dart`가 맡는다.
  @visibleForTesting
  static Future<String> Function(String memberId)? ownerCheckOverride;

  /// 테스트에서만: 빈 주인의 기록을 바꿔 끼운다. null 이면 실제 [LocalDbService].
  @visibleForTesting
  static Future<String> Function(String memberId)? ownerAdoptOverride;

  /// 테스트 전용: 마지막 주인 확인이 「빈 DB 신규 채택」이었는지(P0-1 회귀 방지).
  @visibleForTesting
  static bool? lastOwnerWasEmptyForTest;

  /// 테스트 전용: `/nonce` 응답을 바꿔 끼운다(네트워크 없이 복원 흐름 진입).
  @visibleForTesting
  static Future<ServerRestoreNonce?> Function()? restoreNonceOverride;

  /// 테스트 전용: 복원 대화상자 직전에 메모리 id_token 이 살아 있었는지.
  @visibleForTesting
  static bool? lastRestoreIdTokenPresentForTest;

  /// 테스트 전용: 복원 클라이언트를 바꿔 끼운다. 운영에서는 null 이라
  /// [ServerRestoreClient.configured] 를 그대로 쓴다. 빈 DB 복원 제안이 실제
  /// 대화상자까지 도달하는 두 화면 흐름을 네트워크 없이 시험하기 위한 주입점이다.
  @visibleForTesting
  static ServerRestoreClient? Function()? restoreClientOverride;

  final AppMode? initialMode;
  final ValueChanged<AppMode>? onModeSelected;

  /// 테스트에서 실제 안전신문고 로그인 대신 쓰는 함수. null 이면 [StandaloneAuthService.login].
  @visibleForTesting
  static Future<void> Function(String username, String password)?
  standaloneLoginOverride;

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  late _Step _step;

  /// 주인 확인자: 위젯 인자, 없으면 제품 확인자.
  LocalOwnerIdentity get _ownerIdentity =>
      widget.localOwnerIdentity ?? DirectKakaoOwner.instance;

  @override
  void initState() {
    super.initState();
    _errorMessage = widget.initialNotice;
    // 모바일 일원화(2026-10-24): 모드 선택 화면 없이 바로 안전신문고 로그인으로 시작한다.
    // Client 서버 설정 단계는 코드만 남기고 진입하지 않는다(initialMode server 를 넘기는 호출부도 없앴다).
    _step = switch (widget.initialMode) {
      AppMode.server => _Step.serverConfig,
      AppMode.standalone || null => _Step.standaloneConfig,
    };
    if (widget.accountRecovery && _step == _Step.standaloneConfig) {
      unawaited(_loadInterruptedOwnerChange());
    }
    final carried = widget.credentials;
    if (widget.onModeSelected == null &&
        widget.initialMode == AppMode.standalone &&
        carried != null &&
        !carried.isEmpty) {
      // 게이트·권한을 지난 뒤: 처음 입력한 값으로 이어서 진행한다.
      // 첫 화면에서 공식 로그인까지 마쳤으면 다시 로그인하지 않고 주인 번호가
      // 그대로인지(비대화식)만 확인한 뒤 설정을 적용한다. 다르면 전체를 다시 한다.
      _usernameController.text = carried.username;
      _passwordController.text = carried.password;
      _phoneController.text = carried.phone;
      _loading = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        try {
          if (carried.officialLoginDone) {
            await _applyCarriedLogin();
          } else {
            await _loginStandalone();
          }
        } finally {
          carried.clear();
          if (mounted && _loading) setState(() => _loading = false);
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant SetupScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.accountRecovery &&
        oldWidget.initialNotice != widget.initialNotice) {
      _errorMessage = widget.initialNotice;
    }
  }

  final _urlController = TextEditingController();
  final _apiController = TextEditingController();
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _phoneController = TextEditingController();
  bool _obscurePw = true;
  bool _loading = false;

  /// 첫 실행 빈 DB 복원 후보일 때 로그인 전에 받은 서버 nonce(메모리만).
  String? _restoreNonce;
  /// 같은 로그인에서 받은 id_token(메모리만, 복원 대화상자에 넘긴다).
  RestoreTokenHolder? _restoreIdToken;
  /// 주인 확인 결과가 빈 DB(새 기록)였는지. 빈 DB 복원 제안 조건이다.
  bool _ownerWasEmpty = false;
  String? _ownerMemberId;

  /// 직접 카카오 주인 확인 중인가(공식 로그인 성공 뒤, 설정 적용 전).
  bool _verifyingOwner = false;

  /// 주인 단계에서 멈춘 이유(취소·실패·불일치). 건너뛰기 버튼은 두지 않는다.
  String? _ownerError;

  /// 로그인 뒤 대기 DB 가져오기 중(버튼 문구용).
  bool _importing = false;
  String? _errorMessage;

  InterruptedOwnerChange? _interruptedOwnerChange;
  bool _interruptedOfficialReady = false;
  String? _interruptedError;

  Future<InterruptedOwnerChange?> _readInterruptedOwnerChange() async {
    if (!widget.accountRecovery || SetupScreen.ownerCheckOverride != null) return null;
    return LocalOwnerChange.interruptedChange();
  }

  Future<void> _loadInterruptedOwnerChange() async {
    try {
      final change = await _readInterruptedOwnerChange();
      if (!mounted || change == null) return;
      final ready = await LocalOwnerChange.canConfirmInterruptedOwner(change);
      if (!mounted || _loading) return;
      setState(() {
        _interruptedOwnerChange = change;
        _interruptedOfficialReady = ready;
        _errorMessage = null;
      });
    } catch (_) {
      // The login action repeats the real recovery read and surfaces a
      // failure before it applies any settings.
    }
  }

  Future<void> _resumeOwnerChange(InterruptedOwnerChange change) async {
    if (!mounted) return;
    final identity = _ownerIdentity;
    if (identity is! DirectKakaoOwner) {
      setState(() => _interruptedError = '카카오 계정을 확인하지 못했어요. 다시 시도해 주세요.');
      return;
    }
    final route = ModalRoute.of(context);
    bool current() => mounted && identical(_interruptedOwnerChange, change) &&
        route?.isActive != false;
    try {
      final result = await identity.verify(
        interaction: localOwnerInteraction(context),
        current: current,
      );
      if (!current()) return;
      switch (result) {
        case LocalOwnerVerified():
          await LocalOwnerChange.resumeInterruptedChange(
            change: change,
            localOwner: identity,
            confirmation: result,
            screenCurrent: current,
          );
          if (!mounted || !current()) return;
          final gate = context.read<CommunityGate?>();
          setState(() {
            _interruptedOwnerChange = null;
            _interruptedError = null;
          });
          await gate?.refreshNow();
        case LocalOwnerCancelled():
          setState(() => _interruptedError = '카카오 로그인을 취소했어요.');
        case LocalOwnerFailure(:final kind):
          setState(() => _interruptedError = reportOwnerFailure(kind));
      }
    } on OwnerChangeRejected catch (error) {
      if (!current()) return;
      setState(() => _interruptedError = error.failure == OwnerChangeFailure.wrongAccount
          ? '변경할 때 확인한 카카오 계정과 달라요. 이 휴대폰에 연결된 카카오 계정으로 다시 로그인해 주세요.'
          : error.toString());
    } catch (_) {
      if (current()) setState(() => _interruptedError = '연결 계정 변경을 마치지 못했어요. 다시 확인해 주세요.');
    }
  }

  Future<void> _startInterruptedOwnerConfirmation() async {
    final change = _interruptedOwnerChange;
    if (_loading || change == null) return;
    setState(() {
      _loading = true;
      _interruptedError = null;
    });
    try {
      await _resumeOwnerChange(change);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  bool _isPlayReviewDemoLogin(
    String username,
    String password,
    String rawPhone,
  ) {
    return LocalDbService.isPlayReviewDemoLogin(
      username: username,
      password: password,
      rawPhone: rawPhone,
    );
  }

  @override
  void dispose() {
    // 화면을 떠나면 복원 자격을 메모리에도 남기지 않는다.
    _restoreIdToken?.clear();
    _restoreIdToken = null;
    _restoreNonce = null;
    DirectKakaoOwner.clearLastLoginIdToken();
    _urlController.dispose();
    _apiController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _phoneController.dispose();
    super.dispose();
  }

  void _goToStep(_Step step) {
    setState(() {
      _step = step;
      _errorMessage = null;
    });
  }

  void _selectMode(AppMode mode) {
    if (widget.onModeSelected != null && mode == AppMode.server) {
      widget.onModeSelected!(mode);
    } else {
      _goToStep(
        mode == AppMode.server ? _Step.serverConfig : _Step.standaloneConfig,
      );
    }
  }

  Future<void> _enterDemo() async {
    // 대기 중인 백업 가져오기가 있으면 Demo 로 들어가기 전에 묻는다 — Demo 는 대기 작업을 버리고 필요 없어진 앱 사본을 정리한다.
    if (await PendingDbImportAction.read() != null) {
      if (!mounted) return;
      final proceed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('백업 가져오기 취소'),
          content: const Text(
            '선택한 백업을 아직 가져오지 않았어요.\n'
            'Demo로 들어가면 가져오기가 취소돼요. '
            '필요 없어진 앱 사본은 정리하고, 직접 고른 원본은 남겨요.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('돌아가기'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Demo로 들어가기'),
            ),
          ],
        ),
      );
      if (proceed != true || !mounted) return;
    }
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      await LocalDbService.seedPlayReviewDemo();
      if (!mounted) return;
      final provider = context.read<ReportProvider>();
      await provider.setStandaloneConfig(
        LocalDbService.playReviewDemoUsername,
        phoneNumber: LocalDbService.playReviewDemoPhone,
        isDemoMode: true,
      );
      await provider.refreshAll();
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(AppPrefsKeys.pendingDbImport);
      _finishSetup();
    } catch (e) {
      if (mounted) setState(() => _errorMessage = '데모 데이터를 준비하지 못했어요: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _finishSetup() {
    if (!mounted) return;
    // 모드 전환에서는 설정 화면 위에 SetupScreen이 push된다. 루트 흐름으로 돌아간다.
    final navigator = Navigator.of(context);
    if (navigator.canPop()) navigator.popUntil((route) => route.isFirst);
  }

  Future<void> _connectServer() async {
    final url = _urlController.text.trim();
    final key = _apiController.text.trim();
    if (url.isEmpty || key.isEmpty) {
      setState(() => _errorMessage = '서버 URL과 API Key를 모두 입력해주세요.');
      return;
    }
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      final result = await ServerConnectionService.testConnection(
        baseUrl: url,
        apiKey: key,
      );
      if (!mounted) return;
      if (!result.isOk) {
        setState(() => _errorMessage = result.message ?? '서버에 연결하지 못했어요.');
        return;
      }
      await context.read<ReportProvider>().setConfig(result.normalizedUrl, key);
      // 루트의 설정 완료 흐름이 다음 화면을 선택한다. 권한 화면을 다시 쌓지 않는다.
      _finishSetup();
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = '서버에 연결하지 못했어요.\n$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loginStandalone() async {
    final username = _usernameController.text.trim();
    final password = _passwordController.text;
    final rawPhone = _phoneController.text.trim();
    final phoneNumber = rawPhone.replaceAll(RegExp(r'[^0-9]'), '');
    if (_isPlayReviewDemoLogin(username, password, rawPhone)) {
      await _enterDemo();
      return;
    }
    // 새 설치에서도 심사용 demo/demo 입력은 카카오 없이 판별한다.
    // 실제 로그인·DB 가져오기는 기존 게이트와 권한 안내를 통과한 뒤 실행한다.
    if (username.isEmpty || password.isEmpty ||
        (phoneNumber.isEmpty && _interruptedOwnerChange == null)) {
      setState(() => _errorMessage = '아이디, 비밀번호, 휴대폰번호를 모두 입력해주세요.');
      return;
    }
    if (widget.onModeSelected != null) {
      // 첫 화면의 버튼은 실제 공식 인증을 바로 수행한다. 성공하면 주인 확인까지
      // 마친 뒤 메모리 자격과 함께 다음 단계로 넘긴다(디스크 저장 없음).
      // 카카오 확인·기존 DB 소유 검증 전에는 수집·설정 적용을 시작하지 않는다.
      setState(() {
        _loading = true;
        _errorMessage = null;
      });
      try {
        await _doOfficialLogin(username, password);
        if (!mounted) return;
        await _proceedAfterOfficialLogin(username, password, rawPhone);
      } catch (e) {
        if (mounted) {
          setState(() => _errorMessage = describeLoginFailure(e));
        }
      } finally {
        if (mounted) setState(() => _loading = false);
      }
      return;
    }
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      final interrupted = await _readInterruptedOwnerChange();
      if (!mounted) return;
      if (interrupted != null) {
        if (!interrupted.matchesOfficial(username)) {
          setState(() {
            _interruptedOwnerChange = interrupted;
            _interruptedError = '이 휴대폰 자료에 쓰던 안전신문고 아이디로 로그인해 주세요.';
          });
          return;
        }
        await LocalOwnerChange.requireInterruptedOwnerConfirmation(interrupted);
        if (!mounted) return;
        await _doOfficialLogin(username, password);
        if (!mounted) return;
        setState(() {
          _interruptedOwnerChange = interrupted;
          _interruptedOfficialReady = true;
          _interruptedError = null;
        });
        await _resumeOwnerChange(interrupted);
        return;
      }
      await _doOfficialLogin(username, password);
      if (!mounted) return;
      await _proceedAfterOfficialLogin(username, password, rawPhone);
    } catch (e, st) {
      if (isDbFailure(e)) {
        await DbFailureDiagnostics.record(
          e,
          st,
          stage: DbFailureStage.standaloneLogin,
          dbPath: LocalDbService.getDbPath,
        );
      }
      if (!mounted) return;
      setState(() => _errorMessage = describeLoginFailure(e));
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _importing = false;
        });
      }
    }
  }

  /// 설정 단계 보고(공식 로그인 시작·실패·성공). 공유 판정 문 뒤에만 둔다 —
  /// 미선택 폰에서는 옛 206 세션(토큰)이 남아 있어도 206 요청 0(P2-4).
  /// 판정을 읽지 못하면 보내지 않는다(false로 덮지 않음).
  Future<void> _reportSetupStage(String stage, {String? reason}) async {
    try {
      if (!await SharingScope.mayQueryServer()) return;
    } catch (_) {
      return;
    }
    await SetupProgressReporter.report(
      stage: stage,
      reason: reason,
      mode: 'standalone',
    );
  }

  /// 실제 안전신문고 로그인 한 번(토큰·암호 저장 포함). 성공·실패를 설정 단계 보고에 남긴다.
  /// 새 로그인 후보가 기존 설정과 섞이지 않게, 이어지는 주인 확인·설정 적용은
  /// 기존 credentialGeneration·계정 변경 보호 구간(`prepareStandaloneAccount`) 안에서
  /// 확정·취소한다. 실패한 후보의 토큰은 남기지 않는다.
  int? _officialLoginGeneration;
  String? _officialLoginUsername;

  Future<void> _doOfficialLogin(String username, String password) async {
    final loginOverride = SetupScreen.standaloneLoginOverride;
    // 설정 단계 보고(4-2): 공식 로그인 시작·실패(사유 코드)·성공. 아이디·비밀번호는 넣지 않는다.
    // 공유 판정 문 뒤에만 보낸다(P2-4a).
    unawaited(_reportSetupStage('official_login_started'));
    try {
      if (loginOverride != null) {
        await loginOverride(username, password);
      } else {
        await StandaloneAuthService.login(username, password);
      }
    } catch (e) {
      unawaited(
        _reportSetupStage(
          'official_login_failed',
          reason: officialLoginFailureReason(e),
        ),
      );
      rethrow;
    }
    _officialLoginGeneration = StandaloneAuthService.credentialGeneration;
    _officialLoginUsername = username;
    unawaited(_reportSetupStage('official_login_ok'));
  }

  /// 공식 로그인 성공 뒤: 직접 카카오 주인 확인 → 주인 기록 → 설정 적용(첫 화면이면 메모리 전달).
  /// 주인 확인 전에는 수집·설정 적용을 시작하지 않는다. 취소·실패는 이 단계에서
  /// 다시 시도한다(건너뛰기 없음, 기존 자료 삭제 0).
  Future<void> _proceedAfterOfficialLogin(
    String username,
    String password,
    String rawPhone,
  ) async {
    final memberId = await _verifyOwnerAndRecord(username);
    if (memberId == null || !mounted) return;
    if (widget.onModeSelected != null) {
      widget.credentials?.set(
        username: username,
        password: password,
        phone: rawPhone,
        officialLoginDone: true,
        ownerMemberId: memberId,
        restoreNonce: _restoreNonce,
        restoreIdToken: _restoreIdToken?.take(),
        restoreEligible: _ownerWasEmpty,
      );
      widget.onModeSelected!(AppMode.standalone);
      return;
    }
    await _applyOfficialConfig(username, rawPhone);
  }

  /// 두 번째 화면 자동 진행: 첫 화면에서 공식 로그인까지 마쳤으면 다시 로그인하지 않고
  /// 주인 번호가 그대로인지(비대화식)만 확인한 뒤 설정을 적용한다. 다르면 전체를 다시 한다.
  Future<void> _applyCarriedLogin() async {
    final carried = widget.credentials;
    if (carried == null || carried.isEmpty) return;
    final identity = _ownerIdentity;
    String? current;
    try {
      current = await identity.currentKakaoId();
    } catch (_) {
      current = null;
    }
    if (!mounted) return;
    if (carried.officialLoginDone &&
        carried.username == _usernameController.text.trim() &&
        carried.ownerMemberId.isNotEmpty &&
        carried.ownerMemberId == current) {
      // 첫 화면에서 빈 DB 복원용으로 받아 둔 nonce·id_token 은 메모리에서 이어받는다.
      _restoreNonce = carried.restoreNonce;
      _restoreIdToken = RestoreTokenHolder()..put(carried.restoreIdToken);
      _ownerWasEmpty = carried.restoreEligible;
      _ownerMemberId = carried.ownerMemberId;
      try {
        await _applyOfficialConfig(carried.username, carried.phone);
      } finally {
        // 복원용 nonce·id_token 을 모두 넘겼으면 메모리 자격을 비운다.
        carried.clear();
      }
      return;
    }
    await _loginStandalone();
  }

  /// 직접 카카오 주인 확인 + 폰 DB 주인 대조·기록. 성공하면 주인 번호를 돌려준다.
  /// 실패·취소·불일치면 화면에 이유를 보이고 null 을 돌려준다(호출자는 머문다).
  /// 진행 중에 아이디 입력이 바뀌면 결과를 버린다. 불일치·기록 실패 때 후보 토큰은
  /// 지운다 — 다른 계정의 토큰을 기존 설정과 섞지 않는다. 일시 실패는 토큰을 남기고
  /// 다시 시도한다.
  Future<String?> _verifyOwnerAndRecord(String username) async {
    final attempted = username.trim();
    final identity = _ownerIdentity;
    setState(() {
      _verifyingOwner = true;
      _ownerError = null;
    });
    try {
      final route = ModalRoute.of(context);
      bool current() =>
          mounted &&
          route?.isActive != false &&
          _usernameController.text.trim() == attempted &&
          _officialLoginUsername == attempted &&
          _officialLoginGeneration ==
              StandaloneAuthService.credentialGeneration;

      final generation = _officialLoginGeneration;
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final config = prefs.getInt('native_config_generation') ?? 0;
      OwnerConfirmationDb? database;
      Future<OwnerConfirmationDb?> readDatabase() async {
        if (SetupScreen.ownerCheckOverride != null) return null;
        final scope = await LocalDbService.ownerConfirmationScope();
        database ??= scope;
        return scope;
      }

      if (!mounted || !current()) return null;
      // 빈 DB 복원 후보면 주인 확인 카카오 로그인 전에 서버 nonce 를 먼저 받는다.
      // 받지 못하면 nonce 없이 일반 주인 확인으로 폴백한다(로그인 한 번 유지).
      _restoreNonce = (await _tryRestoreNonce())?.nonce;
      if (!mounted || !current()) return null;
      final serverNonce = _restoreNonce;
      final LocalOwnerResult result = identity is DirectKakaoOwner
          ? await identity.verify(
              interaction: localOwnerInteraction(context),
              current: current,
              databaseScope: readDatabase,
              serverNonce: serverNonce,
            )
          : await identity.verify(
              interaction: localOwnerInteraction(context),
              current: current,
              databaseScope: readDatabase,
            );
      if (!current()) return null;
      switch (result) {
        case LocalOwnerVerified(:final memberId):
          var verdict = 'unknown';
          var wasEmpty = false;
          var useRestoreAccept = false;
          Future<bool> sameScope() async {
            await prefs.reload();
            return current() &&
                generation == _officialLoginGeneration &&
                (prefs.getInt('native_config_generation') ?? 0) == config &&
                await readDatabase() == database && current();
          }

          Future<bool> evaluateOwner() async {
            if (!await sameScope()) return false;
            verdict = await (SetupScreen.ownerCheckOverride?.call(memberId) ??
                LocalDbService.checkOwner(memberId));
            return true;
          }

          Future<bool> checkOwner() async {
            if (!await evaluateOwner()) return false;
            final next = verdict;
            // TOCTOU: 빈 DB 로 시작한 복원 accept 중 상태가 바뀌면 fail-closed.
            if (useRestoreAccept && next != 'empty') return false;
            if (next == 'empty') wasEmpty = true;
            return (next == 'ok' || next == 'empty') && await sameScope();
          }

          Future<bool> recordOwner() async {
            if (!await sameScope()) return false;
            if (verdict == 'empty') {
              verdict =
                  await (SetupScreen.ownerAdoptOverride?.call(memberId) ??
                      LocalDbService.adoptOwnerIfEmpty(
                        memberId,
                        expectedDatabase: database,
                        checkScope: () {
                          if (!current() ||
                              (prefs.getInt('native_config_generation') ?? 0) != config) {
                            throw StateError('owner_scope_changed');
                          }
                        },
                      ));
            }
            // If the transaction committed, keep the credential even when
            // the originating screen has already been dismissed.
            return verdict == 'ok';
          }
          // accept 분기 **전에** 초기 판정을 확인한다. acceptForRestore 는
          // checkOwner 콜백이 실행되기 전에 고르므로, 여기서 wasEmpty 를
          // 평가해야 한다(2차 검수 P0). adopt 는 이 뒤 recordOwner 에서 일어난다.
          if (!await evaluateOwner()) return null;
          final initialVerdict = verdict;
          useRestoreAccept =
              serverNonce != null &&
              initialVerdict == 'empty' &&
              identity is DirectKakaoOwner;
          if (initialVerdict == 'ok' || initialVerdict == 'empty') {
            verdict = initialVerdict;
            wasEmpty = initialVerdict == 'empty';
            final accepted = useRestoreAccept
                ? await identity.acceptForRestore(
                    result,
                    current: checkOwner,
                    recordOwner: recordOwner,
                  )
                : await identity.accept(
                    result,
                    current: checkOwner,
                    recordOwner: recordOwner,
                  );
            if (accepted) {
              // adopt 가 verdict 를 'ok' 로 바꾸므로 채택 전 값을 따로 보관한다(P0-1).
              _ownerWasEmpty = wasEmpty;
              SetupScreen.lastOwnerWasEmptyForTest = wasEmpty;
              _ownerMemberId = memberId;
              if (wasEmpty && identity is DirectKakaoOwner) {
                _restoreIdToken = RestoreTokenHolder()
                  ..put(identity.takeLastLoginIdToken());
              }
              return memberId;
            }
          }
          if (!current()) return null;
          if (verdict == 'mismatch' || verdict == 'quarantined') {
            await StandaloneAuthService.clearToken();
          }
          if (mounted) {
            setState(() => _ownerError = _ownerRecordMessage(verdict));
          }
          return null;
        case LocalOwnerCancelled():
          if (mounted) {
            setState(
              () => _ownerError =
                  '카카오 로그인을 취소했어요. 카카오 계정을 확인해야 앱을 쓸 수 있어요. 다시 확인해 주세요.',
            );
          }
          return null;
        case LocalOwnerFailure(:final kind):
          if (mounted) {
            setState(() => _ownerError = reportOwnerFailure(kind));
          }
          return null;
      }
    } catch (_) {
      if (mounted) {
        setState(() => _ownerError = '카카오 계정을 확인하지 못했어요. 다시 확인해 주세요.');
      }
      return null;
    } finally {
      if (mounted) setState(() => _verifyingOwner = false);
    }
  }

  /// 첫 실행 빈 DB 복원 후보일 때만 `/nonce` 를 먼저 받는다. 받지 못하면 null
  /// (nonce 없이 일반 주인 확인으로 폴백). 조건은 발주서 §2.5-1 그대로다.
  ///
  /// 닫힌 사유 코드만 진단에 남긴다(토큰·계정·개인정보·원문 예외 금지).
  void _emitRestoreNonceClosed(String code) => RuntimeDiagnostics.emit(
    RuntimeDiagEvent.bootstrap,
    RuntimeDiagStage.result,
    code: code,
  );

  Future<ServerRestoreNonce?> _tryRestoreNonce() async {
    final override = SetupScreen.restoreNonceOverride;
    if (override != null) return override();
    // 시험 주입(ownerCheckOverride)은 실제 주인 확인을 대신하므로 nonce 대상이 아니다.
    if (SetupScreen.ownerCheckOverride != null) return null;
    final client = _restoreClient();
    if (client == null) {
      _emitRestoreNonceClosed('restore_nonce_not_configured');
      return null;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (prefs.getBool(AppPrefsKeys.standaloneDemoMode) ?? false) {
        _emitRestoreNonceClosed('restore_nonce_demo');
        return null;
      }
      if ((prefs.getString(AppPrefsKeys.pendingDbImport) ?? '').isNotEmpty) {
        _emitRestoreNonceClosed('restore_nonce_pending_import');
        return null;
      }
      final community = await LocalDatabaseExchange.communityDbPath();
      // 파일 존재만으로 막지 않는다. 앱 시작이 이미 만든 중립 community.db는
      // 공유 이력이 아니며, 복원 경로는 그 파일에 쓰기·회전 0으로 둔다.
      if (await hasCommunityStoreSharedHistory(community)) {
        _emitRestoreNonceClosed('restore_nonce_shared_history');
        return null;
      }
      // F2: 이미 주인이 있는 DB 에서는 서버 nonce 를 받지 않는다. nonce 로그인
      // 결과는 교환용 자격이 없어 일반 accept 와 섞이면 안 된다.
      final owner = await LocalDbService.dbOwner();
      if (owner != null && owner.isNotEmpty) {
        _emitRestoreNonceClosed('restore_nonce_owner_present');
        return null;
      }
      final db = await LocalDbService.db;
      final count = await db.rawQuery('SELECT COUNT(*) AS n FROM reports');
      if (((count.first['n'] as int?) ?? 0) != 0) {
        _emitRestoreNonceClosed('restore_nonce_reports_present');
        return null;
      }
      final blocked = await db.query(
        'sync_meta',
        columns: ['key'],
        where: 'key IN (?,?)',
        whereArgs: [
          LocalDbService.legacyResetMetaKey,
          ServerRestoreService.summaryMetaKey,
        ],
      );
      if (blocked.isNotEmpty) {
        _emitRestoreNonceClosed('restore_nonce_meta_blocked');
        return null;
      }
      return await client.requestNonce();
    } catch (_) {
      _emitRestoreNonceClosed('restore_nonce_request_failed');
      return null;
    }
  }

  /// 복원 클라이언트. 시험 주입([SetupScreen.restoreClientOverride])이 있으면 그것을,
  /// 없으면 빌드 설정의 서버 주소로 만든 실제 클라이언트를 쓴다.
  ServerRestoreClient? _restoreClient() =>
      (SetupScreen.restoreClientOverride?.call()) ??
      ServerRestoreClient.configured();

  /// 주인 확인으로 빈 DB(새 기록)가 확인된 직후, 서버 백업 제안·복원을 한다.
  /// id_token·nonce 는 메모리에만 있고 끝나면 지운다.
  Future<bool> _maybeRestoreFresh(String username) async {
    var restored = false;
    final idToken = _restoreIdToken;
    SetupScreen.lastRestoreIdTokenPresentForTest = idToken?.isPresent;
    try {
      final nonce = _restoreNonce;
      if (!_ownerWasEmpty ||
          nonce == null ||
          idToken == null ||
          !idToken.isPresent) {
        return false;
      }
      final client = _restoreClient();
      if (client == null) return false;
      if (!mounted) return false;
      final accepted = await showServerRestoreOffer(context);
      if (!accepted || !mounted) return false;
      final memberId = _ownerMemberId ?? '';
      if (memberId.isEmpty) return false;
      final service = ServerRestoreService(client: client);
      try {
        final outcome = await runWithRestoreProgress(context, (onProgress) {
          return service.restore(
            mode: ServerRestoreMode.fresh,
            datasetKey: datasetKeyForOfficialId(username),
            idToken: idToken,
            memberId: memberId,
            reauth: () => _restoreReauth(memberId),
            onProgress: onProgress,
          );
        });
        restored = outcome.restored > 0;
        if (mounted) {
          showSrSnack(
            context,
            outcome.restored == 0
                ? '서버에 보관된 백업 신고가 없어요.'
                : '서버 백업을 받아왔어요.',
            kind: SrSnackKind.success,
          );
        }
      } on ServerRestoreFailure catch (error) {
        if (mounted) {
          showSrSnack(
            context,
            restoreFailureMessage(error.kind),
            kind: SrSnackKind.error,
          );
        }
      } on DbBusyException catch (error) {
        if (mounted) {
          showSrSnack(context, error.message, kind: SrSnackKind.error);
        }
      } on DatabaseStorageBusy catch (error) {
        RuntimeDiagnostics.restoreFailure(
          code: 'restore_storage_busy',
          phase: 'fresh',
          error: error,
        );
        if (mounted) {
          showSrSnack(
            context,
            '다른 작업이 끝난 뒤 다시 시도해 주세요.',
            kind: SrSnackKind.error,
          );
        }
      } catch (error) {
        // PlatformException·FileSystemException·StateError 도 조용히 삼키지 않는다.
        RuntimeDiagnostics.restoreFailure(
          code: 'restore_unexpected_error',
          phase: 'fresh',
          error: error,
        );
        if (mounted) {
          showSrSnack(
            context,
            restoreFailureMessage(ServerRestoreErrorKind.serviceUnavailable),
            kind: SrSnackKind.error,
          );
        }
      }
    } finally {
      // 건너뛰기·취소·실패를 포함해 이 화면을 떠나면 토큰을 남기지 않는다.
      idToken?.clear();
      _restoreIdToken = null;
      _restoreNonce = null;
      DirectKakaoOwner.clearLastLoginIdToken();
    }
    return restored;
  }

  /// 다중 페이지 도중 401 만료 시 `/nonce` → 카카오 로그인(nonce)로 새
  /// id_token 을 받는다. 취소·실패·다른 계정이면 null(복원 취소).
  Future<String?> _restoreReauth(String expectedMemberId) async {
    final client = _restoreClient();
    if (client == null || !mounted) return null;
    try {
      final nonce = await client.requestNonce();
      if (!mounted) return null;
      final owner = DirectKakaoOwner.instance;
      final interaction = localOwnerInteraction(context);
      final candidate = await owner.authenticateCandidate(
        chooseMethod: interaction.chooseMethod,
        current: () => mounted,
        serverNonce: nonce.nonce,
      );
      if (candidate == null || !mounted) return null;
      final decision = await interaction.confirm(candidate.account);
      if (decision != LocalOwnerConfirmation.accept ||
          candidate.account.memberId != expectedMemberId) {
        DirectKakaoOwner.clearLastLoginIdToken();
        return null;
      }
      return owner.takeLastLoginIdToken() ?? candidate.idToken;
    } on ServerRestoreFailure {
      return null;
    }
  }

  /// 주인 확인을 다시 시도한다(공식 로그인은 되풀이하지 않는다).
  Future<void> _retryOwnerVerify() async {
    if (_loading || _verifyingOwner) return;
    final username = _usernameController.text.trim();
    if (username.isEmpty) return;
    if (_officialLoginUsername != username ||
        _officialLoginGeneration !=
            StandaloneAuthService.credentialGeneration) {
      await _loginStandalone();
      return;
    }
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      await _proceedAfterOfficialLogin(
        username,
        _passwordController.text,
        _phoneController.text.trim(),
      );
    } catch (e) {
      if (mounted) {
        setState(() => _errorMessage = describeLoginFailure(e));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _ownerRecordMessage(String verdict) {
    switch (verdict) {
      case 'mismatch':
        return '지금 로그인한 카카오 계정은 이 휴대폰에 연결된 계정과 달라요. 연결된 카카오 계정으로 다시 로그인해 주세요.';
      case 'quarantined':
        return '예전 자료에 연결된 카카오 계정을 확인하지 못해 그대로 두었어요. 다시 확인해 주세요.';
      case 'unknown':
        return '카카오 로그인 정보를 읽지 못했어요. 다시 확인해 주세요.';
      default:
        return '카카오 계정을 저장하지 못했어요. 다시 시도해 주세요.';
    }
  }

  /// DB 가져오기·복원 안내·설정 적용·마무리. 주인 확인을 마친 뒤에만 부른다.
  Future<void> _applyOfficialConfig(String username, String rawPhone) async {
    final phoneNumber = rawPhone.replaceAll(RegExp(r'[^0-9]'), '');
    final provider = context.read<ReportProvider>();
    final messenger = ScaffoldMessenger.of(context);
    // 모드 전환 시 settings_screen 이 저장한 pending_db_import 를 Standalone 모드를 켜기 **전에** 적용한다.
    // 가져올 입력을 먼저 검사한 뒤에야 개인 계정을 준비·변경한다.
    // setStandaloneConfig 가 먼저면 루트가 곧바로 게이트 통과 흐름(drain·자동 동기화·초기화 판정)을 시작해
    // 빈 DB 에 먼저 쓰거나 가져오기를 "작업 중"으로 거절시킬 수 있다. 모드가 꺼진 동안에는 그런 작업이 없다.
    final imported = await _applyPendingDbImport(
      beforeApply: () => provider.prepareStandaloneAccount(
        username,
        confirmAccountReset: () => confirmOfficialAccountReset(context),
      ),
    );
    if (imported.status == PendingDbImportStatus.kept) {
      // 결정을 받지 못했다(화면이 닫힘 등). 대기 작업을 남기고 모드도 켜지 않는다 — 다음 로그인에서 다시 시도.
      if (mounted) {
        setState(
          () => _errorMessage =
              'DB 가져오기를 마치지 못해 직접 쓰는 방식을 켜지 않았어요. 다시 로그인하면 다시 시도해요.',
        );
      }
      return;
    }
    // Retire old one-shot hints without sending users to an unsupported import.
    await (await SharedPreferences.getInstance()).remove(
      AppPrefsKeys.pcRestoreHintPending,
    );
    if (!mounted) return;
    // 빈 DB 복원 후보면 Standalone 를 켜기 전에 서버 백업을 제안·복원한다.
    // setStandaloneConfig 는 루트 전환·게이트·자동 동기화를 즉시 시작하므로
    // 그 뒤에 복원하면 화면이 닫히거나 빈 DB 동시 쓰기와 경합한다(P0-2).
    // 대기 DB 가져오기를 이미 적용했으면 빈 DB가 아니므로 복원하지 않는다.
    var restoredFresh = false;
    if (imported.status != PendingDbImportStatus.applied) {
      restoredFresh = await _maybeRestoreFresh(username);
    }
    if (!mounted) return;
    await provider.setStandaloneConfig(
      username,
      phoneNumber: phoneNumber,
      confirmAccountReset: () => confirmOfficialAccountReset(context),
    );
    _showImportOutcome(messenger, imported);
    if (imported.status == PendingDbImportStatus.applied || restoredFresh) {
      unawaited(provider.refreshAll());
    }
    // 설정 저장 후 루트가 다음 화면을 선택한다.
    _finishSetup();
  }

  /// `pending_db_import` 키에 저장된 [PendingDbImportAction] 을 적용한다.
  /// 성공하거나 사용자가 버릴 때만 지운다. 실패하면 남긴 채 "다시 시도 / 버리기"를 묻는다(SQ-B03).
  Future<PendingDbImportOutcome> _applyPendingDbImport({
    Future<void> Function()? beforeApply,
  }) async {
    if (mounted) setState(() => _importing = true);
    // 순서(applyPending): 과거 convert 거절 → 입력 검사 → 계정 준비(한 번) →
    // 카카오 확인(일회용 티켓) → 적용. 쓸 수 없는 입력은 카카오 확인을 묻기 전에
    // 거절되고, 받을 수 있는 입력만 확인 뒤 그 티켓으로 적용한다. 티켓은 일회용이라
    // '다시 시도'는 다시 확인해 새 티켓으로 한 번 더 적용한다.
    // 확인을 취소·실패하면 적용하지 않고 대기를 유지한다(kept, 다음 로그인에서 다시).
    var ownerUnconfirmed = false;
    String? note;
    // 확인자의 프로그램 오류(LocalOwnerFailure가 아닌 것)는 예전처럼 밖으로 올린다.
    Object? verifyError;
    return PendingDbImportAction.applyPending(
      beforeApply: beforeApply,
      ticketFor: (action) async {
        ownerUnconfirmed = false;
        note = null;
        try {
          final ticket = await _ownerIdentity.verifyForImport(
            // D178: 남은 대기 가져오기는 앱 백업 복원뿐이다(convert는 앞에서 거절).
            purpose: ImportPurpose.backupRestore,
            sourcePath: action.path,
            interaction: localOwnerInteraction(context),
            current: () => mounted,
            databaseScope: LocalDbService.ownerConfirmationScope,
          );
          if (ticket == null) ownerUnconfirmed = true;
          return ticket;
        } on LocalOwnerFailure catch (e) {
          ownerUnconfirmed = true;
          note = e.kind == LocalOwnerFailureKind.network
              ? '카카오에 연결하지 못했어요. 다음 로그인에서 다시 시도해 주세요.'
              : '카카오 계정을 확인하지 못했어요. 다음 로그인에서 다시 시도해 주세요.';
          return null;
        } catch (e) {
          verifyError = e;
          rethrow;
        }
      },
      onFailure: (action, error) async {
        if (identical(error, verifyError)) throw error;
        if (ownerUnconfirmed) {
          // 티켓이 없어 진입에서 거절됐다: 묻지 않고 대기를 남긴다.
          if (mounted) {
            showSrSnack(
              context,
              note ?? '카카오 로그인을 취소했어요. 다음 로그인에서 다시 시도해 주세요.',
              kind: SrSnackKind.error,
            );
          }
          return null;
        }
        return _askImportFailure(action, error);
      },
    );
  }

  Future<PendingDbImportFailureChoice?> _askImportFailure(
    PendingDbImportAction action,
    Object error,
  ) async {
    if (!mounted) return null;
    return showDialog<PendingDbImportFailureChoice>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('DB 가져오기 실패'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(error.toString().replaceFirst('Exception: ', '')),
                const SizedBox(height: 12),
                const Text('가져올 파일'),
                SelectableText(action.path),
                const SizedBox(height: 12),
                const Text(
                  '다시 시도하면 카카오 확인을 한 번 더 하고 같은 파일로 다시 가져와요. '
                  '버리면 이 파일을 가져오지 않고 계속해요. '
                  '필요 없어진 앱 사본은 정리하고, 직접 고른 원본은 남겨요.',
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () =>
                  Navigator.pop(ctx, PendingDbImportFailureChoice.discard),
              child: const Text('가져오지 않고 계속'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(ctx, PendingDbImportFailureChoice.retry),
              child: const Text('다시 시도'),
            ),
          ],
        ),
      ),
    );
  }

  /// 가져오기 결과 안내. 모드를 켠 뒤 이 화면이 사라져도 보이도록 미리 잡아 둔 [messenger] 로 띄운다.
  void _showImportOutcome(
    ScaffoldMessengerState messenger,
    PendingDbImportOutcome outcome,
  ) {
    if (!messenger.mounted) return;
    switch (outcome.status) {
      case PendingDbImportStatus.applied:
        final message = outcome.message;
        if (message == null) return;
        showSrSnackOn(
          messenger,
          message,
          kind: SrSnackKind.success,
          duration: const Duration(seconds: 4),
        );
      case PendingDbImportStatus.discarded:
        showSrSnackOn(
          messenger,
          '선택한 백업을 가져오지 않고 계속해요.',
          kind: SrSnackKind.warning,
          duration: const Duration(seconds: 8),
        );
      case PendingDbImportStatus.none:
      case PendingDbImportStatus.kept:
        return;
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !widget.accountRecovery,
      child: Scaffold(
        body: SafeArea(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            transitionBuilder: (child, anim) =>
                FadeTransition(opacity: anim, child: child),
            child: switch (_step) {
              _Step.selectMode => _buildModeSelect(),
              _Step.serverConfig => _buildServerConfig(),
              _Step.standaloneConfig => _buildStandaloneConfig(),
            },
          ),
        ),
      ),
    );
  }

  Widget _buildModeSelect() {
    return SingleChildScrollView(
      key: const ValueKey('selectMode'),
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 24),
          // 서버 웹 로그인 화면과 같은 로고(2026-09-24). 라이트/다크 두 벌을 테마로 고른다.
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 300),
              child: Image.asset(
                Theme.of(context).brightness == Brightness.dark
                    ? 'assets/branding/logo_lockup_dark.png'
                    : 'assets/branding/logo_lockup_light.png',
                semanticLabel: '나만의 안전신문고',
                fit: BoxFit.contain,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            '연결 방식을 선택해주세요',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 15, color: context.sr.textSecondary),
          ),
          const SizedBox(height: 40),
          _ModeCard(
            icon: Icons.dns_rounded,
            color: Theme.of(context).colorScheme.primary,
            title: '서버에 연결해 쓰기',
            description: '내 서버와 연결해요.\n자동 동기화, 통계, 파일 관리를 쓸 수 있어요.',
            onTap: () => _selectMode(AppMode.server),
          ),
          const SizedBox(height: 16),
          _ModeCard(
            icon: Icons.phone_android_rounded,
            color: context.tone(SrTone.success).foreground,
            title: '이 휴대폰에서 직접 쓰기',
            description:
                '안전신문고 계정으로 이 앱에서 직접 신고를 조회해요.\n서버 없이도 신고 현황을 볼 수 있어요.',
            onTap: () => _selectMode(AppMode.standalone),
          ),
          const SizedBox(height: 16),
          Center(
            child: TextButton(
              onPressed: _loading ? null : _enterDemo,
              style: TextButton.styleFrom(
                textStyle: const TextStyle(
                  decoration: TextDecoration.underline,
                ),
              ),
              child: const Text('Demo 보기'),
            ),
          ),
          if (_loading) const Center(child: CircularProgressIndicator()),
          if (_errorMessage != null)
            Text(_errorMessage!, textAlign: TextAlign.center),
          const SizedBox(height: 16),
        ],
      ),
    );
  }

  Widget _buildServerConfig() {
    final cs = Theme.of(context).colorScheme;
    return SingleChildScrollView(
      key: const ValueKey('serverConfig'),
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 8),
          Row(
            children: [
              IconButton(
                icon: Icon(Icons.arrow_back),
                tooltip: '모드 선택으로 돌아가기',
                onPressed: widget.accountRecovery
                    ? null
                    : () => _goToStep(_Step.selectMode),
              ),
              const SizedBox(width: 4),
              Text(
                '서버 연결 설정',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                  color: cs.primary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          Icon(
            Icons.dns_rounded,
            size: 52,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(height: 16),
          Text(
            '서버 URL과 API Key를 입력해주세요.',
            textAlign: TextAlign.center,
            style: TextStyle(color: context.sr.textSecondary),
          ),
          const SizedBox(height: 28),
          TextField(
            controller: _urlController,
            decoration: const InputDecoration(
              labelText: '서버 URL',
              hintText: 'https://',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.link),
            ),
            keyboardType: TextInputType.url,
            autocorrect: false,
            enabled: !_loading,
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _apiController,
            decoration: const InputDecoration(
              labelText: 'API Key',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.vpn_key),
            ),
            obscureText: true,
            autocorrect: false,
            enabled: !_loading,
          ),
          _buildError(),
          const SizedBox(height: 24),
          FilledButton.icon(
            icon: _loading
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Theme.of(context).colorScheme.onPrimary,
                    ),
                  )
                : Icon(Icons.wifi_find, size: 18),
            label: Text(_loading ? '연결 확인 중...' : '연결 확인 후 시작하기'),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(vertical: 16),
            ),
            onPressed: _loading ? null : _connectServer,
          ),
        ],
      ),
    );
  }

  Widget _buildInterruptedOwnerChange() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text('연결 계정 변경이 중단됐어요. 신고와 메모는 이 휴대폰에 남아 있어요.'),
      const SizedBox(height: 8),
      Text(_interruptedOfficialReady
          ? '변경을 마치려면 연결할 카카오 계정을 확인해 주세요.'
          : '이 휴대폰 자료에 쓰던 안전신문고 아이디로 로그인한 뒤 연결할 카카오 계정을 확인해 주세요.'),
      if (_interruptedError case final message?) ...[
        const SizedBox(height: 8),
        Text(message, style: TextStyle(color: Theme.of(context).colorScheme.error)),
      ],
      if (_interruptedOfficialReady) ...[
        const SizedBox(height: 12),
        FilledButton(
          key: const Key('resumeInterruptedOwnerChange'),
          onPressed: _loading ? null : _startInterruptedOwnerConfirmation,
          child: Text(_interruptedError == null ? '카카오 계정 확인' : '로그인 방법 선택'),
        ),
      ],
      const SizedBox(height: 20),
    ],
  );

  Widget _buildStandaloneConfig() {
    return SingleChildScrollView(
      key: const ValueKey('standaloneConfig'),
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 32),
          // 스타팅 화면과 같은 앱 아이콘·이름(2026-10-24 모바일 일원화 계획 2절).
          Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(SrRadius.xl),
              child: Image.asset(
                AppSplash.iconAsset,
                width: 72,
                height: 72,
                excludeFromSemantics: true,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: '나만의 ',
                      style: TextStyle(color: context.sr.textPrimary),
                    ),
                    TextSpan(
                      text: '안전신문고',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ],
                ),
                style: const TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '안전신문고 아이디와 비밀번호로 로그인하세요.\n내가 접수한 신고의 처리 결과를 모아 보여 줍니다.',
            textAlign: TextAlign.center,
            style: TextStyle(color: context.sr.textSecondary, height: 1.5),
          ),
          const SizedBox(height: 28),
          if (_interruptedOwnerChange != null)
            _buildInterruptedOwnerChange()
          else if (widget.accountRecovery)
            CommunityCandidateConfirmation(
              service: CommunityAuthService.instance,
            ),
          TextField(
            controller: _usernameController,
            decoration: const InputDecoration(
              labelText: '아이디',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.person_outline),
            ),
            autocorrect: false,
            textInputAction: TextInputAction.next,
            enabled: !_loading,
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _passwordController,
            decoration: InputDecoration(
              labelText: '비밀번호',
              border: const OutlineInputBorder(),
              prefixIcon: Icon(Icons.lock_outline),
              suffixIcon: IconButton(
                icon: Icon(
                  _obscurePw ? Icons.visibility_off : Icons.visibility,
                  size: 20,
                ),
                tooltip: _obscurePw ? '비밀번호 보기' : '비밀번호 숨기기',
                onPressed: () => setState(() => _obscurePw = !_obscurePw),
              ),
            ),
            obscureText: _obscurePw,
            autocorrect: false,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _loading ? null : _loginStandalone(),
            enabled: !_loading,
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _phoneController,
            decoration: const InputDecoration(
              labelText: '휴대폰번호',
              helperText: '별점 사유 조회에 사용됩니다. 숫자만 입력해도 됩니다.',
              helperMaxLines: 2,
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.phone_outlined),
            ),
            keyboardType: TextInputType.phone,
            autocorrect: false,
            enabled: !_loading,
          ),
          _buildError(),
          if (_verifyingOwner || _ownerError != null) _buildOwnerPanel(),
          const SizedBox(height: 24),
          FilledButton.icon(
            icon: _loading
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Theme.of(context).colorScheme.onPrimary,
                    ),
                  )
                : Icon(Icons.login, size: 18),
            label: Text(
              _importing ? 'DB 가져오는 중...' : (_loading ? '로그인 중...' : '로그인'),
            ),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(vertical: 16),
            ),
            onPressed: _loading ? null : _loginStandalone,
          ),
          // 앱 심사용 Demo(2026-10-24 사용자 결정): 로그인 없이 가상 신고로 둘러본다. 계정 복구 화면에서는 숨긴다.
          if (!widget.accountRecovery) ...[
            const SizedBox(height: 8),
            Center(
              child: TextButton(
                onPressed: _loading ? null : _enterDemo,
                style: TextButton.styleFrom(
                  textStyle: const TextStyle(
                    decoration: TextDecoration.underline,
                  ),
                ),
                child: const Text('Demo 보기'),
              ),
            ),
          ],
          const SizedBox(height: 20),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: context.sr.surfaceAlt,
              borderRadius: BorderRadius.circular(SrRadius.lg),
              border: Border.all(color: context.sr.border),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.info_outline,
                  size: 16,
                  color: context.sr.textSecondary,
                ),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '비밀번호는 암호화해서 안전신문고 서버로 보냅니다. 자동 로그인을 위해 휴대폰의 보안 저장소에도 암호화해 저장합니다.',
                    style: TextStyle(
                      fontSize: 12,
                      color: context.sr.textSecondary,
                      height: 1.5,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 직접 카카오 주인 확인 패널: 진행 중 안내 또는 멈춘 이유 + 다시 확인 버튼.
  /// 건너뛰기는 없다.
  Widget _buildOwnerPanel() {
    final error = _ownerError;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: context.sr.surfaceAlt,
          borderRadius: BorderRadius.circular(SrRadius.lg),
          border: Border.all(color: context.sr.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_verifyingOwner)
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  Icon(
                    Icons.info_outline,
                    size: 18,
                    color: context.sr.textSecondary,
                  ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _verifyingOwner ? '카카오 계정을 확인하고 있어요.' : error ?? '',
                    style: TextStyle(
                      fontSize: 13,
                      color: context.sr.textSecondary,
                      height: 1.5,
                    ),
                  ),
                ),
              ],
            ),
            if (_verifyingOwner) ...[
              const SizedBox(height: 8),
              Text(
                '앱을 다시 설치해 자료를 복원할 때, 내 자료가 맞는지 확인하려고 카카오 로그인을 사용해요. 이 단계에서는 신고를 서버에 보내지 않아요.',
                style: TextStyle(
                  fontSize: 12,
                  color: context.sr.textSecondary,
                  height: 1.5,
                ),
              ),
            ],
            if (!_verifyingOwner && error != null) ...[
              const SizedBox(height: 12),
              FilledButton(
                key: const Key('setupOwnerRetry'),
                onPressed: _loading ? null : _retryOwnerVerify,
                child: const Text('로그인 방법 선택'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildError() {
    if (_errorMessage == null) return const SizedBox.shrink();
    final box = Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: context.tone(SrTone.danger).background,
          borderRadius: BorderRadius.circular(SrRadius.lg),
          border: Border.all(color: context.tone(SrTone.danger).border),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.error_outline,
              color: Theme.of(context).colorScheme.error,
              size: 18,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _errorMessage!,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.error,
                  fontSize: 13,
                  height: 1.5,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (!widget.offerKakaoSwitch) return box;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        box,
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const Key('setupKakaoSwitchAccount'),
          icon: const Icon(Icons.switch_account, size: 18),
          label: const Text('다른 카카오 계정으로 로그인'),
          onPressed: () =>
              CommunityAuthService.instance.startLogin(switchAccount: true),
        ),
      ],
    );
  }
}

class _ModeCard extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String description;
  final VoidCallback onTap;

  const _ModeCard({
    required this.icon,
    required this.color,
    required this.title,
    required this.description,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(SrRadius.xl),
        child: Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            border: Border.all(color: color.withValues(alpha: 0.3)),
            borderRadius: BorderRadius.circular(SrRadius.xl),
            color: color.withValues(alpha: 0.04),
          ),
          child: Row(
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(SrRadius.lg),
                ),
                child: Icon(icon, color: color, size: 28),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: color,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      description,
                      style: TextStyle(
                        fontSize: 13,
                        color: context.sr.textSecondary,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, color: color.withValues(alpha: 0.5)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 공식 로그인 실패 → 설정 단계 보고 `reason`(`^[a-z0-9_]{1,40}$`, 앱이 이미 나누는 예외 종류).
String officialLoginFailureReason(Object error) {
  if (error is LoginRejectedException) return 'invalid_credentials';
  if (error is AuthTemporarilyUnavailableException) return 'network';
  if (error is TokenExpiredException) return 'invalid_credentials';
  return 'server_response_invalid';
}
