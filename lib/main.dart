import 'community/campaign/slice/auth_product_adapters.dart'
    show registerM1fAuthProduct;
import 'community/upload/upload_background.dart'
    show openCommunityStoreForBackground;

import 'package:safetyreport/community/manifest_result.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'services/app_prefs_keys.dart';
import 'services/work_log.dart';
import 'widgets/app_splash.dart';
import 'screens/client_retirement_screen.dart';
import 'widgets/client_notice_host.dart';
import 'services/bundled_sqlite.dart';
import 'services/cache_hygiene.dart';
import 'services/db_failure.dart';
import 'services/notification_background.dart';
import 'community/upload_hooks.dart';
import 'widgets/cloud_delay_banner.dart';
import 'services/client_compatibility.dart';
import 'services/server_contract.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io' show exit;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:workmanager/workmanager.dart';

import 'screens/dashboard_screen.dart';
import 'screens/report_list_screen.dart';
import 'screens/report_management_screen.dart';
import 'screens/statistics_screen.dart';
import 'screens/setup_screen.dart';
import 'services/local_owner/local_owner_identity.dart';
import 'screens/rebuild_prepare_failure_screen.dart';
import 'screens/official_account_start_screen.dart';
import 'screens/notifications_screen.dart';
import 'screens/permission_screen.dart';
import 'screens/community_rebuild_screen.dart';
import 'models/app_mode.dart';
import 'models/app_theme_mode.dart';
import 'models/duplicate_group.dart';
import 'models/report.dart';
import 'providers/report_provider.dart';
import 'providers/notification_history_provider.dart';
import 'services/background_login_check.dart';
import 'services/agency_registry.dart';
import 'services/community_auth_link_channel.dart';
import 'services/community_auth_service.dart';
import 'services/local_db_service.dart';
import 'services/pending_standalone_credentials.dart';
import 'services/db_optimize_state.dart';
import 'services/permission_service.dart';
import 'services/server_connection_service.dart';
import 'community/community_store.dart';
import 'community/sharing_restart_service.dart';
import 'community/community_assembly.dart';
import 'community/gate/community_gate.dart';
import 'community/sharing/sharing_assembly.dart';
import 'community/sharing/sharing_recovery.dart';
import 'community/gate/first_run_mode.dart';
import 'community/update_requirement.dart';
import 'services/app_version.dart';
import 'services/support_device_info.dart';
import 'services/support_links.dart';
import 'community/raw_backfill_runtime.dart';
import 'widgets/sr_snack_bar.dart';
import 'community/notify/user_action_notifier.dart';
import 'announcements/announcement_presenter.dart';
import 'screens/update_required_screen.dart';
import 'screens/community_upload_screen.dart';
import 'screens/settings_screen.dart';
import 'widgets/upload_pause_banner.dart';
import 'widgets/user_action_banner.dart';
import 'community/rebuild/community_rebuild.dart';
import 'community/rebuild/standalone_rebuild_runner.dart';
import 'services/pending_changes_store.dart';
import 'services/secure_storage_migration.dart';
import 'screens/secure_storage_recovery_screen.dart';
import 'services/review_prompt_service.dart';
import 'services/sync_engine.dart'
    show ChangeType, SyncEngine, SyncSharingStartupBlock;
import 'server_palette.dart';
import 'navigation/app_routes.dart';
import 'navigation/main_tabs.dart';
import 'navigation/native_call_router.dart';
import 'theme/app_theme.dart';
import 'theme/sr_colors.dart';
import 'widgets/status_badge.dart';
import 'widgets/duplicate_group_detail_sheet.dart';
import 'widgets/report_detail_sheet.dart';
import 'widgets/maintenance_status_bar.dart';
import 'widgets/community_account_card.dart';
import 'theme/sr_tokens.dart';
import 'services/app_exit.dart';
import 'widgets/app_exit_cleanup_overlay.dart';
import 'widgets/external_link.dart';
import 'community/diagnostics/runtime_diagnostics.dart';

@pragma('vm:entry-point')
Future<void> notificationBackgroundMain() => runNotificationBackground();

@pragma('vm:entry-point')
Future<void> communityBackgroundMain() => runFixedCommunityBackground();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 인증 보호 설치는 campaign scheduling flag와 별개다. load/초기화보다 먼저 등록한다.
  registerM1fAuthProduct(openStore: openCommunityStoreForBackground);
  final startSharing = await _mainWithoutWorkLog();
  if (startSharing != null) unawaited(startSharing());
}

Future<Future<void> Function()?> _mainWithoutWorkLog() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Kotlin → Dart 호출(알림 탭 이동·동기화 서비스 중지)은 화면과 무관하게 앱 루트에서 한 번 받는다(SQ-B05).
  // 이동 요청은 메인 화면이 붙을 때까지 보관하고, Kotlin 은 dartReady 를 받은 뒤 보류한 요청을 보낸다.
  unawaited(NativeCallRouter.instance.start());
  await ServerContract.loadProductVersion();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  // v11 은 v9 자료를 이관하지 못한다. 표시 확인과 읽기 검증을 다른 접근보다 먼저 한다.
  final storageReadiness = await SecureStorageMigration.checkReady();
  if (storageReadiness != SecureStorageReadiness.ready) {
    runApp(
      SecureStorageRecoveryApp(
        readiness: storageReadiness,
        onRecovered: main,
        // D256 escape: this app start is counted by the screen (failure shown there, never swallowed).
        countThisStart: true,
      ),
    );
    return null;
  }
  // D204: the sharing status check is reserved only after the Dart sharing judgment (WorkLog sharing scheduling),
  // never here for every phone.
  // 첫 프레임을 DB 열기(17→18 업그레이드 포함)보다 먼저 그린다(Sol 재검수 R2 #1).
  // DB 를 여는 동안 시작 화면(StartupLoadingScreen)이 그려지고, 업그레이드 단계 로그가
  // DbOptimizeState 변경마다 다시 그려진다. 백그라운드 등록은 onGatePassed 에서 1회 한다.
  runApp(const StartupLoadingApp());
  await BundledSqlite.initialize();
  // 앱 캐시에 남은 스테이징 사본·오래된 첨부를 정리한다(2026-10-17 제보 — 캐시 삭제 뒤 정상). 시작을 기다리게 하지 않는다.
  unawaited(CacheHygiene.runAtStartup());
  // 서로 독립인 준비를 함께 기다린다(SQ-P12). 카카오 세션은 공유 배선 뒤에 읽는다.
  final communityAuth = CommunityAuthService.instance;
  await Future.wait<void>([
    // Standalone 하루 1회 로그인 점검(BackgroundLoginCheck). 등록/해제는 ReportProvider 가 모드에 따라 한다.
    () async {
      try {
        await Workmanager().initialize(backgroundTaskDispatcher);
      } catch (_) {}
    }(),
    // 기관·지역 registry 스냅샷(통계·표시용 현행명). 실패해도 앱은 기존 normalize 로 동작한다.
    () async {
      try {
        await AgencyRegistry.ensureLoaded();
      } catch (_) {}
    }(),
  ]);
  final reportProvider = ReportProvider();
  // 저장된 데모 모드를 첫 게이트 검사·인증 링크 처리 전에 확정한다.
  await reportProvider.init();
  final gate = CommunityGate(
    auth: communityAuth,
    sharingStartup: SharingStartupPhase.preparing,
    datasetGeneration: () => reportProvider.accountConfigEpoch,
    checkAccountChangeComplete: () async {
      if (reportProvider.isConfigured) {
        await LocalDbService.requireAccountChangeComplete();
      }
    },
    officialAccountId: () async => reportProvider.standaloneUsername.isEmpty
        ? null
        : reportProvider.standaloneUsername,
    // 데모는 Standalone 화면이지만 writer 가 아니다(연결 등록·업로드 없음).
    // 설정 전(첫 실행)에는 화면에서 고른 모드를 쓴다 — 고르기 전에는 동의 단계로 가지 않는다(2-5).
    appMode: () => FirstRunMode.gateMode(
      demo: reportProvider.isStandaloneDemo,
      configured: reportProvider.isConfigured,
      savedMode: reportProvider.appMode,
    ),
  );
  SharingRestartService.instance.unlinkProbe =
      gate.checkKakaoUnlinkForSharingRestart;
  FirstRunMode.choice.addListener(gate.onAppModeChanged);
  await AppVersion.load();
  // 필수 버전 판정(6절)은 저장값으로 시작한다 — 재시작해도 잠금이 유지되고, 정상 status 에서만 풀린다.
  await UpdateRequirement.load();
  reportProvider.officialAccountNeedsReset = gate.officialAccountNeedsReset;
  reportProvider.readOfficialAccountNeedsReset = gate.readOfficialAccountNeedsReset;
  reportProvider.releaseOfficialAccount = gate.releaseOfficialAccount;
  // 초기화 크롤링이 필요하거나 진행 중이면 일반 동기화(수동·공유 대기열 처리)를 시작하지 않는다(PC 크롤 시작 409 와 같음).
  // 초기화 화면보다 먼저 도는 게이트 통과 직후 처리도 여기서 막힌다.
  SyncEngine.localAccessAllowed = () async =>
      reportProvider.isStandaloneDemo ||
      (!UpdateRequirement.isLocked && await gate.requireLocalAccess());
  SyncEngine.rebuildBlocks = () async {
    if (!rebuildAppliesOnDevice(reportProvider)) return false;
    final store = gate.readySharedStore;
    if (store == null) return true;
    try {
      return await standaloneRebuild(store, reportProvider).required();
    } on RebuildJudgmentPending {
      return true; // 판정을 끝내지 못했다 — 차단을 유지하고 다음에 다시 판정한다
    }
  };
  // 백그라운드 다시 불러오기가 끝나면(완료·중단·실패) 목록·요약을 다시 읽는다. 진행 중에는 기존 자료를 그대로 보인다
  // (다시 불러오기는 행을 지우지 않고 제자리 갱신한다 — rebuild.md).
  StandaloneRebuildRunner.instance.onRunFinished = () async {
    if (rebuildAppliesOnDevice(reportProvider)) {
      await reportProvider.refreshAll();
    }
  };
  // 서버 연결은 루트에서 PC 버전 3 이상을 확인한 뒤 시작한다.
  // 모드 전환(Client·데모 → Standalone 등) 뒤에는 그 기기 DB 의 주인을 다시 확인한다.
  reportProvider.addListener(() => gate.onAppModeChanged(
    reauthenticatedGeneration: reportProvider.reauthenticatedAccountEpoch,
    onPersonalReauthenticated: reportProvider.onPersonalGatePassed,
  ));
  // DB 교체(백업 복원·서버 DB 가져오기·되돌리기) 완료 뒤 Standalone 이면 최적화 재판단.
  LocalDbService.onDatabaseReplaced = reportProvider.reevaluateDbOptimize;
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: reportProvider),
        ChangeNotifierProvider.value(value: gate),
        ChangeNotifierProvider(
          create: (_) => NotificationHistoryProvider()..load(),
        ),
      ],
      child: const SafetyReportApp(),
    ),
  );
  unawaited(gate.refreshPersonal());
  return () => CommunityAssembly.startForeground(
    gate: gate,
    startSharingWork: () => startForegroundSharingWork(
      onAuthLink: (link) async {
        if (!reportProvider.isStandaloneDemo) {
          await communityAuth.handleCallbackLink(link);
        }
      },
      startSharingWork: reportProvider.startSharingWork,
    ),
  );
}

@visibleForTesting
Future<void> startForegroundSharingWork({
  required Future<void> Function(String) onAuthLink,
  required Future<void> Function() startSharingWork,
}) => WorkLog.track<void>(
  WorkCategory.bootstrap,
  WorkStage.bootstrap,
  () async {
    // Login callbacks and sharing diagnostics use the restored session.
    CommunityAuthLinkChannel.start(onAuthLink);
    unawaited(WorkLog.initialize());
    await startSharingWork();
  },
  personalProducer: true,
);

class SafetyReportApp extends StatefulWidget {
  const SafetyReportApp({
    super.key,
    this.serverVersionCheck,
    this.localOwnerIdentity,
  });

  /// 위젯 테스트에서는 네트워크 없이 버전 검사 결과를 주입한다.
  final Future<ServerConnectionResult> Function(String baseUrl, String apiKey)?
  serverVersionCheck;

  /// 앱이 여는 설정 화면들의 직접 카카오 주인 확인자. 비우면 제품 확인자
  /// ([DirectKakaoOwner.instance])를 쓴다. 시험은 여기로 가짜를 넣는다.
  final LocalOwnerIdentity? localOwnerIdentity;

  @override
  State<SafetyReportApp> createState() => _SafetyReportAppState();
}

class _SafetyReportAppState extends State<SafetyReportApp>
    with WidgetsBindingObserver {
  final _snackOwner = SrSnackOwner();
  late final CommunityGate _gate;

  /// 첫 Standalone 로그인 입력값(메모리 전용). 게이트·권한 뒤 자동 로그인에 한 번 쓰고 비운다.
  final PendingStandaloneCredentials _pendingCredentials =
      PendingStandaloneCredentials();
  Timer? _credentialsExpiry;
  bool _gateWasOpen = false;
  bool _gateWasBrowsable = false;
  SharingStartupPhase? _lastSharingStartup;
  SyncSharingStartupBlock? Function()? _readSharingStartupBlock;

  /// 첫 실행에서 고른 모드. 게이트도 같은 값을 읽는다([FirstRunMode], 2-5).
  AppMode? get _initialModeChoice => FirstRunMode.choice.value;
  set _initialModeChoice(AppMode? value) => FirstRunMode.choice.value = value;
  Future<ServerConnectionResult>? _serverVersionFuture;
  String? _checkedBaseUrl;
  String? _checkedApiKey;

  /// The PC passed the version check at least once for this address and key. Only then is a later
  /// unreachable PC "waiting" instead of a blocking screen (first launch still needs the PC).
  bool _serverEverOk = false;
  String? _okBaseUrl;
  String? _okApiKey;

  // 모바일 일원화(2026-10-24): Client 진입만 막고 코드는 이번에 지우지 않는다(사용자 결정). 지금은 부르지 않는다.
  // ignore: unused_element
  Future<ServerConnectionResult> _checkServer(ReportProvider provider) {
    if (_serverVersionFuture != null &&
        _checkedBaseUrl == provider.baseUrl &&
        _checkedApiKey == provider.apiKey) {
      return _serverVersionFuture!;
    }
    _checkedBaseUrl = provider.baseUrl;
    _checkedApiKey = provider.apiKey;
    final url = provider.baseUrl;
    final key = provider.apiKey;
    return _serverVersionFuture = () async {
      ServerConnectionResult result;
      try {
        result =
            await (widget.serverVersionCheck?.call(url, key) ??
                ServerConnectionService.checkVersion(
                  baseUrl: url,
                  apiKey: key,
                ));
      } catch (_) {
        result = ServerConnectionResult.networkError(
          normalizedUrl: url,
          message: '앱 정보를 확인하지 못했어요. 다시 확인해 주세요.',
        );
      }
      if (result.isOk) {
        _serverEverOk = true;
        _okBaseUrl = url;
        _okApiKey = key;
      }
      if (!result.isOk &&
          provider.appMode == AppMode.server &&
          provider.baseUrl == url &&
          provider.apiKey == key) {
        await PermissionService.stopWsService();
        if (_gate.canEnter) _returnToRoot();
      }
      return result;
    }();
  }

  void _retryServerVersion() {
    ClientCompatibility.invalidate();
    setState(() => _serverVersionFuture = null);
  }

  void _returnToRoot() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final navigator = communityAuthNavigatorKey.currentState;
      if (navigator?.canPop() == true) {
        navigator!.popUntil((route) => route.isFirst);
      }
    });
  }

  /// An unreachable PC after the app already worked with it never locks (mobile-review 4).
  bool _keepsWorking(ReportProvider provider, ServerConnectionResult result) =>
      _serverEverOk &&
      result.isTransient &&
      _okBaseUrl == provider.baseUrl &&
      _okApiKey == provider.apiKey;

  void _onCompatibilityFailure() {
    // 화면이 닫힌 뒤 온 알림이면 context 를 쓰지 않는다(SQ-B09).
    if (!mounted) return;
    final failure = ClientCompatibility.failure.value;
    final provider = context.read<ReportProvider>();
    if (failure == null ||
        provider.appMode != AppMode.server ||
        failure.normalizedUrl !=
            ServerContract.normalizeBaseUrl(provider.baseUrl)) {
      return;
    }
    if (_keepsWorking(provider, failure)) {
      // The PC is only unreachable: no lock, no screen swap. Show the waiting note instead.
      _gate.markClientServerUnreachable();
      return;
    }
    provider.onGateBlocked();
    unawaited(PermissionService.stopWsService());
    _returnToRoot();
    setState(() {
      _serverVersionFuture = Future.value(failure);
    });
  }

  void _onGateChanged() {
    final canEnter = _gate.canEnter;
    final provider = context.read<ReportProvider>();
    final wasOpen = _gateWasOpen;
    final wasBrowsable = _gateWasBrowsable;
    final shared = _gate.sharingStartup;
    final startupBecameReady =
        shared == SharingStartupPhase.ready && _lastSharingStartup != shared;
    _lastSharingStartup = shared;
    _gateWasOpen = canEnter;
    _gateWasBrowsable = _gate.canBrowse;
    if (wasOpen &&
        !canEnter &&
        !_gate.canBrowse &&
        !provider.isStandaloneDemo) {
      provider.onGateBlocked();
    }
    if (shared != null) {
      if (provider.appMode == AppMode.standalone &&
          _gate.canBrowse &&
          _gate.personalChecked &&
          _gate.personalAllowed) {
        unawaited(provider.onPersonalGatePassed());
        if (startupBecameReady) unawaited(provider.onSharingStartupReady());
      }
    } else if (!wasBrowsable &&
        _gate.canBrowse &&
        !canEnter &&
        provider.appMode == AppMode.standalone) {
      final reauthenticated =
          provider.reauthenticatedAccountEpoch == provider.accountConfigEpoch;
      unawaited(
        reauthenticated ? provider.onPersonalGatePassed() : provider.onGatePassed(),
      ); // local services; uploader still requires canEnter
    }
    if (!wasOpen &&
        canEnter &&
        provider.appMode == AppMode.standalone &&
        !provider.isStandaloneDemo) {
      unawaited(
        CommunityUploadHooks.registerBackgroundJobsNow().then(
          (_) => CommunityUploadHooks.catchUpNow('cloud-recovered'),
        ),
      );
    }
    if (wasBrowsable && !_gate.canBrowse) _pendingCredentials.clear();
    if (wasBrowsable && !_gate.canBrowse && !provider.isStandaloneDemo) {
      provider.onGateBlocked();
      _returnToRoot();
    }
  }

  @override
  void initState() {
    super.initState();
    _gate = context.read<CommunityGate>();
    // 새 앱 루트는 아직 모드를 고르지 않은 상태로 시작한다(예전의 State 필드 초기값과 같다).
    FirstRunMode.choice.value = null;
    _gateWasOpen = _gate.canEnter;
    _gateWasBrowsable = _gate.canBrowse;
    _lastSharingStartup = _gate.sharingStartup;
    if (_lastSharingStartup != null) {
      final provider = context.read<ReportProvider>();
      SyncSharingStartupBlock? readBlock() {
        if (!rebuildAppliesOnDevice(provider) || _gate.readySharedStore != null) {
          return null;
        }
        return switch (_gate.sharingStartup) {
          SharingStartupPhase.unavailable || SharingStartupPhase.ready =>
            _gate.retrySharingStartup == null
                ? SyncSharingStartupBlock.unavailable
                : SyncSharingStartupBlock.retryOnResume,
          _ => SyncSharingStartupBlock.waiting,
        };
      }

      _readSharingStartupBlock = readBlock;
      SyncEngine.readSharingStartupBlock = readBlock;
    }
    _gate.addListener(_onGateChanged);
    WidgetsBinding.instance.addObserver(this);
    ClientCompatibility.failure.addListener(_onCompatibilityFailure);
    _gate.startPolling();
    UpdateRequirement.current.addListener(_onUpdateRequirementChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_gate.sharingStartup != null) _onGateChanged();
      unawaited(_gate.refreshNow());
    });
  }

  /// 필수 버전 잠금(6절)이 걸리면 위에 쌓인 화면을 닫고 진행 중 동기화를 멈춘다(로컬 자료는 지우지 않는다).
  void _onUpdateRequirementChanged() {
    if (!mounted) return;
    if (UpdateRequirement.isLocked) {
      SyncEngine.stop();
      _returnToRoot();
    }
    setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 자격은 메모리에만 있다. 오래 백그라운드에 있거나 종료되면 비운다(이후엔 로그인 화면을 한 번 보게 된다).
    _credentialsExpiry?.cancel();
    _credentialsExpiry = null;
    if (state == AppLifecycleState.detached) {
      _pendingCredentials.clear();
    } else if (state == AppLifecycleState.paused &&
        !_pendingCredentials.isEmpty) {
      _credentialsExpiry = Timer(
        const Duration(minutes: 5),
        _pendingCredentials.clear,
      );
    }
  }

  @override
  void dispose() {
    _snackOwner.dispose();
    _credentialsExpiry?.cancel();
    _pendingCredentials.clear();
    WidgetsBinding.instance.removeObserver(this);
    _gate.removeListener(_onGateChanged);
    if (identical(SyncEngine.readSharingStartupBlock, _readSharingStartupBlock)) {
      SyncEngine.readSharingStartupBlock = null;
    }
    UpdateRequirement.current.removeListener(_onUpdateRequirementChanged);
    ClientCompatibility.failure.removeListener(_onCompatibilityFailure);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 루트는 테마 설정만 보고 MaterialApp 을 다시 만든다(SQ-P01). 테마는 캐시된 같은 객체라 보간이 돌지 않는다.
    // 첫 화면 판정은 아래 Builder 가 쓰는 값이 바뀔 때만 다시 한다(목록·통계 갱신 알림은 무시).
    final themeMode = context.select<ReportProvider, ThemeMode>(
      (p) => p.themeMode.themeMode,
    );
    // 두 모드 공통 테마(D-03). 모드는 ModeBadge 로 따로 표시한다.
    return MaterialApp(
      title: '나만의 안전신문고',
      debugShowCheckedModeBanner: false,
      // 커뮤니티 로그인 복귀 뒤 계정 확인 창·안내를 어느 화면에서든 띄우기 위한 루트 키.
      navigatorKey: communityAuthNavigatorKey,
      scaffoldMessengerKey: communityAuthMessengerKey,
      builder: (context, child) {
        final (legacyStartup, noticeStore) = context.select<
          CommunityGate,
          (bool, CommunityStore?)
        >(
          (gate) => gate.sharingStartup == null
              ? (true, null)
              : (false, gate.readySharedStore),
        );
        return SrSnackHost(
          owner: _snackOwner,
          // Keep the app's notice binding while the exit overlay opens or closes.
          child: AppExitCleanupOverlay(
            child: context.select<ReportProvider, bool>((p) => p.isStandaloneDemo)
                ? (child ?? const SizedBox.shrink())
                : ClientNoticeHost(
                    store: noticeStore,
                    openStoreWhenMissing: legacyStartup,
                    suppressNotice: UpdateRequirement.isLocked,
                    child: CommunityAuthPrompt(
                      child: child ?? const SizedBox.shrink(),
                    ),
                  ),
          ),
        );
      },
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      themeMode: themeMode,
      home: Builder(
        builder: (context) {
          context.select<ReportProvider, Object>(
            (p) => (
              p.isInitialized,
              p.appMode,
              p.isConfigured,
              p.isStandaloneDemo,
              p.accountConfigEpoch,
              p.baseUrl,
              p.apiKey,
            ),
          );
          context.select<CommunityGate, Object>(
            (g) => (g.isChecked, g.canEnter, g.state.state, g.personalChecked,
                g.personalAllowed, g.personalStatus, g.sharingStartup),
          );
          final provider = context.read<ReportProvider>();
          final gate = context.read<CommunityGate>();
          // 모바일 일원화(2026-10-24): Client(PC 서버) 연결 확인을 하지 않는다. 남은 Client 설정은 _buildHome 이
          // 전환 안내 화면으로 보낸다.
          return _buildHome(provider, gate, null);
        },
      ),
    );
  }

  Widget _buildHome(
    ReportProvider provider,
    CommunityGate gate,
    ServerConnectionResult? serverVersion,
  ) {
    // 최초 설정(모바일 일원화): 로그인 입력 → 카카오 동의 → 공통 권한 → 같은 입력으로 로그인.
    // 데모는 합성 자료만 쓰므로 인증·권한·서비스를 시작하지 않는다.
    if (!provider.isInitialized) {
      return const StartupLoadingScreen();
    }
    // 필수 버전 잠금(6절): 전체 화면 잠금. 데모는 서버를 묻지 않으므로 잠그지 않는다.
    final requirement = UpdateRequirement.current.value;
    if (requirement.locked && !provider.isStandaloneDemo) {
      return UpdateRequiredScreen(requirement: requirement);
    }
    if (provider.isConfigured && _initialModeChoice != null) {
      // 빌드 중에 게이트 알림이 나가지 않게 다음 프레임에 비운다(게이트 모드는 이미 저장된 모드를 읽는다).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.read<ReportProvider>().isConfigured) {
          _initialModeChoice = null;
        }
      });
    }
    // 로그인 화면으로 돌아갔거나 설정이 끝났으면 메모리 자격을 남기지 않는다.
    if (provider.isConfigured || _initialModeChoice != AppMode.standalone) {
      _pendingCredentials.clear();
    }
    if (provider.isStandaloneDemo) return const MainNavigationScreen();
    // 모바일 일원화: 업데이트 뒤 처음 실행한 기존 Client 사용자 → Standalone 전환 안내.
    if (provider.isConfigured && provider.appMode == AppMode.server) {
      return const ClientRetirementScreen();
    }
    if (!provider.isConfigured && _initialModeChoice == null) {
      return SetupScreen(
        credentials: _pendingCredentials,
        onModeSelected: (mode) => setState(() => _initialModeChoice = mode),
        localOwnerIdentity: widget.localOwnerIdentity,
      );
    }
    if (!provider.isConfigured &&
        _initialModeChoice == AppMode.standalone &&
        gate.sharingStartup == SharingStartupPhase.unavailable) {
      return _SetupUnavailable(
        retry: gate.retrySharingStartup,
        back: () => setState(() => _initialModeChoice = null),
      );
    }
    if (provider.isConfigured && provider.appMode == AppMode.standalone &&
        gate.sharingStartup != null &&
        (gate.sharingStartup != SharingStartupPhase.ready || !gate.isChecked)) {
      if (!gate.personalChecked) return const StartupLoadingScreen(accountCheck: true);
      if (!gate.personalAllowed) return _personalRecovery(gate);
      return UnsharedRebuildFlow(
        key: ValueKey(provider.accountConfigEpoch),
        deferRebuild: gate.readySharedStore == null,
        localOwnerIdentity: widget.localOwnerIdentity,
      );
    }
    if (!gate.isChecked) {
      return const StartupLoadingScreen(accountCheck: true);
    }
    if (!gate.canEnter && gate.canBrowse && provider.isConfigured) {
      // 공유하지 않고 쓴다: 다시 불러오기는 개인 기능이라 공유와 무관하게
      // 안내·실행 경로를 거친다. 공유 쪽 동작은 여기서 시작하지 않는다.
      return UnsharedRebuildFlow(
        key: ValueKey(provider.accountConfigEpoch),
        localOwnerIdentity: widget.localOwnerIdentity,
      );
    }
    if (!gate.canEnter &&
        const {
          'official_account_mismatch',
          'official_account_taken',
          'official_account_change_required',
        }.contains(gate.state.state)) {
      return SetupScreen(
        key: const ValueKey('official-account-recovery'),
        initialMode: AppMode.standalone,
        accountRecovery: true,
        offerKakaoSwitch: gate.state.state == 'official_account_taken',
        initialNotice: gate.notice ?? LocalDbService.officialResetMessage,
        localOwnerIdentity: widget.localOwnerIdentity,
      );
    }
    if (!gate.canBrowse && provider.isConfigured) {
      // 개인 접근이 막혔다(공식 계정·주인·DB 범위). 공유 동의 화면으로 가두지 않고
      // 공식 로그인·주인 확인부터 다시 한다. 서버 동의·세션 문제는 공유만 제한한다.
      return _personalRecovery(gate);
    }
    if (!provider.isConfigured) {
      return _SetupFlow(
        initialMode: _initialModeChoice,
        credentials: _pendingCredentials,
        localOwnerIdentity: widget.localOwnerIdentity,
      );
    }
    if (provider.appMode == AppMode.server) {
      if (serverVersion == null) {
        return const Scaffold(body: Center(child: CircularProgressIndicator()));
      }
      if (!serverVersion.isOk && !_keepsWorking(provider, serverVersion)) {
        return _ServerVersionBlockedScreen(
          message: serverVersion.message ?? '앱 정보를 확인하지 못했어요.',
          onRetry: _retryServerVersion,
        );
      }
    }
    if (provider.appMode == AppMode.standalone) {
      return OfficialAccountStartScreen(
        key: ValueKey(provider.accountConfigEpoch),
        child: _PostGateFlow(localOwnerIdentity: widget.localOwnerIdentity),
      );
    }
    return _PostGateFlow(localOwnerIdentity: widget.localOwnerIdentity);
  }

  Widget _personalRecovery(CommunityGate gate) => SetupScreen(
    key: const ValueKey('personal-access-recovery'),
    initialMode: AppMode.standalone,
    accountRecovery: true,
    initialNotice: gate.personalMessage.isNotEmpty ? gate.personalMessage : null,
    localOwnerIdentity: widget.localOwnerIdentity,
  );
}

class _ServerVersionBlockedScreen extends StatelessWidget {
  const _ServerVersionBlockedScreen({
    required this.message,
    required this.onRetry,
  });

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('서버 연결 확인')),
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Icon(
                  Icons.update_rounded,
                  size: 48,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(height: 16),
                Text(message, textAlign: TextAlign.center),
                const SizedBox(height: 24),
                FilledButton(onPressed: onRetry, child: const Text('다시 확인')),
                TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const SetupScreen()),
                  ),
                  child: const Text('서버 주소 또는 API 키 변경'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// DB를 열기 전 첫 프레임을 그리는 시작 앱(main 2단계 runApp의 1단계).
/// `ReportProvider.init` 의 실제 DB 열기(17→18 변환이 일어나는 지점)가 끝날 때까지
/// [StartupLoadingScreen] 을 보인다. 변환 단계 로그는 `DbOptimizeState.revision`
/// 변경마다 다시 그려진다.
class StartupLoadingApp extends StatelessWidget {
  const StartupLoadingApp({super.key});

  @override
  Widget build(BuildContext context) {
    // 스타팅 화면도 앱 테마로 그린다(테마 없으면 Flutter 기본 보라색). 저장된 테마 선택은 아직 읽기 전이라 기기 설정을 따른다.
    return MaterialApp(
      title: '나만의 안전신문고',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      home: const StartupLoadingScreen(),
    );
  }
}

/// 실제 main 시작 경로와 같은 순서(runApp → DB 열기)를 시험하는 부트스트랩.
/// [openDb] 가 끝날 때까지 시작 화면을 보이고, 끝나면 [child] 로 바꾼다. DB 열기
/// 중간에 남는 업그레이드 단계 로그가 그대로 화면에 streaming 되는지 확인한다.
class StartupBootstrap extends StatefulWidget {
  const StartupBootstrap({
    super.key,
    required this.openDb,
    required this.child,
  });

  /// 실제 DB 열기(가짜 오프너를 주입). 끝나면 시작 화면을 걷는다.
  final Future<void> Function() openDb;
  final Widget child;

  @override
  State<StartupBootstrap> createState() => _StartupBootstrapState();
}

class _StartupBootstrapState extends State<StartupBootstrap> {
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    widget.openDb().then((_) {
      if (mounted) setState(() => _ready = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_ready) return widget.child;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      home: const StartupLoadingScreen(),
    );
  }
}

/// 앱 시작 로딩 화면. DB 업그레이드(17→18 등) 중에는 하단에 "DB 최적화 중입니다…"와
/// 단계 로그(백업·표 생성·버전)를 보여 앱이 멈춘 것처럼 보이지 않게 한다(명세 3-4).
/// 실제 DB 열기(`ReportProvider.init` 의 warmup = 17→18 변환이 실제로 일어나는 지점)와
/// 연결돼 있고, 상태 변경(`DbOptimizeState.revision`) 때마다 다시 그린다.
///
/// [accountCheck] 는 DB 를 연 뒤 첫 계정 확인(커뮤니티 게이트)을 기다리는 동안이다. 확인 요청은 모두 제한
/// 시간이 있어 스스로 끝나지만, 30초가 넘으면 무엇을 기다리는지 쉬운 말로 알린다(DB 탓으로 보이지 않게 따로 둔다).
class StartupLoadingScreen extends StatefulWidget {
  const StartupLoadingScreen({super.key, this.accountCheck = false});

  final bool accountCheck;

  @override
  State<StartupLoadingScreen> createState() => _StartupLoadingScreenState();
}

class _StartupLoadingScreenState extends State<StartupLoadingScreen> {
  Timer? _noticeTimer;
  bool _delayed = false;
  Timer? _checkTimer;
  bool _checkDelayed = false;

  @override
  void initState() {
    super.initState();
    ReportProvider.startupDatabasePending.addListener(_watchOpen);
    _watchOpen();
    _watchCheck();
  }

  @override
  void didUpdateWidget(StartupLoadingScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 같은 자리에서 DB 대기 → 계정 확인 대기로 바뀌면 State 를 그대로 쓴다. 바로 다음에 다시 그린다.
    if (oldWidget.accountCheck != widget.accountCheck) _watchCheck();
  }

  void _watchCheck() {
    if (!widget.accountCheck) {
      _checkTimer?.cancel();
      _checkTimer = null;
      _checkDelayed = false;
      return;
    }
    _checkTimer ??= Timer(const Duration(seconds: 30), () {
      RuntimeDiagnostics.startupCheckDelayed('account_check');
      if (mounted) setState(() => _checkDelayed = true);
    });
  }

  void _watchOpen() {
    if (!ReportProvider.startupDatabasePending.value) {
      _noticeTimer?.cancel();
      _noticeTimer = null;
      if (_delayed) setState(() => _delayed = false);
      return;
    }
    _noticeTimer ??= Timer(const Duration(seconds: 30), () {
      // 원인을 바로 특정할 수 있게 남긴다(개인정보 없음). 안내는 기다림만 — 앱을 껐다 켜라고 하지 않는다.
      RuntimeDiagnostics.startupDelayed(
        upgrading: LocalDbService.upgradeRunning,
        backgroundWork: LocalDbService.hasBackgroundWork,
      );
      if (mounted) setState(() => _delayed = true);
    });
  }

  @override
  void dispose() {
    ReportProvider.startupDatabasePending.removeListener(_watchOpen);
    _noticeTimer?.cancel();
    _checkTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: DbOptimizeState.revision,
      builder: (context, _, _) {
        final upgrading = LocalDbService.upgradeRunning;
        final logs = LocalDbService.upgradeLog;
        final optimize = DbOptimizeState.jobForStatus();
        final showOptimize =
            upgrading ||
            logs.isNotEmpty ||
            (optimize != null &&
                (optimize['state'] == 'running' ||
                    optimize['state'] == 'paused'));
        // 스타팅 화면(A안). DB 최적화 중이면 상태 문구 자리에 단계 기록을 보인다.
        final checkDelayed = _checkDelayed && !_delayed && !showOptimize;
        return AppSplash(
          status: _delayed
              ? 'DB 준비가 늦어지고 있어요…'
              : showOptimize
              ? 'DB 최적화 중입니다…'
              : checkDelayed
              ? '계정 확인이 늦어지고 있어요…'
              : null,
          details: [
            if (showOptimize) ...logs.take(3),
            if (_delayed) '시간이 걸리고 있어요. 기존 신고 내용은 그대로예요. 준비가 끝나면 자동으로 넘어가요.',
            if (checkDelayed)
              '인터넷 연결을 확인해 주세요. 확인이 끝나면 자동으로 넘어가요. 저장된 신고 내용은 그대로예요.',
          ],
        );
      },
    );
  }
}

class _SetupUnavailable extends StatelessWidget {
  const _SetupUnavailable({required this.retry, required this.back});

  final Future<void> Function()? retry;
  final VoidCallback back;

  Future<void> _openBugReport(BuildContext context) async {
    final package = await PackageInfo.fromPlatform()
        .then<PackageInfo?>((info) => info)
        .onError((_, _) => null);
    final device = await SupportDeviceInfo.read().onError(
      (_, _) => SupportDeviceInfo(platform: SupportDeviceInfo.platformLabel()),
    );
    if (!context.mounted) return;
    await openExternalOrCopy(
      context,
      SupportLinks.bugReport(
        appVersion: package?.version ?? AppVersion.value ?? '',
        buildNumber: package?.buildNumber ?? '',
        modeLabel: 'Standalone 모드',
        platformLabel: device.platform,
        osLabel: device.osLabel,
        deviceModel: device.model,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('앱 설정')),
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '이 휴대폰에서 지도 공유 준비를 마치지 못해 앱 설정을 저장하지 못했어요.',
                style: Theme.of(context).textTheme.titleLarge,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                retry == null
                    ? '아래 문의하기를 눌러 이 화면이 나왔다고 알려 주세요.'
                    : '다시 확인을 눌러 주세요. 같은 화면이 나오면 문의해 주세요.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              if (retry case final retry?)
                FilledButton(
                  onPressed: retry,
                  child: const Text('다시 확인'),
                ),
              TextButton(
                onPressed: () => _openBugReport(context),
                child: const Text('문의하기'),
              ),
              TextButton(onPressed: back, child: const Text('로그인 화면으로')),
            ],
          ),
        ),
      ),
    ),
  );
}

/// 게이트 통과 뒤 신규 설치 흐름: 모드 무관 권한(common) → 기존 SetupScreen.
class _SetupFlow extends StatefulWidget {
  const _SetupFlow({
    this.initialMode,
    this.credentials,
    this.localOwnerIdentity,
  });

  final AppMode? initialMode;
  final PendingStandaloneCredentials? credentials;
  final LocalOwnerIdentity? localOwnerIdentity;

  @override
  State<_SetupFlow> createState() => _SetupFlowState();
}

class _SetupFlowState extends State<_SetupFlow> {
  bool _commonDone = false;

  @override
  Widget build(BuildContext context) {
    if (!_commonDone) {
      return PermissionScreen(
        phase: PermissionPhase.common,
        isSetup: true,
        onDone: () => setState(() => _commonDone = true),
      );
    }
    return SetupScreen(
      initialMode: widget.initialMode,
      credentials: widget.credentials,
      localOwnerIdentity: widget.localOwnerIdentity,
    );
  }
}

/// 공유하지 않고 쓰는 사용자의 홈 진입: 다시 불러오기(개인 기능) 안내·실행을
/// 공유 여부와 무관하게 거친 뒤 메인으로 간다. 공유 시작·재개·복구 등 공유 쪽
/// 동작은 여기서 하지 않는다(공유 판정 뒤에만 도는 것은 _PostGateFlow에 둔다).
class UnsharedRebuildFlow extends StatefulWidget {
  const UnsharedRebuildFlow({
    super.key,
    this.prepare,
    this.runner,
    this.localOwnerIdentity,
    this.deferRebuild = false,
  });

  /// 시험용 판정 주입. 없으면 커뮤니티 저장소로 초기화가 필요한지 판정한다.
  final Future<CommunityRebuild?> Function()? prepare;

  /// 시험용 실행기. 없으면 앱 전역 [StandaloneRebuildRunner.instance].
  final StandaloneRebuildRunner? runner;

  final LocalOwnerIdentity? localOwnerIdentity;
  final bool deferRebuild;

  @override
  State<UnsharedRebuildFlow> createState() => _UnsharedRebuildFlowState();
}

class _UnsharedRebuildFlowState extends State<UnsharedRebuildFlow> {
  @override
  Widget build(BuildContext context) => StandaloneRebuildGate(
    prepare: widget.prepare,
    runner: widget.runner,
    localOwnerIdentity: widget.localOwnerIdentity,
    deferRebuild: widget.deferRebuild,
    home: const MainNavigationScreen(),
  );
}

/// 설정 완료 사용자 흐름: Client 서비스 시작 → 초기화(필요 시) → 메인.
class _PostGateFlow extends StatefulWidget {
  const _PostGateFlow({this.localOwnerIdentity});

  final LocalOwnerIdentity? localOwnerIdentity;

  @override
  State<_PostGateFlow> createState() => _PostGateFlowState();
}

class _PostGateFlowState extends State<_PostGateFlow> {
  bool _modeDone = false;
  bool _rebuildDone = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && context.read<CommunityGate>().canEnter) {
        unawaited(_startVerifiedServices());
      }
    });
  }

  Future<void> _startVerifiedServices() async {
    final gate = context.read<CommunityGate>();
    await gate.persistForBackground();
    // 개인 접근이면 시작한다(공유 시작은 onGatePassed 안에서 따로 판단).
    if (mounted && gate.canBrowse) {
      final provider = context.read<ReportProvider>();
      await provider.onGatePassed();
      // 확인 뒤 죽은 공유 시작을 이어서 한다(멱등). 개인 시작과 무관하게 돈다.
      unawaited(
        SharingRecovery.retryIfConfirmed(
          gate: gate,
          officialUsername: provider.standaloneUsername,
        ),
      );
      // D200 이행: 유효 동의자의 전체 확인 1회(조용한 이행은 끝난 사용자만).
      unawaited(
        SharingRecovery.migrateSilentlyIfNeeded(
          gate: gate,
          officialUsername: provider.standaloneUsername,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_modeDone) {
      return _ModeSupplement(onDone: () => setState(() => _modeDone = true));
    }
    final provider = context.read<ReportProvider>();
    if (provider.appMode == AppMode.standalone) {
      return StandaloneRebuildGate(
        key: ValueKey(provider.accountConfigEpoch),
        localOwnerIdentity: widget.localOwnerIdentity,
        home: const MainNavigationScreen(),
      );
    }
    if (!_rebuildDone) {
      return ClientRebuildPreCheck(
        serverBaseUrl: provider.baseUrl,
        serverApiKey: provider.apiKey,
        onDone: () async {
          setState(() => _rebuildDone = true);
        },
      );
    }
    return const MainNavigationScreen();
  }
}

/// Client 모드에서 초기화 화면([CommunityRebuildScreen])을 띄우기 전에 서버 상태를 조용히 먼저 확인한다.
/// 이미 초기화를 끝낸 서버는(required == false) 화면이 번쩍이지 않고 바로 메인으로 넘어간다.
/// 그 밖(초기화 필요·권한 없음·온보딩 필요·네트워크 오류)은 기존 [CommunityRebuildScreen] 이 그대로 처리한다 —
/// 재확인·권한·오류 UI 를 다시 만들지 않는다. 서버가 여전히 판정의 주인이다.
class ClientRebuildPreCheck extends StatefulWidget {
  const ClientRebuildPreCheck({
    super.key,
    required this.serverBaseUrl,
    required this.serverApiKey,
    required this.onDone,
    this.auth,
    this.serverClient,
  });

  final String serverBaseUrl;
  final String serverApiKey;
  final Future<void> Function() onDone;

  /// 시험 주입용(네트워크 없이 성공·실패·권한 분기를 확인). 없으면 [CommunityRebuildScreen] 과 같은 기본값을 쓴다.
  final CommunityAuthService? auth;
  final CommunityServerRebuildClient? serverClient;

  @override
  State<ClientRebuildPreCheck> createState() => _ClientRebuildPreCheckState();
}

class _ClientRebuildPreCheckState extends State<ClientRebuildPreCheck> {
  bool _fallback = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_check()));
  }

  Future<void> _check() async {
    try {
      final auth = widget.auth ?? CommunityAuthService.instance;
      final token = await auth.getAccessToken();
      final client =
          widget.serverClient ?? const CommunityServerRebuildClient();
      final res = await client.fetch(
        widget.serverBaseUrl,
        widget.serverApiKey,
        token,
      );
      if (!mounted) return;
      if (res.isOk && res.data?['required'] == false) {
        await widget.onDone();
        return;
      }
      // required == true, 권한 없음, 온보딩 필요, 서버 오류 — 모두 기존 화면이 처리한다.
      setState(() => _fallback = true);
    } catch (_) {
      if (mounted) setState(() => _fallback = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_fallback) {
      return CommunityRebuildScreen(
        isClient: true,
        serverBaseUrl: widget.serverBaseUrl,
        serverApiKey: widget.serverApiKey,
        auth: widget.auth,
        serverClient: widget.serverClient,
        onDone: widget.onDone,
      );
    }
    // 확인 중이거나 바로 메인으로 넘어가는 동안: 제목·안내문 없는 중립 로딩 화면(초기화 문구가 번쩍이지 않게).
    return const Scaffold(body: Center(child: CircularProgressIndicator()));
  }
}

/// WebSocket은 OS 권한이 아니라 앱 서비스다. 설정 완료 뒤 한 번 시작하고 진행한다.
class _ModeSupplement extends StatefulWidget {
  const _ModeSupplement({required this.onDone});
  final VoidCallback onDone;

  @override
  State<_ModeSupplement> createState() => _ModeSupplementState();
}

class _ModeSupplementState extends State<_ModeSupplement> {
  late final Future<void> _startup = _start();

  Future<void> _start() async {
    final provider = context.read<ReportProvider>();
    if (provider.appMode != AppMode.server ||
        !PermissionService.supportsWsService ||
        !context.read<CommunityGate>().canEnter) {
      return;
    }
    if (!await PermissionService.isWsServiceRunning()) {
      if (mounted && context.read<CommunityGate>().canEnter) {
        await PermissionService.startWsService();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<void>(
      future: _startup,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onDone();
        });
        return const Scaffold(body: Center(child: CircularProgressIndicator()));
      },
    );
  }
}

/// 이 기기에서 초기화 크롤링을 판정·실행하는가: Standalone 이고 데모(심사용 합성 데이터, 별도 DB 파일)가 아닐 때만.
/// 데모는 사이트에서 다시 읽을 실제 신고가 없다 — 첫 데모 로그인이 시드한 신고 때문에 초기화 대상이 되지 않게 한다(Sol 검토 4).
/// Client 는 서버가 판정한다.
@visibleForTesting
bool rebuildAppliesOnDevice(ReportProvider provider) =>
    provider.appMode == AppMode.standalone && !provider.isStandaloneDemo;

/// Standalone 초기화 판정·실행 객체. 새 설치 판정에 개인 DB 사실(신고 수·이전 DB 를 비운 기록)을 쓴다.
/// 시작 버튼이 있는 화면만 [gateFresh] 를 넘긴다(판정만 할 때는 게이트를 확인하지 않는다).
///
/// D217: [personalCheck]는 로컬 개인 확인만(서버 요청 0 — [checkPersonalAccess]
/// 계열), [sharing]은 조립된 공유 상태, [onSharingPending]은 기존 업로드 wake다.
/// 셋 다 주입 가능하고, 없으면 로컬 기본값·전역 조립·업로드 wake를 쓴다.
/// [scopeGeneration] 은 [ReportProvider.accountConfigEpoch] 를 본다 — 모드 전환
/// (Client↔Standalone)·계정 변경(아이디·데모 전환)·로그아웃만 올라간다.
@visibleForTesting
CommunityRebuild standaloneRebuild(
  CommunityStore store,
  ReportProvider provider, {
  Future<bool> Function()? gateFresh,
  RebuildEngine? engine,
  Future<RebuildBackupResult> Function(String runId)? backup,
  Future<ManifestResult> Function()? manifestCheck,
  RebuildPersonalCheck? personalCheck,
  SharingStatusService? sharing,
  RebuildSharingWake? onSharingPending,
}) => CommunityRebuild(
  store: store,
  localDatasetId: store.localDatasetId,
  scopeGeneration: () => provider.accountConfigEpoch,
  sourceNamespace: () async {
    final id = provider.standaloneUsername;
    if (id.isEmpty) return '';
    return datasetKeyForOfficialId(id);
  },
  gateFresh: gateFresh ?? () async => false,
  personalCheck: personalCheck ?? () => _standalonePersonalCheck(provider),
  sharing: sharing ?? SharingScope.service,
  onSharingPending: onSharingPending ?? _wakeUploadForRebuild,
  personalDbPath: LocalDbService.getDbPath,
  personalDbFacts: LocalDbService.personalDbFacts,
  engine: engine ?? const RebuildEngine(),
  backup: backup,
  manifestCheck: manifestCheck,
);

/// D217 로컬 개인 확인: 공식 계정·로컬 주인·DB 범위만 본다(서버 요청 0).
/// [checkPersonalAccess] 결과를 공유 계약의 enum으로 옮긴다.
Future<RebuildPersonalAccess> _standalonePersonalCheck(
  ReportProvider provider,
) async {
  try {
    final result = await checkPersonalAccess(
      officialAccountId: () async {
        final id = provider.standaloneUsername;
        return id.isEmpty ? null : id;
      },
    );
    return switch (result.status) {
      PersonalAccessStatus.ok => RebuildPersonalAccess.ready,
      PersonalAccessStatus.noOfficialAccount =>
        RebuildPersonalAccess.loginRequired,
      PersonalAccessStatus.ownerEmpty => RebuildPersonalAccess.ownerRequired,
      PersonalAccessStatus.locked || PersonalAccessStatus.ownerQuarantined =>
        RebuildPersonalAccess.locked,
      PersonalAccessStatus.accountChangePending =>
        RebuildPersonalAccess.scopeChanged,
    };
  } catch (_) {
    return RebuildPersonalAccess.storageUnavailable;
  }
}

/// D217 공유 대기 wake: 기존 업로드 깨우기에 맡긴다(기다리지 않음).
/// 공유 성공으로 보지 않고 grant를 만들지 않는다.
void _wakeUploadForRebuild(String originalRunId) {
  try {
    CommunityUploadHooks.wakeUploadNow('rebuild:$originalRunId');
  } catch (_) {}
}

/// [StandaloneRebuildGate._prepare] 가 [StandaloneRebuildRunner.attach] 에 넘기는 범위 키.
/// 계정·계정 설정 세대·DB 복원 횟수가 같으면 같은 문자열 — [ReportProvider.accountConfigEpoch] 로 모드 전환·계정 변경·
/// 로그아웃만 본다. 표시 필터(`datasetEpoch`)를 넣지 않는다: 안 그러면 필터만 바꿔도 범위가 바뀐 것으로 보여 진행 중인
/// 작업을 중단·폐기하고 새 객체를 만든다(Astra 재검수2 #4).
///
/// 다시 불러오기 상태는 개인 DB 에 있으므로(이슈 152) 공유 dataset ID 는 넣지 않는다. 그러나 [CommunityRebuild] 는 만들 때
/// 받은 공유 store 객체를 계속 쥐므로(lease·게시·구판 읽기) **그 store 객체의 동일성은 넣는다**: 같은 세션에서 공유 store 가
/// 닫히고 다시 열리면 새 객체를 만든다(닫힌 store 를 재사용하면 판정이 database_closed 로 실패한다 — 검수 P1-2).
/// 복원·되돌리기는 개인 세대를 바꾸고 [LocalDbService.backupRestoreRevision] 을 올리므로 이 키도 바뀐다. 개인 세대 자체는
/// 넣지 않는다 — 세대는 첫 쓰기 때 만들어져 같은 세션 안에서 키가 바뀌면 진행 중인 run 을 끊기 때문이다.
@visibleForTesting
Future<String> standaloneRebuildScope(
  CommunityStore store,
  ReportProvider provider,
) async =>
    '${store.db.path}:${identityHashCode(store)}:'
    '${LocalDbService.backupRestoreRevision.value}:'
    '${provider.standaloneUsername}:${provider.accountConfigEpoch}';

/// Standalone 초기화(신고 내역 다시 불러오기) 필요 여부 확인. 필요 없으면 메인으로 건너뛴다.
///
/// 2026-10-11 사용자 결정(백그라운드): 필요하면 안내를 한 번 보이고 '확인' 뒤 바로 메인으로 간다. 다시 불러오기는
/// [StandaloneRebuildRunner] 가 백그라운드로 진행하고 진행은 대시보드 카드·알림에서 본다. 이미 안내를 확인한 사용자는
/// 안내 없이 메인으로 가고, 끝나지 않은 같은 run 을 백그라운드로 이어서 진행한다(사용자가 일시정지했거나 누락 동의를 기다리면 그대로 둔다).
class StandaloneRebuildGate extends StatefulWidget {
  const StandaloneRebuildGate({
    super.key,
    this.onDone,
    this.home,
    this.prepare,
    this.runner,
    this.cleanup,
    this.exitApp,
    this.lockRetryDelay = const Duration(seconds: 2),
    this.localOwnerIdentity,
    this.deferRebuild = false,
  }) : assert(onDone != null || home != null);
  final VoidCallback? onDone;

  /// 진입 뒤에도 복원 완료를 받기 위해 유지하는 메인 화면.
  final Widget? home;
  final bool deferRebuild;

  /// 다른 계정 DB로 막혔을 때 여는 설정 화면의 주인 확인자. 비우면 제품 확인자.
  final LocalOwnerIdentity? localOwnerIdentity;

  /// 시험용 판정 주입. 없으면 커뮤니티 저장소로 초기화가 필요한지 판정한다(필요하면 그 객체, 아니면 null).
  final Future<CommunityRebuild?> Function()? prepare;

  /// 시험용 실행기. 없으면 앱 전역 [StandaloneRebuildRunner.instance].
  final StandaloneRebuildRunner? runner;

  /// 시험용 캐시 정리. 없으면 [CacheHygiene.run] (저장공간 부족 판정 때 aggressive).
  final Future<void> Function()? cleanup;

  /// 시험용 앱 종료. 없으면 화면을 닫고 프로세스를 끝낸다(같은 프로세스의 멈춘 백그라운드 엔진까지 정리).
  final Future<void> Function()? exitApp;

  /// DB 잠금으로 실패했을 때 한 번 자동으로 다시 판정하기 전 대기.
  final Duration lockRetryDelay;

  @override
  State<StandaloneRebuildGate> createState() => _StandaloneRebuildGateState();
}

class _RebuildDecision {
  _RebuildDecision(this.provider)
    : accountEpoch = provider?.accountConfigEpoch,
      account = provider?.standaloneUsername,
      restoreRevision = LocalDbService.backupRestoreRevision.value;

  final ReportProvider? provider;
  final int? accountEpoch;
  final String? account;
  final int restoreRevision;
}

class _StandaloneRebuildGateState extends State<StandaloneRebuildGate> {
  Future<CommunityRebuild?>? _future;
  _RebuildDecision? _decision;

  bool _confirming = false;
  bool _homeEntered = false;
  bool _startupDeferred = false;

  StandaloneRebuildRunner get _runner =>
      widget.runner ?? StandaloneRebuildRunner.instance;

  @override
  void initState() {
    super.initState();
    if (widget.deferRebuild) {
      _homeEntered = true;
      _startupDeferred = true;
    } else {
      _startDecision();
    }
    LocalDbService.backupRestoreRevision.addListener(_checkRestoredBackup);
  }

  @override
  void didUpdateWidget(covariant StandaloneRebuildGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.deferRebuild && !widget.deferRebuild) _startDecision();
  }

  @override
  void dispose() {
    LocalDbService.backupRestoreRevision.removeListener(_checkRestoredBackup);
    super.dispose();
  }

  void _checkRestoredBackup() {
    // 이전 자료의 대기 카드와 자동 재시도 예약을 해제한다.
    _runner.clear();
    if (!widget.deferRebuild) setState(_startDecision);
  }

  void _startDecision() {
    final previous = _future;
    final decision = _RebuildDecision(context.read<ReportProvider?>());
    _decision = decision;
    _confirming = false;
    // 오류는 FutureBuilder가 표시한다.
    _future = _resolveDecision(decision, previous)..ignore();
  }

  bool _isCurrent(_RebuildDecision decision) =>
      mounted &&
      identical(_decision, decision) &&
      decision.provider?.accountConfigEpoch == decision.accountEpoch &&
      decision.provider?.standaloneUsername == decision.account &&
      LocalDbService.backupRestoreRevision.value == decision.restoreRevision;

  Future<CommunityRebuild?> _resolveDecision(
    _RebuildDecision decision,
    Future<CommunityRebuild?>? previous,
  ) async {
    // 이전 판정이 사용 중인 객체를 정리한 뒤 최신 판정을 시작한다.
    await previous?.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    if (!_isCurrent(decision)) return null;
    final rebuild = await _decide(decision);
    if (LocalDbService.fileOperationInProgress) {
      await LocalDbService.waitForFileOperation();
    }
    // 안내 생략은 판정 완료 시점에 적용한다. 빌드에서 별도 콜백을 예약하지 않는다.
    if (rebuild == null) {
      _done(decision);
      return null;
    }
    return _isCurrent(decision) ? rebuild : null;
  }

  void _done(_RebuildDecision decision) {
    if (!_isCurrent(decision)) return;
    setState(() {
      _decision = null;
      _future = null;
      if (widget.home != null) _homeEntered = true;
      _startupDeferred = false;
    });
    widget.onDone?.call();
  }

  /// 판정 실패 종류(화면 문구·버튼). 실패하지 않았으면 의미 없다.
  DbFailureKind _failureKind = DbFailureKind.other;
  bool _exiting = false;

  /// [_decideOnce] 를 부르되, 저장공간 부족이면 앱 캐시를 정리하고, DB 잠금이면 잠시 기다린 뒤 한 번 더 판정한다
  /// (2026-10-17 제보: 판정 실패 화면에서 막혔고 캐시 삭제 뒤 정상). 실패는 로그로 남긴다 — 예전에는 버려서 원인을 알 수 없었다.
  Future<CommunityRebuild?> _decide(_RebuildDecision decision) async {
    try {
      return await _decideOnceWaiting(decision);
    } on ForeignDatabaseException {
      rethrow;
    } catch (e, st) {
      final kind = classifyDbFailure(e);
      debugPrint('[rebuild-gate] prepare failed ($kind): $e\n$st');
      unawaited(
        DbFailureDiagnostics.record(
          e,
          st,
          stage: DbFailureStage.rebuildCheck,
          dbPath: LocalDbService.getDbPath,
        ),
      );
      if (!_isCurrent(decision)) rethrow;
      if (kind == DbFailureKind.other) {
        _failureKind = kind;
        rethrow;
      }
      if (kind == DbFailureKind.storageFull) {
        await _cleanup();
      } else {
        await Future<void>.delayed(widget.lockRetryDelay);
      }
      if (!_isCurrent(decision)) rethrow;
      try {
        return await _decideOnceWaiting(decision);
      } on ForeignDatabaseException {
        rethrow;
      } catch (e2, st2) {
        final kind = classifyDbFailure(e2);
        if (_isCurrent(decision)) _failureKind = kind;
        debugPrint('[rebuild-gate] retry failed ($kind): $e2\n$st2');
        unawaited(
          DbFailureDiagnostics.record(
            e2,
            st2,
            stage: DbFailureStage.rebuildCheck,
            dbPath: LocalDbService.getDbPath,
          ),
        );
        rethrow;
      }
    }
  }

  /// [_decideOnce] 를 부르되, 다른 일꾼이 개인 배타권을 쥐고 있어 판정을 끝내지 못했으면([RebuildJudgmentPending]) 실패 화면도
  /// 안내 재표시도 하지 않고 조용히 기다렸다가 다시 판정한다(검수 P2-2·P2-5). 판독 오류는 그대로 올린다.
  Future<CommunityRebuild?> _decideOnceWaiting(_RebuildDecision decision) async {
    while (true) {
      try {
        return await _decideOnce(decision);
      } on RebuildJudgmentPending {
        if (!_isCurrent(decision)) return null;
        // 다른 일꾼(동기화·다시 불러오기·알림 수집)이 배타권을 오래 쥘 수 있다(`personal_sync` lease 는 작업이 끝날 때까지
        // 1분마다 연장된다). 그동안 홈을 막지 않는다: 홈을 열되 판정은 계속 기다린다. 일반 동기화·다시 불러오기 시작은
        // `rebuildBlocks` 가 판정 보류를 차단으로 보아 막고, 판정을 추정하거나 건너뛰지 않는다.
        if (widget.home != null && !_homeEntered) {
          setState(() {
            _homeEntered = true;
            _startupDeferred = true;
          });
        }
        await Future<void>.delayed(widget.lockRetryDelay + const Duration(seconds: 2));
        if (!_isCurrent(decision)) return null;
      }
    }
  }

  Future<void> _cleanup() async {
    try {
      final injected = widget.cleanup;
      if (injected != null) {
        await injected();
      } else {
        await CacheHygiene.run(aggressive: true);
      }
    } catch (_) {}
  }

  Future<void> _retry(_RebuildDecision decision) async {
    if (!_isCurrent(decision)) return;
    if (_failureKind == DbFailureKind.storageFull) await _cleanup();
    if (!_isCurrent(decision)) return;
    setState(_startDecision);
  }

  Future<void> _exit() async {
    if (_exiting) return;
    setState(() => _exiting = true);
    final injected = widget.exitApp;
    if (injected != null) {
      await injected();
      return;
    }
    // ENGINE-ORPHAN 6: the engine ends only after its owned control cleanup actually completed.
    if (!await AppExit.waitOwnedControlBeforeExit()) {
      if (mounted) setState(() => _exiting = false);
      return;
    }
    await AppExit.closeDatabaseBeforeExit();
    await SystemNavigator.pop();
    exit(0);
  }

  /// 안내가 필요하면 그 객체를, 아니면 null(이미 확인한 사용자는 여기서 백그라운드 재개를 요청한다).
  Future<CommunityRebuild?> _decideOnce(_RebuildDecision decision) async {
    final injected = widget.prepare;
    final rebuild = injected != null
        ? await injected()
        : await _prepare(decision);
    if (rebuild == null || !_isCurrent(decision)) return null;
    if (injected != null) _runner.adopt(rebuild);
    // 확인 기록을 읽지 못한 것(오류)은 "확인 안 함"이 아니다. 오류는 판정 실패 화면과 다시 시도로 가고,
    // 안내는 확인 기록이 정상적으로 없을 때만 보인다(제품 선택 2, 검수 P2-5).
    final acknowledged = await rebuild.guideAcknowledged();
    if (!_isCurrent(decision)) return null;
    if (!acknowledged) return rebuild;
    // 앱 진입 때만 이미 확인한 작업을 이어 간다. 복원은 자동 실행하지 않는다.
    if (!_homeEntered || _startupDeferred) {
      await LocalDbService.runBackgroundWork(() async {
        if (_isCurrent(decision) && identical(_runner.current, rebuild)) {
          _runner.resumeIfDue();
        }
      });
    }
    return null;
  }

  Future<CommunityRebuild?> _prepare(_RebuildDecision decision) async {
    final provider = context.read<ReportProvider>();
    final gate = context.read<CommunityGate>();
    if (!rebuildAppliesOnDevice(provider)) {
      _runner.clear();
      return null;
    }
    await LocalDbService.requireAccountChangeComplete();
    final store = gate.sharingStartup == null
        ? await CommunityStore.open()
        : gate.readySharedStore ?? (throw StateError('community_store_unavailable'));
    final afterRestore = _homeEntered && !_startupDeferred;
    final scope = await standaloneRebuildScope(store, provider);
    if (LocalDbService.fileOperationInProgress) {
      await LocalDbService.waitForFileOperation();
    }
    if (!_isCurrent(decision)) return null;
    CommunityRebuild create() => standaloneRebuild(
      store,
      provider,
      gateFresh: () async => (await gate.requireFresh()).canEnter,
    );
    // 판정은 runner 에 붙이지 않은 객체로 먼저 한다. 판정 전·보류·필요 없음에는 대시보드 카드와 [시작]이 보이지 않아야
    // 한다(빈 rebuild 객체의 state 기본값이 required 라서, 붙이면 「시작 대기」로 그려졌다 — RC 316 폴드).
    // 이미 같은 범위에서 실행 중인 run 이 있으면(앱 재진입 등) 그 객체를 그대로 써서 실행 중인 Future 를 잃지 않는다.
    final existing = afterRestore ? null : _runner.currentForScope(scope);
    final rebuild = existing ?? create();
    try {
      await rebuild.refresh();
      final required = await rebuild.required();
      if (LocalDbService.fileOperationInProgress) {
        await LocalDbService.waitForFileOperation();
      }
      if (!_isCurrent(decision)) return null;
      if (!required) {
        _runner.clear();
        return null;
      }
      // 판정이 「필요」로 끝난 뒤에만 붙인다. [시작]이 있어야 하는 상태는 이때부터다.
      return identical(_runner.current, rebuild)
          ? rebuild
          : _runner.attach(scope, () => rebuild);
    } finally {
      // 붙지 않은 임시 판정 객체는 해제한다. 이미 있던 객체(실행 중·진행 카드)는 조정자가 관리하므로 건드리지 않는다.
      if (existing == null && !identical(_runner.current, rebuild)) {
        rebuild.dispose();
      }
    }
  }

  Future<void> _confirm(
    CommunityRebuild rebuild,
    _RebuildDecision decision,
  ) async {
    if (_confirming ||
        !_isCurrent(decision) ||
        !identical(_runner.current, rebuild)) {
      return;
    }
    if (LocalDbService.fileOperationInProgress) {
      showSrSnack(context, '자료를 바꾸는 중이에요. 끝나면 다시 눌러 주세요.');
      return;
    }
    setState(() => _confirming = true);
    // 안내 확인과 실행 시작은 같은 자료에서 한다. 이 사이에는 파일 교체가 기다린다.
    await LocalDbService.runBackgroundWork(() async {
      try {
        await rebuild.acknowledgeGuide();
      } catch (_) {
        // 확인을 저장하지 못하면 시작하지 않는다. 다시 누르면 같은 안내에서 다시 시도한다.
        if (mounted) {
          setState(() => _confirming = false);
          showSrSnack(context, '확인을 저장하지 못했어요. 잠시 뒤 다시 눌러 주세요.');
        }
        return;
      }
      if (!_isCurrent(decision) || !identical(_runner.current, rebuild)) return;
      _runner.runInBackground();
      _done(decision);
    });
  }

  @override
  Widget build(BuildContext context) {
    final decision = _decision;
    return FutureBuilder<CommunityRebuild?>(
      future: _future,
      builder: (context, snap) {
        final panel = _panel(snap, decision);
        if (!_homeEntered) return panel!;
        return Stack(
          fit: StackFit.expand,
          children: [
            HeroMode(
              enabled: panel == null,
              child: Visibility(
                visible: panel == null,
                maintainState: true,
                child: widget.home!,
              ),
            ),
            ?panel,
          ],
        );
      },
    );
  }

  Widget? _panel(
    AsyncSnapshot<CommunityRebuild?> snap,
    _RebuildDecision? decision,
  ) {
    if (decision == null) {
      return _homeEntered ? null : const StartupLoadingScreen();
    }
    if (snap.connectionState != ConnectionState.done) {
      return _homeEntered ? null : const StartupLoadingScreen();
    }
    if (snap.error is ForeignDatabaseException) {
      return SetupScreen(
        initialMode: AppMode.standalone,
        initialNotice: snap.error.toString(),
        accountRecovery: true,
        localOwnerIdentity: widget.localOwnerIdentity,
      );
    }
    if (snap.hasError) {
      return RebuildPrepareFailureScreen(
        kind: _failureKind,
        detail: describeDbFailure(snap.error),
        cause: plainDbFailureCause(snap.error),
        exiting: _exiting,
        onRetry: () => _retry(decision),
        onEnter: () => _done(decision),
        onExit: _exit,
      );
    }
    final rebuild = snap.data;
    if (rebuild == null) return _homeEntered ? null : const StartupLoadingScreen();
    return StandaloneRebuildGuideScreen(
      legacyReset: rebuild.legacyReset,
      busy: _confirming,
      onConfirm: () => _confirm(rebuild, decision),
    );
  }
}

class MainNavigationScreen extends StatefulWidget {
  const MainNavigationScreen({super.key});

  @override
  State<MainNavigationScreen> createState() => _MainNavigationScreenState();
}

/// 게이트 미충족이면 알림 탭 이동·payload 상세 열기를 무시한다 (F06).
/// Provider 가 없으면(예전 테스트) 허용으로 둔다.
bool communityNavAllowed(BuildContext context) {
  try {
    if (Provider.of<ReportProvider>(context, listen: false).isStandaloneDemo) {
      return true;
    }
    return Provider.of<CommunityGate>(context, listen: false).canBrowse;
  } catch (_) {
    return true;
  }
}

class _MainNavigationScreenState extends State<MainNavigationScreen>
    with WidgetsBindingObserver
    implements NativeNavTarget {
  int _selectedIndex = 0;
  String _lastQuickActionSignature = '';
  late final List<Widget?> _screenCache = List<Widget?>.filled(_tabCount, null);

  /// 하단 탭 전환·하위 탭 지정 통로(SQ-U06). 대시보드 "감시 목록 › 관리" 등이 화면을 새로 쌓지 않고 쓴다.
  late final MainTabController _tabs = MainTabController(
    onSelectTab: _selectTab,
  );

  /// 게이트 미충족이면 알림 탭 이동·payload 상세 열기를 무시한다.
  bool get _gateAllows => communityNavAllowed(context);

  /// 푸시를 눌러 특정 신고(중복군) 상세를 연 시각(2026-10-18). 같은 복귀에서 변경 결과 시트·하단 알림이
  /// 그 상세를 가리거나 다른 신고를 열지 않게 잠시 미룬다(예전: 누른 건 대신 마지막 변경 건이 열렸다).
  DateTime? _payloadNavAt;
  bool get _payloadNavRecent =>
      _payloadNavAt != null &&
      DateTime.now().difference(_payloadNavAt!) < const Duration(seconds: 5);

  /// 지금 떠 있는 하단 알림(SnackBar)과 그것이 가리키는 변경. 그 변경을 어느 경로로든 읽으면 닫는다.
  SrSnackHandle? _noticeSnack;
  Map<String, dynamic>? _noticeSnackPayload;
  NotificationHistoryProvider? _historyListened;

  /// 떠 있는 변경 결과 시트(푸시로 다른 신고를 열 때 닫는다).
  BuildContext? _changesSheetContext;

  /// 하단 탭 수(D-06: 7 → 5). 동기화/크롤링·파일은 [AppRoutes] 로 연다.
  static const _tabCount = MainTabs.count;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Native 의 navigateToTab 은 앱 루트 처리기가 받아 이 화면이 붙을 때까지 보관한다(SQ-B05).
    NativeCallRouter.instance.attach(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final history = context.read<NotificationHistoryProvider>();
      _historyListened = history..addListener(_onHistoryChanged);
      history.load();
      _checkPendingChanges();
      unawaited(_clearRetiredPcRestoreHint());
      unawaited(_maybeShowAnnouncements());
    });
    unawaited(ReviewPromptService.recordAppOpen());
  }

  /// Clear the obsolete marker left by a previous version.
  Future<void> _clearRetiredPcRestoreHint() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey(AppPrefsKeys.pcRestoreHintPending)) {
      await prefs.remove(AppPrefsKeys.pcRestoreHintPending);
    }
  }

  /// 앱 공지(9절): 메인 화면 진입·복귀 때. 게이트를 못 지났거나(둘러보기만 가능) 잠금 중이면 부르지 않는다.
  /// 6시간 간격·실패 처리·한 번에 하나는 [AnnouncementPresenter] 가 맡는다.
  Future<void> _maybeShowAnnouncements() async {
    if (!mounted) return;
    final p = context.read<ReportProvider>();
    if (UpdateRequirement.isLocked && !p.isStandaloneDemo) return;
    if (!p.isStandaloneDemo && !context.read<CommunityGate>().canEnter) return;
    final mode = p.isStandaloneDemo
        ? 'demo'
        : p.appMode == AppMode.server
        ? 'client'
        : 'standalone';
    final gate = context.read<CommunityGate>();
    final demo = p.isStandaloneDemo;
    await AnnouncementPresenter.maybeShow(
      context,
      mode: mode,
      openModeSwitch: _openModeSwitch,
      // 팝업이 떠 있는 동안 게이트가 막히거나(온보딩 화면으로 바뀜) 필수 버전 잠금이 걸리면 팝업을 닫는다.
      stillAllowed: () =>
          demo || (!UpdateRequirement.isLocked && gate.canBrowse),
      watch: Listenable.merge([gate, UpdateRequirement.current]),
    );
  }

  /// 공지의 `open_mode_switch`: 설정 화면을 열고 곧바로 모드 변경 흐름(`_confirmModeReset`)을 띄운다.
  Future<void> _openModeSwitch() async {
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const SettingsScreen(openModeSwitchOnStart: true),
      ),
    );
  }

  /// 공식(안전신문고) 로그인 화면 — 설정의 재로그인 창을 바로 연다.
  void _openOfficialLogin() {
    if (!mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const SettingsScreen(openReloginOnStart: true),
      ),
    );
  }

  /// 신고 공유(업로드) 화면.
  void _openUploadScreen() {
    if (!mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const CommunityUploadScreen()),
    );
  }

  /// 올리지 못한 신고 다시 시도(1회 전송 '다시 시도'와 같다) 뒤 상단 안내를 새로 판단한다.
  Future<void> _retryHeldReports() async {
    try {
      await RawBackfillRuntime.retry(
        sharing:
            SharingScope.service ??
            (throw StateError('sharing_status_unavailable')),
      );
      await UserActionNotifier.clear();
    } catch (error) {
      // 다시 시도가 실패하면 삼키지 않고 알린다(안내는 남겨 다시 누를 수 있다).
      if (!mounted) return;
      showSrSnack(
        context,
        '올리지 못한 신고를 다시 시도하지 못했어요. 잠시 뒤 다시 눌러 주세요. (${error.runtimeType})',
        kind: SrSnackKind.error,
      );
    }
  }

  @override
  void dispose() {
    _historyListened?.removeListener(_onHistoryChanged);
    NativeCallRouter.instance.detach(this);
    WidgetsBinding.instance.removeObserver(this);
    _tabs.dispose();
    super.dispose();
  }

  /// 하단 탭을 바꾸고 그 화면을 새로 고친다.
  void _selectTab(int index) {
    if (!mounted) return;
    final clamped = index.clamp(0, _tabCount - 1);
    _clearSharedFilterOnLeave(_selectedIndex, clamped);
    setState(() => _selectedIndex = clamped);
    _refreshOnTab(clamped);
  }

  /// 신고내역·별점·데이터 수정이 쓰는 공용 검색 조건은 그 화면을 떠나면 비운다
  /// (2026-10-17 명세 5절). 드릴다운은 별도 화면 조건이라 영향 없다.
  void _clearSharedFilterOnLeave(int from, int to) {
    if (from == to) return;
    if (from != MainTabs.reports && from != MainTabs.management) return;
    if (!mounted) return;
    final provider = context.read<ReportProvider>();
    if (provider.hasFilter) provider.clearFilter();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(ReviewPromptService.recordAppOpen());
      unawaited(_runResumeNotices());
      unawaited(_maybeShowAnnouncements());
      // standalone: Kotlin NotificationService 가 설정한 sync pending 플래그 확인
      if (mounted) {
        context.read<ReportProvider>().checkAutoSyncOnResume();
        unawaited(_resumeClientConnection());
      }
    }
  }

  /// 복귀 때 쌓인 변경(결과 시트)·하단 알림을 보인다. 알림을 눌러 돌아온 경우 Kotlin 이 탭 요청을 바로 보내므로
  /// 잠깐 기다려 그 요청이 먼저 처리되게 한다(그 상세를 가리지 않게, 2026-10-18).
  Future<void> _runResumeNotices() async {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (!mounted) return;
    final sheetShown = await _checkPendingChanges();
    if (!mounted) return;
    await _checkForegroundEvent(changesSheetShown: sheetShown);
  }

  Future<void> _resumeClientConnection() async {
    final provider = context.read<ReportProvider>();
    if (provider.appMode != AppMode.server || !provider.isConfigured) return;
    // 재연결 시점에도 대시보드의 '진행 중' 표시를 서버 실제 상태로 다시 맞춘다(SQ-B13) —
    // 백그라운드 동안 WS 로그 소켓이 끊기거나 크롤링이 끝난 경우를 놓치지 않는다.
    unawaited(provider.refreshCrawlStatus());
    final gate = context.read<CommunityGate>();
    await gate.refreshNow(silent: true);
    await gate.persistForBackground();
    if (mounted && provider.appMode == AppMode.server && gate.canEnter) {
      await PermissionService.startWsService();
    }
  }

  @override
  Future<void> handleNativeNavigation(NativeNavRequest request) async {
    if (!mounted || !_gateAllows) return;
    final tab = request.tab;
    final subTab = request.subTab;
    final eventType = request.eventType;
    final payloadJson = request.payloadJson;
    if (payloadJson.isNotEmpty) {
      // 누른 알림의 상세가 우선이다: 같은 복귀의 결과 시트·하단 알림은 띄우지 않고, 이미 떠 있으면 닫는다.
      _payloadNavAt = DateTime.now();
      _closeNoticeSnack();
      _closeChangesSheet();
    }
    if (subTab != null) {
      context.read<NotificationHistoryProvider>().setPreferredTabIndex(
        subTab,
        notify: false,
      );
    }
    // 옛 하단 탭 인덱스 5(파일)·6(동기화/크롤링)은 화면을 따로 연다(Kotlin 은 그대로 6 을 보냄).
    if (tab == 5) {
      AppRoutes.openFiles(context);
    } else if (tab == 6) {
      // 런처 바로가기(quick_*)는 아래 _handleNavigationEvent 가 화면을 연 뒤 명령까지 전달한다.
      if (eventType != 'quick_sync' && eventType != 'quick_crawl') {
        AppRoutes.openCrawl(context);
      }
    } else {
      _selectTab(tab);
    }
    if (payloadJson.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _openNotificationPayloadDetail(payloadJson);
      });
    }
    if (eventType.isNotEmpty && mounted) {
      await _handleNavigationEvent(eventType);
    }
  }

  Future<void> _handleNavigationEvent(String eventType) async {
    switch (eventType) {
      case 'standalone_sync':
        await context.read<ReportProvider>().checkAutoSyncOnResume();
        return;
      case 'quick_sync':
      case 'quick_crawl':
        await AppRoutes.runQuickAction(context, eventType);
        return;
      // 사용자 조치 알림(8절): 탭 0 으로 이동한 뒤 해당 화면을 연다.
      case 'user_action_official_login_required':
        _openOfficialLogin();
        return;
      case 'user_action_optimize_blocked_background':
      case 'user_action_stale_holds':
        _openUploadScreen();
        return;
      case 'user_action_update_required':
        // 잠금 화면은 루트가 그린다 — 쌓인 화면만 닫는다(잠금이 이미 풀렸으면 메인 화면 그대로).
        Navigator.of(context).popUntil((route) => route.isFirst);
        return;
    }
  }

  /// 탭 변경 시 해당 화면 새로고침.
  /// 0 대시보드, 1 신고내역, 2 신고관리, 3 통계, 4 알림 (파일·동기화/크롤링은 [AppRoutes])
  void _refreshOnTab(int index) {
    if (!mounted) return;
    final p = context.read<ReportProvider>();
    switch (index) {
      case 0:
        if (p.isConfigured) p.fetchSummary();
        // 크롤링 탭이 닫혀 있는 동안 서버에서 끝난 크롤링을 대시보드가 계속 '진행 중'으로 보이는
        // 문제(2026-10 사용자 보고) — 대시보드로 돌아올 때마다 실제 상태로 다시 맞춘다(SQ-B13).
        unawaited(p.refreshCrawlStatus());
        break;
      case 1:
        if (p.isConfigured && p.appMode == AppMode.server) {
          p.fetchWatchlistNumbers();
        }
        break;
      case 2:
        p.fetchWatchlistNumbers();
        break;
      case 3:
        p.bumpStatsRefresh();
        break;
      case 4:
        context.read<NotificationHistoryProvider>().load();
        break;
    }
  }

  /// 하단 알림(SnackBar): WsService 가 마지막으로 띄운 푸시 하나를 앱 안에서 다시 알린다.
  /// - 같은 복귀에서 변경 결과 시트를 띄웠으면 변경 알림은 생략한다(시트에 이미 있다).
  /// - 알림을 눌러 돌아왔으면 생략한다(그 상세가 열린다).
  /// - 한 번에 하나만, 4초 뒤 자동으로 닫힌다(예전: 버튼이 있어 닫히지 않고 복귀마다 쌓였다).
  /// - 가리키는 변경을 다른 경로로 읽으면 닫힌다([_onHistoryChanged]).
  Future<void> _checkForegroundEvent({bool changesSheetShown = false}) async {
    final event = await ForegroundEventStore.readAndClear();
    if (event == null || !mounted || !_gateAllows) return;
    if (_payloadNavRecent) return;
    final title = event['title']?.toString() ?? '';
    final body = event['body']?.toString() ?? '';
    final payloadJson = event['payload_json']?.toString() ?? '';
    if (title.isEmpty) return;
    if (changesSheetShown &&
        // Kotlin ServerContract.EVENT_CRAWL_CHANGES
        event['type']?.toString() == 'crawl_changes') {
      return;
    }
    Map<String, dynamic>? payload;
    if (payloadJson.isNotEmpty) {
      payload = _decodeNotificationPayload(payloadJson);
      if (payload != null) {
        final history = context.read<NotificationHistoryProvider>();
        await history.ensureLoaded();
        if (!mounted) return;
        if (history.isPayloadRead(payload)) return;
      }
    }
    final messenger = ScaffoldMessenger.of(context);
    _noticeSnackPayload = payload;
    final controller = showSrSnackBarOn(
      messenger,
      SnackBar(
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
            if (body.isNotEmpty)
              Text(body, style: const TextStyle(fontSize: 12)),
          ],
        ),
        duration: const Duration(seconds: 4),
        // 버튼이 있어도 시간이 지나면 닫는다(Flutter 기본값은 버튼이 있으면 계속 남김).
        persist: false,
        action: SnackBarAction(
          label: payloadJson.isNotEmpty ? '상세 보기' : '알림 보기',
          onPressed: () {
            _clearSharedFilterOnLeave(_selectedIndex, 4);
            setState(() => _selectedIndex = 4);
            if (payloadJson.isNotEmpty) {
              _openNotificationPayloadDetail(payloadJson);
            }
          },
        ),
      ),
      infoReplacementKey: 'native-notification',
    );
    _noticeSnack = controller;
    unawaited(
      controller.closed.whenComplete(() {
        if (!identical(_noticeSnack, controller)) return;
        _noticeSnack = null;
        _noticeSnackPayload = null;
      }),
    );
  }

  void _closeNoticeSnack() {
    final snack = _noticeSnack;
    _noticeSnack = null;
    _noticeSnackPayload = null;
    snack?.close();
  }

  void _closeChangesSheet() {
    final sheet = _changesSheetContext;
    _changesSheetContext = null;
    if (sheet == null || !sheet.mounted) return;
    final route = ModalRoute.of(sheet);
    if (route != null && route.isActive) Navigator.of(sheet).removeRoute(route);
  }

  /// 알림 기록의 읽음이 바뀌었다 — 떠 있는 하단 알림이 가리키는 변경을 읽었으면 닫는다.
  void _onHistoryChanged() {
    final payload = _noticeSnackPayload;
    final history = _historyListened;
    if (_noticeSnack == null || payload == null || history == null) return;
    final number = NotificationHistoryProvider.extractReportNumberFromPayload(
      payload,
    );
    final isDuplicate = payload['notification_kind']?.toString() == 'duplicate';
    final read =
        history.isPayloadRead(payload) ||
        (!isDuplicate && number.isNotEmpty && history.isReportRead(number));
    if (read) _closeNoticeSnack();
  }

  Map<String, dynamic>? _decodeNotificationPayload(String payloadJson) {
    try {
      final decoded = jsonDecode(payloadJson);
      if (decoded is! Map) return null;
      return Map<String, dynamic>.from(decoded);
    } catch (_) {
      return null;
    }
  }

  void _openNotificationPayloadDetail(String payloadJson) {
    if (!_gateAllows) return;
    final data = _decodeNotificationPayload(payloadJson);
    if (data == null) return;
    unawaited(
      context.read<NotificationHistoryProvider>().markPayloadRead(data),
    );
    final kind = data['notification_kind']?.toString() ?? 'report';
    if (kind == 'duplicate') {
      showDuplicateGroupDetailSheet(context, DuplicateGroup.fromJson(data));
    } else {
      showReportDetailSheet(context, Report.fromJson(data));
    }
  }

  bool _checkingPendingChanges = false;

  /// 쌓인 변경을 기록하고 읽지 않은 것이 있으면 변경 결과 시트를 띄운다. 반환: 시트를 띄웠는지.
  Future<bool> _checkPendingChanges() async {
    if (_checkingPendingChanges || !mounted || !_gateAllows) return false;
    _checkingPendingChanges = true;
    final epoch = context.read<ReportProvider>().datasetEpoch;
    bool current() =>
        mounted &&
        _gateAllows &&
        context.read<ReportProvider>().datasetEpoch == epoch;
    try {
      final claim = await PendingChangesStore.readPending();
      final changes = claim.items;
      if (changes.isEmpty || !current() || !mounted) return false;
      // Client: 서버가 알린 변경은 이 기기가 쓰지 않은 실제 자료 변경이다 — 보이는 목록·통계가 다시 읽는다(SQ-P02).
      // Standalone 은 동기화 뒤 refreshAll 이 DB 쓰기 표시로 판정한다.
      final reports = context.read<ReportProvider>();
      if (reports.appMode == AppMode.server) reports.markDataChanged();
      final history = context.read<NotificationHistoryProvider>();
      // 읽음 판정은 변경 하나 단위다(SQ-B01). 판정·기록 추가·저장을 한 번에 끝낸 뒤에만 ack 한다(SQ-B02).
      // 알림 히스토리에 extraData 포함해서 저장 (신고 결과 탭에서 상세 조회 가능하도록)
      final unreadChanges = await history.recordPendingChanges(
        changes,
        preferredTabIndexIfUnread: 1,
      );
      if (!current()) return false;
      // 알림을 눌러 특정 신고를 연 복귀면 기록만 하고 시트는 띄우지 않는다(나머지는 알림 탭 기록에 남는다).
      if (unreadChanges.isEmpty || _payloadNavRecent) {
        await PendingChangesStore.acknowledge(claim);
        return false;
      }

      // 알림 탭으로 이동
      _clearSharedFilterOnLeave(_selectedIndex, 4);
      setState(() => _selectedIndex = 4);

      // 변경 신고건 카드 뷰 표시
      await Future.delayed(const Duration(milliseconds: 200));
      if (!current()) return false;
      if (_payloadNavRecent) {
        await PendingChangesStore.acknowledge(claim);
        return false;
      }
      _showChangesBottomSheet(unreadChanges);
      await PendingChangesStore.acknowledge(claim);
      return true;
    } catch (_) {
      SyncEngine.emitLog('변경 알림을 보여 주지 못했어요. 내용은 그대로 두고 다시 확인할게요.');
      return false;
    } finally {
      _checkingPendingChanges = false;
    }
  }

  void _showChangesBottomSheet(List<Map<String, dynamic>> changes) {
    _closeNoticeSnack();
    final sheet = showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      // 전체 높이까지 끌어올려도 상태 표시줄 아래에서 멈춘다(SQ-U07).
      useSafeArea: true,
      builder: (_) => DraggableScrollableSheet(
        initialChildSize: 0.6,
        minChildSize: 0.35,
        maxChildSize: 0.92,
        expand: false,
        builder: (sheetContext, controller) {
          _changesSheetContext = sheetContext;
          final newCount = changes
              .where(
                (r) =>
                    r['notification_kind'] != 'duplicate' &&
                    r['change_type'] == ChangeType.newReport,
              )
              .length;
          final confirmCount = changes
              .where(
                (r) =>
                    r['notification_kind'] != 'duplicate' &&
                    r['change_type'] == ChangeType.individualConfirm,
              )
              .length;
          final duplicateCount = changes
              .where((r) => r['notification_kind'] == 'duplicate')
              .length;
          final changedCount =
              changes.length - newCount - confirmCount - duplicateCount;
          return Column(
            children: [
              // 손잡이는 테마(showDragHandle)가 그린다(SQ-U07).
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.sync_alt,
                          color: Theme.of(context).colorScheme.primary,
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '변경 결과 ${changes.length}건',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (newCount > 0)
                          _changeBadge('신규', newCount, changeNewColor),
                        if (changedCount > 0)
                          _changeBadge('처리변경', changedCount, changeStatusColor),
                        if (confirmCount > 0)
                          _changeBadge(
                            '개별 확인',
                            confirmCount,
                            changeConfirmColor,
                          ),
                        if (duplicateCount > 0)
                          _changeBadge(
                            '중복 변경',
                            duplicateCount,
                            changeDuplicateColor,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.separated(
                  controller: controller,
                  padding: const EdgeInsets.all(12),
                  itemCount: changes.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (ctx, i) {
                    final r = changes[i];
                    final isDuplicate =
                        (r['notification_kind']?.toString() ?? '') ==
                        'duplicate';
                    if (isDuplicate) {
                      final statusLabel =
                          r['status_label']?.toString() ?? '중복 신고 변경';
                      final title = r['title']?.toString() ?? '중복 신고 변경';
                      final body = r['body']?.toString() ?? '';
                      final memberCount = r['member_count']?.toString() ?? '';
                      final representativeReportNumber =
                          r['representative_report_number']?.toString() ?? '';

                      return InkWell(
                        borderRadius: BorderRadius.circular(SrRadius.lg),
                        onTap: () {
                          Navigator.pop(ctx);
                          showDuplicateGroupDetailSheet(
                            context,
                            DuplicateGroup.fromJson(r),
                          );
                        },
                        child: Card(
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const Padding(
                                      padding: EdgeInsets.only(right: 6),
                                      child: StatusBadge(
                                        label: '중복 변경',
                                        color: changeDuplicateColor,
                                        fontSize: SrFontSize.caption,
                                      ),
                                    ),
                                    Expanded(
                                      child: Text(
                                        title,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 14,
                                        ),
                                      ),
                                    ),
                                    ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 120,
                                      ),
                                      child: StatusBadge(
                                        label: statusLabel,
                                        color: changeDuplicateColor,
                                        fontSize: 12,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    Icon(
                                      Icons.chevron_right,
                                      size: 16,
                                      color: context.sr.textDisabled,
                                    ),
                                  ],
                                ),
                                if (body.isNotEmpty) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                    body,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: context.sr.textSecondary,
                                      height: 1.45,
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  children: [
                                    if (representativeReportNumber.isNotEmpty)
                                      Text(
                                        '대표 신고번호: $representativeReportNumber',
                                        style: TextStyle(
                                          fontSize: SrFontSize.caption,
                                          color: context.sr.textSecondary,
                                        ),
                                      ),
                                    if (memberCount.isNotEmpty)
                                      Text(
                                        '멤버 수: $memberCount건',
                                        style: TextStyle(
                                          fontSize: SrFontSize.caption,
                                          color: context.sr.textSecondary,
                                        ),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }
                    final changeType = r['change_type']?.toString() ?? '변경';
                    final isNew = changeType == ChangeType.newReport;
                    final isConfirm =
                        changeType == ChangeType.individualConfirm;
                    final badgeColor = isNew
                        ? changeNewColor
                        : isConfirm
                        ? changeConfirmColor
                        : changeStatusColor;
                    final badgeLabel = isNew
                        ? '신규'
                        : isConfirm
                        ? '개별 확인'
                        : '처리변경';
                    final reportNo = r['신고번호']?.toString() ?? '';
                    final name = r['신고명']?.toString() ?? '신고';
                    final status = r['처리상태']?.toString() ?? '';
                    final agency = changeMapAgencyDisplay(r);
                    final fine = r['범칙금_과태료']?.toString() ?? '';

                    final statusColor = serverStatusColor(status);

                    // 과태료/범칙금/경고/미확인 결과 라벨용 색상
                    Color? fineColor;
                    if (fine == '미확인') {
                      fineColor = serverUnconfirmedColor;
                    } else if (fine.isNotEmpty) {
                      fineColor = serverFineColor(fine);
                    }

                    return InkWell(
                      borderRadius: BorderRadius.circular(SrRadius.lg),
                      onTap: () {
                        Navigator.pop(ctx);
                        showReportDetailSheet(context, Report.fromJson(r));
                      },
                      child: Card(
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: StatusBadge(
                                      label: badgeLabel,
                                      color: badgeColor,
                                      fontSize: SrFontSize.caption,
                                    ),
                                  ),
                                  Expanded(
                                    child: Text(
                                      name,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 14,
                                      ),
                                    ),
                                  ),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 110,
                                    ),
                                    child: StatusBadge(
                                      label: status.isEmpty ? '처리 중' : status,
                                      color: statusColor,
                                      fontSize: 12,
                                    ),
                                  ),
                                  if (fineColor != null) ...[
                                    const SizedBox(width: 4),
                                    ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 90,
                                      ),
                                      // 금액 있는 과태료/범칙금은 라벨만, 외(경고/미확인)는 그대로
                                      child: StatusBadge(
                                        label: fine.split(':').first.trim(),
                                        color: fineColor,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                  const SizedBox(width: 4),
                                  Icon(
                                    Icons.chevron_right,
                                    size: 16,
                                    color: context.sr.textDisabled,
                                  ),
                                ],
                              ),
                              if (reportNo.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Row(
                                  children: [
                                    Icon(
                                      Icons.tag,
                                      size: 13,
                                      color: context.sr.textSecondary,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      reportNo,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: context.sr.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                              if (agency.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Row(
                                  children: [
                                    Icon(
                                      Icons.business,
                                      size: 13,
                                      color: context.sr.textSecondary,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      agency,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: context.sr.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                              if (fine.isNotEmpty && fine != 'null') ...[
                                const SizedBox(height: 4),
                                Row(
                                  children: [
                                    Icon(
                                      Icons.receipt_long,
                                      size: 13,
                                      color: context.sr.textSecondary,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      fine,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: context.sr.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
    unawaited(sheet.whenComplete(() => _changesSheetContext = null));
  }

  Widget _changeBadge(String label, int count, Color color) {
    return StatusBadge(label: '$label $count건', color: color, fontSize: 12);
  }

  int _lastPendingChangesNonce = 0;

  Widget _buildScreen(int index) {
    final cached = _screenCache[index];
    if (cached != null) return cached;
    final screen = switch (index) {
      0 => const DashboardScreen(),
      1 => const ReportListScreen(),
      2 => const ReportManagementScreen(),
      3 => const StatisticsScreen(),
      4 => const NotificationsScreen(),
      _ => const SizedBox.shrink(),
    };
    _screenCache[index] = screen;
    return screen;
  }

  @override
  Widget build(BuildContext context) {
    // 탭 화면은 캐시된 위젯이라 여기서 다시 그릴 필요가 있는 값만 구독한다(SQ-P07).
    context.select<ReportProvider, Object>(
      (p) => (
        p.appMode,
        p.isConfigured,
        p.isStandaloneDemo,
        p.pendingChangesNonce,
      ),
    );
    final p = context.read<ReportProvider>();
    // 하단 배지는 읽지 않은 수가 바뀔 때만 다시 그린다(SQ-P08).
    final unread = context.select<NotificationHistoryProvider, int>(
      (h) => h.unreadCount,
    );
    _refreshNativeQuickActionsIfNeeded(p);

    // standalone drain 이 변경을 기록하면 카드 시트 표시 (Client 모드 _checkPendingChanges 와 동일 흐름)
    if (p.pendingChangesNonce != _lastPendingChangesNonce) {
      _lastPendingChangesNonce = p.pendingChangesNonce;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _checkPendingChanges();
      });
    }

    final screen = Scaffold(
      // 화면 맨 위가 AppBar 가 아니라 띠 묶음(띠가 없으면 빈 상자)이므로,
      // 상태 표시줄 아이콘 색은 여기서 테마 값으로 잡는다. 다크 모드도 테마 값을 그대로 쓴다.
      body: AnnotatedRegion<SystemUiOverlayStyle>(
        value:
            Theme.of(context).appBarTheme.systemOverlayStyle ??
            SystemUiOverlayStyle.dark,
        child: Column(
          children: [
          // 상단 안내 띠 네 개. 상태 표시줄 여백은 이 바깥 SafeArea 에서 한 번만 둔다.
          // 각 띠가 따로 여백을 두면 띠가 겹칠 때 여백이 쌓이고,
          // 아래 탭 화면(AppBar)이 두는 여백과 겹쳐 빈칸이 생긴다.
          // 띠가 하나도 없을 때는 빈 상자라서 탭 화면이 여백을 스스로 두던 지금과 같다.
          SafeArea(
            bottom: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!p.isStandaloneDemo)
                  CloudDelayBanner(gate: context.read<CommunityGate>()),
                // 서버 점검(업로드 일시 중지) 안내 — 이 기기가 직접 올리는 Standalone 만.
                if (p.appMode == AppMode.standalone && !p.isStandaloneDemo)
                  const UploadPauseBanner(),
                // 사용자 조치 안내(8절): 공식 로그인 필요·앱을 열어 달라는 안내·올리지 못한 신고(없으면 높이 0).
                if (p.appMode == AppMode.standalone && !p.isStandaloneDemo)
                  UserActionBanner(
                    onLogin: _openOfficialLogin,
                    onRetry: () => unawaited(_retryHeldReports()),
                  ),
                if (p.appMode == AppMode.server && !p.isStandaloneDemo)
                  ClientServerWaitingBanner(
                    gate: context.read<CommunityGate>(),
                  ),
              ],
            ),
          ),
          Expanded(
            // 띠 묶음이 위 여백을 이미 뒀으니 탭 화면은 위 여백을 다시 두지 않는다.
            // 띠가 없으면 위 SafeArea 의 빈 상자가 같은 자리를 둬서 그대로 보인다.
            child: MediaQuery.removePadding(
              context: context,
              removeTop: true,
              child: IndexedStack(
                index: _selectedIndex,
                children: List<Widget>.generate(_tabCount, (index) {
                  final cached = _screenCache[index];
                  if (cached != null || index == _selectedIndex) {
                    // 숨은 탭은 TickerMode false — 애니메이션 정지 + SelectionBackScope 가 뒤로가기를 가로채지 않게 한다.
                    return TickerMode(
                      enabled: index == _selectedIndex,
                      child: _buildScreen(index),
                    );
                  }
                  return const SizedBox.shrink();
                }),
              ),
            ),
          ),
          ],
        ),
      ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 업데이트 뒤 한 번 훑기 진행(작업이 없으면 높이 0). Client 는 서버 작업, Standalone 은 이 기기 작업.
          if (p.isConfigured && !p.isStandaloneDemo)
            MaintenanceStatusBar(
              key: ValueKey('maintenance-${p.appMode.name}'),
              fetchServerStatus: p.appMode == AppMode.server
                  ? p.fetchMaintenanceStatus
                  : null,
            ),
          _buildNavigationBar(unread),
        ],
      ),
    );
    // 뒤로 가기: 선택 취소 → 비0 탭이면 대시보드 → 동기화 중 종료 막기 → 종료(SQ-U05).
    return MainTabScope(
      controller: _tabs,
      child: MainTabBackScope(
        currentIndex: _selectedIndex,
        onReturnHome: () => _selectTab(MainTabs.dashboard),
        child: screen,
      ),
    );
  }

  Widget _buildNavigationBar(int unread) {
    return NavigationBar(
      selectedIndex: _selectedIndex,
      onDestinationSelected: _selectTab,
      destinations: [
        const NavigationDestination(
          icon: Icon(Icons.dashboard_outlined),
          selectedIcon: Icon(Icons.dashboard),
          label: '대시보드',
        ),
        const NavigationDestination(
          icon: Icon(Icons.list_alt_outlined),
          selectedIcon: Icon(Icons.list_alt),
          label: '신고내역',
        ),
        const NavigationDestination(
          icon: Icon(Icons.inventory_2_outlined),
          selectedIcon: Icon(Icons.inventory_2),
          label: '신고관리',
        ),
        const NavigationDestination(
          icon: Icon(Icons.bar_chart_outlined),
          selectedIcon: Icon(Icons.bar_chart),
          label: '통계',
        ),
        NavigationDestination(
          icon: Badge(
            isLabelVisible: unread > 0,
            label: Text('$unread'),
            child: const Icon(Icons.notifications_outlined),
          ),
          selectedIcon: Badge(
            isLabelVisible: unread > 0,
            label: Text('$unread'),
            child: const Icon(Icons.notifications),
          ),
          label: '알림',
        ),
      ],
    );
  }

  void _refreshNativeQuickActionsIfNeeded(ReportProvider provider) {
    final signature = [
      provider.appMode.name,
      provider.isConfigured ? 'configured' : 'not-configured',
      provider.isStandaloneDemo ? 'demo' : 'live',
    ].join('|');
    if (signature == _lastQuickActionSignature) return;
    _lastQuickActionSignature = signature;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_refreshNativeQuickActions());
    });
  }

  Future<void> _refreshNativeQuickActions() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await NativeCallRouter.channel.invokeMethod('refreshQuickActions');
    } catch (_) {}
  }
}
