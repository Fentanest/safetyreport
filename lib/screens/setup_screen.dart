import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community/report/setup_progress_reporter.dart';
import '../providers/report_provider.dart';
import '../models/app_mode.dart';
import '../services/app_prefs_keys.dart';
import '../services/community_auth_service.dart';
import '../services/local_db_service.dart';
import '../services/local_owner/local_owner_identity.dart';
import '../services/db_failure.dart';
import '../widgets/app_splash.dart';
import '../widgets/community_candidate_confirmation.dart';
import '../widgets/official_account_reset_dialog.dart';
import '../services/pending_db_import_action.dart';
import '../services/pending_standalone_credentials.dart';
import '../services/server_connection_service.dart';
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
  });

  /// 첫 화면(로그인, [onModeSelected] 있음)에서는 입력한 Standalone 자격을 여기에 메모리로만 남긴다.
  /// 게이트·권한 뒤 [initialMode] 가 standalone 으로 다시 열릴 때 값이 있으면 같은 로그인 경로를 자동 실행한다.
  final PendingStandaloneCredentials? credentials;

  final String? initialNotice;
  final bool accountRecovery;

  /// official_account_taken: 다른 카카오 계정으로 다시 로그인하는 버튼을 보인다.
  final bool offerKakaoSwitch;
  final AppMode? initialMode;
  final ValueChanged<AppMode>? onModeSelected;

  /// 테스트에서 실제 안전신문고 로그인 대신 쓰는 함수. null 이면 [StandaloneAuthService.login].
  @visibleForTesting
  static Future<void> Function(String username, String password)?
  standaloneLoginOverride;

  /// 테스트에서 verifyForImport 민팅 대신 쓰는 함수. null 이면 티켓 없이
  /// (게이트에서 거절) 진행한다. TODO(Opus, 통합)에서 실제 민팅으로 대체되면 삭제한다.
  @visibleForTesting
  static Future<ImportOwnerTicket?> Function()? mintImportTicketOverride;

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  late _Step _step;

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
    final carried = widget.credentials;
    if (widget.onModeSelected == null &&
        widget.initialMode == AppMode.standalone &&
        carried != null &&
        !carried.isEmpty) {
      // 게이트·권한을 지난 뒤: 처음 입력한 값으로 로그인을 한 번만 자동 실행한다. 실패하면 값이 채워진 채 화면에 남는다.
      _usernameController.text = carried.username;
      _passwordController.text = carried.password;
      _phoneController.text = carried.phone;
      _loading = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        try {
          await _loginStandalone();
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

  /// 로그인 뒤 대기 DB 가져오기 중(버튼 문구용).
  bool _importing = false;
  String? _errorMessage;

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
    // PC 버전 DB 가져오기가 남아 있으면 Demo 로 들어가기 전에 묻는다 — Demo 는 대기 작업을 버리고 필요 없어진 앱 사본을 정리한다.
    if (await PendingDbImportAction.read() != null) {
      if (!mounted) return;
      final proceed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('서버 DB 가져오기 취소'),
          content: const Text(
            '받아 둔 서버 DB를 아직 가져오지 않았어요.\n'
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
    if (username.isEmpty || password.isEmpty || phoneNumber.isEmpty) {
      setState(() => _errorMessage = '아이디, 비밀번호, 휴대폰번호를 모두 입력해주세요.');
      return;
    }
    if (widget.onModeSelected != null) {
      // 입력값은 메모리에만 남겨 게이트 뒤 자동 로그인에 쓴다(디스크 저장 없음).
      widget.credentials?.set(
        username: username,
        password: password,
        phone: rawPhone,
      );
      widget.onModeSelected!(AppMode.standalone);
      return;
    }
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      final loginOverride = SetupScreen.standaloneLoginOverride;
      // 설정 단계 보고(4-2): 공식 로그인 시작·실패(사유 코드)·성공. 아이디·비밀번호는 넣지 않는다.
      unawaited(
        SetupProgressReporter.report(
          stage: 'official_login_started',
          mode: 'standalone',
        ),
      );
      try {
        if (loginOverride != null) {
          await loginOverride(username, password);
        } else {
          await StandaloneAuthService.login(username, password);
        }
      } catch (e) {
        unawaited(
          SetupProgressReporter.report(
            stage: 'official_login_failed',
            reason: officialLoginFailureReason(e),
            mode: 'standalone',
          ),
        );
        rethrow;
      }
      unawaited(
        SetupProgressReporter.report(
          stage: 'official_login_ok',
          mode: 'standalone',
        ),
      );
      if (!mounted) return;
      final provider = context.read<ReportProvider>();
      final messenger = ScaffoldMessenger.of(context);
      // 모드 전환 시 settings_screen 이 저장한 pending_db_import 를 Standalone 모드를 켜기 **전에** 적용한다
      // (Client → Standalone 의 '서버 DB 변환' 또는 '백업 파일 사용' 선택 결과, SQ-B03).
      // setStandaloneConfig 가 먼저면 루트가 곧바로 게이트 통과 흐름(drain·자동 동기화·초기화 판정)을 시작해
      // 빈 DB 에 먼저 쓰거나 가져오기를 "작업 중"으로 거절시킬 수 있다. 모드가 꺼진 동안에는 그런 작업이 없다.
      if (await PendingDbImportAction.read() != null) {
        await provider.prepareStandaloneAccount(
          username,
          confirmAccountReset: () => confirmOfficialAccountReset(context),
        );
      }
      final imported = await _applyPendingDbImport();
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
      // 모바일 일원화: 전환 안내에서 '나중에 하기'를 고른 옛 Client 사용자에게, Standalone 을 켜서 동기화·대기열
      // 처리가 시작되기 **전에** 한 번만 알린다(표시를 먼저 지워 다시 뜨지 않게).
      await _maybeShowPcRestoreHint(imported.status);
      if (!mounted) return;
      await provider.setStandaloneConfig(
        username,
        phoneNumber: phoneNumber,
        confirmAccountReset: () => confirmOfficialAccountReset(context),
      );
      _showImportOutcome(messenger, imported);
      if (imported.status == PendingDbImportStatus.applied) {
        unawaited(provider.refreshAll());
      }
      // 설정 저장 후 루트가 다음 화면을 선택한다.
      _finishSetup();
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

  Future<void> _maybeShowPcRestoreHint(
    PendingDbImportStatus importStatus,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(AppPrefsKeys.pcRestoreHintPending) != true) return;
    await prefs.remove(AppPrefsKeys.pcRestoreHintPending);
    // 이번 로그인에서 PC DB를 이미 탑재했으면 안내할 필요가 없다.
    if (importStatus == PendingDbImportStatus.applied || !mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('신고 자료 복원'),
        content: const Text(
          '백업해 둔 신고 자료를 되살릴 예정이면 동기화하기 전에 먼저 복원해 주세요.\n'
          '설정 > 데이터 관리 > DB 복원에서 백업 파일을 고르면 돼요.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('확인'),
          ),
        ],
      ),
    );
  }

  /// `pending_db_import` 키에 저장된 [PendingDbImportAction] 을 적용한다.
  /// 성공하거나 사용자가 버릴 때만 지운다. 실패하면 남긴 채 "다시 시도 / 버리기"를 묻는다(SQ-B03).
  Future<PendingDbImportOutcome> _applyPendingDbImport() async {
    if (mounted) setState(() => _importing = true);
    // TODO(Opus, 통합): 진입 직전에 verifyForImport로 티켓을 민팅해 넘긴다.
    // 지금은 명시적 null로 예전과 같이 거절된다(생략 불가 — required).
    // 시험만 mintImportTicketOverride로 민팅 자리를 대신한다(기본 null 유지).
    final ticket = await SetupScreen.mintImportTicketOverride?.call();
    return PendingDbImportAction.applyPending(
      ticket: ticket,
      onFailure: (action, error) async {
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
                      '다시 시도하면 같은 파일로 다시 가져와요. '
                      '버리면 빈 DB로 시작해요. '
                      '필요 없어진 앱 사본은 정리하고, 직접 고른 원본은 남겨요.',
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () =>
                      Navigator.pop(ctx, PendingDbImportFailureChoice.discard),
                  child: const Text('버리고 빈 DB로 시작'),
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
      },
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
          'DB 가져오기를 버리고 빈 DB로 시작해요. 파일: ${outcome.action?.path}',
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
          if (widget.accountRecovery)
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
