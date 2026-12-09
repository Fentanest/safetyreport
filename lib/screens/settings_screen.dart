import '../services/app_storage_scope.dart';
import '../services/local_owner/local_owner_identity.dart';
import '../widgets/local_owner_confirmation.dart';
import '../services/local_owner/owner_failure_report.dart';
import '../community/community_store.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import '../services/db_export_location.dart';
import '../services/file_storage.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_mode.dart';
import '../models/app_theme_mode.dart';
import '../providers/report_provider.dart';
import '../services/local_db_service.dart';
import '../services/server_restore_entry.dart';
import '../services/local_owner/direct_kakao_owner.dart';
import '../services/db_failure.dart';
import '../widgets/official_account_reset_dialog.dart';
import '../services/prepared_db_imports.dart';
import '../services/standalone_auth_service.dart';
import '../services/community_auth_service.dart';
import '../community/gate/community_account_client.dart';
import 'sharing_setup_screen.dart';
import 'sharing_reconfirmation_view.dart';
import '../services/review_prompt_service.dart';
import '../services/support_links.dart';
import '../services/support_device_info.dart';
import 'permission_screen.dart';

import 'package:file_picker/file_picker.dart';

import '../services/ios_file_transfer.dart';

import '../navigation/app_routes.dart';
import '../widgets/auth_status_notice.dart';
import '../community/gate/community_gate.dart';
import '../community/rebuild/standalone_rebuild_runner.dart';
import '../widgets/community_account_card.dart';
import '../widgets/dispose_on_unmount.dart';
import '../widgets/play_version_row.dart';
import '../widgets/notification_sources_card.dart';
import '../widgets/attestation_issue_notice.dart';
import '../widgets/sr_page_padding.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';
import '../widgets/external_link.dart';
import '../widgets/sr_snack_bar.dart';

const _officialSafetyReportUrl = 'https://www.safetyreport.go.kr/';

class SettingsScreen extends StatefulWidget {
  /// 대시보드 '재로그인 필요' 경고에서 열 때 true — 화면이 뜨면 바로 재로그인 창을 연다(Standalone).
  final bool openReloginOnStart;

  /// 직접 카카오 주인 확인. 복원·가져오기 진입 직전에 `verify()`로 새 결과를 받는다
  /// (저장해 둔 번호로 대신하지 않는다). OWNER 갈래의 인자가 나오면 그 결과를
  /// 넘긴다. 시험에서는 가짜를 넣는다.
  final LocalOwnerIdentity? localOwnerIdentity;

  @visibleForTesting
  static Future<String> Function(String username, String password)?
  standaloneLoginOverride;

  @visibleForTesting
  static Future<String> Function(String memberId)? ownerCheckOverride;

  /// 공유 기록 저장이 실제 CommunityStore 대신 시험용 함수를 쓸 수 있게 한다.
  @visibleForTesting
  static Future<void> Function(String target)? sharingRecordsExportOverride;

  const SettingsScreen({
    super.key,
    this.openReloginOnStart = false,
    this.localOwnerIdentity,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _isBackingUpDb = false;

  bool _isRestoringDb = false;

  // 기타 데이터 필터 세팅
  bool _excludeWithdraw = true;
  bool _useRepresentativeRecords = true;
  bool _filterLoading = false;
  int _filterReadGeneration = 0;

  // 앱 버전
  String _appVersion = '';
  String _appBuildNumber = '';
  late final Future<SupportDeviceInfo> _deviceInfo;

  @override
  void initState() {
    super.initState();
    final provider = context.read<ReportProvider>();
    _loadFilterSettings();
    _loadPreviousImportBackup();
    // 모드·데모 DB 가 바뀌면 되돌리기 사본 표시도 그 DB 기준으로 다시 읽는다(감사 R2-03).
    _dbKeyProvider = provider..addListener(_onDbTargetMaybeChanged);
    _dbKey = _dbKeyOf(provider);
    PackageInfo.fromPlatform().then((info) {
      if (mounted) {
        setState(() {
          _appVersion = info.version;
          _appBuildNumber = info.buildNumber;
        });
      }
    });
    _deviceInfo = SupportDeviceInfo.read();
    if (widget.openReloginOnStart && provider.appMode == AppMode.standalone) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showReloginDialog();
      });
    }
  }

  Future<void> _loadFilterSettings() async {
    final generation = ++_filterReadGeneration;
    final p = context.read<ReportProvider>();
    final sourceEpoch = p.accountConfigEpoch;
    if (mounted &&
        generation == _filterReadGeneration &&
        sourceEpoch == p.accountConfigEpoch) {
      setState(() {
        _excludeWithdraw = p.excludeWithdraw;
        _useRepresentativeRecords = p.useRepresentativeRecords;
      });
    }
  }

  Future<void> _toggleFilter(String key, bool value) async {
    if (_filterLoading) return;
    // 초기 조회의 늦은 응답이 방금 저장한 값을 되돌리지 않게 한다.
    _filterReadGeneration++;
    setState(() => _filterLoading = true);
    final p = context.read<ReportProvider>();
    final username = p.standaloneUsername;
    final demo = p.isStandaloneDemo;
    final sourceEpoch = p.accountConfigEpoch;
    bool sameSource() =>
        p.standaloneUsername == username &&
        p.isStandaloneDemo == demo &&
        p.accountConfigEpoch == sourceEpoch;
    try {
      if (key == 'exclude_withdraw') {
        await p.setStandaloneFilter(excludeWithdraw: value);
      } else if (key == 'use_representative_records') {
        await p.setStandaloneFilter(useRepresentativeRecords: value);
      }
      if (!mounted || !sameSource()) return;
      setState(() => _setFilterValue(key, value));
    } catch (_) {
      if (!mounted || !sameSource()) return;
      // 저장 이후 목록 갱신이 실패한 경우에도 Provider의 확정값과 일치시킨다.
      setState(() {
        _excludeWithdraw = p.excludeWithdraw;
        _useRepresentativeRecords = p.useRepresentativeRecords;
      });
      showSrSnack(
        context,
        '설정을 저장하지 못했어요. 연결 상태를 확인하고 다시 시도해 주세요.',
        kind: SrSnackKind.error,
      );
    } finally {
      if (mounted) setState(() => _filterLoading = false);
    }
  }

  void _setFilterValue(String key, bool value) {
    switch (key) {
      case 'exclude_withdraw':
        _excludeWithdraw = value;
      case 'use_representative_records':
        _useRepresentativeRecords = value;
    }
  }

  ReportProvider? _dbKeyProvider;
  String? _dbKey;

  static String _dbKeyOf(ReportProvider p) =>
      '${p.appMode.name}|${p.isStandaloneDemo}';

  void _onDbTargetMaybeChanged() {
    final p = _dbKeyProvider;
    if (p == null) return;
    final key = _dbKeyOf(p);
    if (key == _dbKey) return;
    _dbKey = key;
    _loadPreviousImportBackup();
  }

  @override
  void dispose() {
    _dbKeyProvider?.removeListener(_onDbTargetMaybeChanged);
    super.dispose();
  }

  LocalOwnerIdentity get _ownerIdentity =>
      widget.localOwnerIdentity ?? DirectKakaoOwner.instance;

  Future<String?> _readCurrentLocalOwner() async {
    try {
      return await _ownerIdentity.currentKakaoId();
    } catch (_) {
      // A missing or unreadable credential must be verified directly.
      return null;
    }
  }

  Future<String?> _confirmReloginOwner(
    BuildContext dialog, {
    required bool Function() current,
    required VoidCallback onVerifying,
  }) async {
    const retry = '카카오 계정을 확인하지 못했어요. 다시 확인해 주세요.';
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final config = prefs.getInt('native_config_generation') ?? 0;
    Future<OwnerConfirmationDb?> readDatabase() async =>
        SettingsScreen.ownerCheckOverride != null
        ? null
        : LocalDbService.ownerConfirmationScope();

    final database = await readDatabase();
    final auth = CommunityAuthService.instance;
    final sharedRevision = auth.accountIdentityRevision;
    final activeSharedSession = await auth.readAccountChangeIdentity();
    bool sameConfig() =>
        current() &&
        auth.accountIdentityRevision == sharedRevision &&
        (prefs.getInt('native_config_generation') ?? 0) == config;
    Future<bool> sameScope() async {
      await prefs.reload();
      return sameConfig() &&
          await readDatabase() == database &&
          await auth.readAccountChangeIdentity() == activeSharedSession &&
          sameConfig();
    }

    Future<String> checkOwner(String memberId) =>
        SettingsScreen.ownerCheckOverride?.call(memberId) ??
        LocalDbService.checkOwner(memberId);

    final currentOwner = await _readCurrentLocalOwner();
    final dbOwner = SettingsScreen.ownerCheckOverride == null
        ? await LocalDbService.dbOwner()
        : currentOwner != null && await checkOwner(currentOwner) == 'ok'
        ? currentOwner
        : null;
    if (!await sameScope() || !dialog.mounted) return retry;
    if (currentOwner != null &&
        currentOwner.isNotEmpty &&
        dbOwner == currentOwner &&
        (activeSharedSession == null ||
            activeSharedSession.kakaoId == currentOwner)) {
      return null;
    }

    onVerifying();
    final result = await _ownerIdentity.verify(
      interaction: localOwnerInteraction(dialog),
      current: sameConfig,
      databaseScope: readDatabase,
    );
    if (!await sameScope()) return retry;
    switch (result) {
      case LocalOwnerCancelled():
        return '카카오 로그인을 취소했어요. 카카오 계정을 확인해야 재로그인을 마칠 수 있어요. 다시 확인해 주세요.';
      case LocalOwnerFailure(:final kind):
        return reportOwnerFailure(kind);
      case LocalOwnerVerified(:final memberId):
        var verdict = await checkOwner(memberId);
        if (activeSharedSession != null &&
            activeSharedSession.kakaoId != memberId) {
          return '지금 로그인한 카카오 계정은 이 휴대폰에 연결된 카카오 계정과 달라요. 연결된 카카오 계정으로 다시 로그인해 주세요.';
        }
        if (verdict == 'ok' || verdict == 'empty') {
          final accepted = await _ownerIdentity.accept(
            result,
            current: () async {
              if (!await sameScope()) return false;
              verdict = await checkOwner(memberId);
              return (verdict == 'ok' || verdict == 'empty') &&
                  await sameScope();
            },
            recordOwner: () async {
              if (!await sameScope()) return false;
              if (verdict == 'empty') {
                verdict = await LocalDbService.adoptOwnerIfEmpty(
                  memberId,
                  expectedDatabase: database,
                  checkScope: () {
                    if (!sameConfig()) throw StateError('owner_scope_changed');
                  },
                );
              }
              return verdict == 'ok';
            },
          );
          if (accepted && current()) return null;
        }
        return switch (verdict) {
          'mismatch' =>
            '지금 로그인한 카카오 계정은 이 휴대폰에 연결된 계정과 달라요. 연결된 카카오 계정으로 다시 로그인해 주세요.',
          'quarantined' => '예전 자료에 연결된 카카오 계정을 확인하지 못해 그대로 두었어요. 다시 확인해 주세요.',
          _ => retry,
        };
    }
  }

  // ── 스탠드어론 재로그인 다이얼로그 ─────────────────────────────
  Future<void> _showReloginDialog() async {
    final provider = context.read<ReportProvider>();
    final usernameCtrl = TextEditingController(
      text: provider.standaloneUsername,
    );
    final passwordCtrl = TextEditingController();
    final phoneCtrl = TextEditingController(
      text: provider.standalonePhoneNumber,
    );
    bool obscurePw = true;
    bool loggingIn = false;
    String? err;
    bool verifying = false;
    bool retryOwner = false;
    bool recoverSharing = false;
    String? loggedInUser;
    int? loginGeneration;

    await showDialog(
      context: context,
      barrierDismissible: false,
      // 창이 완전히 닫힌 뒤 컨트롤러를 해제한다. 비밀번호는 먼저 지운다(SQ-B14).
      builder: (ctx) => DisposeOnUnmount(
        onDispose: () {
          passwordCtrl.clear();
          usernameCtrl.dispose();
          passwordCtrl.dispose();
          phoneCtrl.dispose();
        },
        child: StatefulBuilder(
          builder: (ctx, setDlg) {
            Future<void> submit() async {
              setDlg(() {
                loggingIn = true;
                retryOwner = false;
                recoverSharing = false;
                err = null;
              });
              final username = usernameCtrl.text.trim();
              final rawPhone = phoneCtrl.text.trim();
              final phone = rawPhone.replaceAll(RegExp(r'[^0-9]'), '');
              final isDemoLogin = LocalDbService.isPlayReviewDemoLogin(
                username: username,
                password: passwordCtrl.text,
                rawPhone: rawPhone,
              );
              final previous = provider.standaloneUsername.trim().toLowerCase();
              final sameAccount =
                  previous.isNotEmpty &&
                  username.toLowerCase() == previous &&
                  !provider.isStandaloneDemo;
              final configEpoch = provider.accountConfigEpoch;
              final route = ModalRoute.of(ctx);
              bool current() =>
                  ctx.mounted &&
                  mounted &&
                  route?.isActive != false &&
                  provider.accountConfigEpoch == configEpoch &&
                  usernameCtrl.text.trim() == username &&
                  loginGeneration == StandaloneAuthService.credentialGeneration;
              bool applying = false;
              Future<void> discardCandidate() async {
                if (!sameAccount &&
                    loggedInUser == username &&
                    loginGeneration ==
                        StandaloneAuthService.credentialGeneration) {
                  loggedInUser = null;
                  retryOwner = false;
                  await StandaloneAuthService.clearToken();
                }
              }

              try {
                if (!isDemoLogin && phone.isEmpty) {
                  throw Exception('휴대폰번호를 입력해주세요.');
                }
                if (isDemoLogin) {
                  await LocalDbService.seedPlayReviewDemo();
                } else {
                  if (loggedInUser != username || !current()) {
                    loggedInUser = null;
                    final login =
                        SettingsScreen.standaloneLoginOverride ??
                        StandaloneAuthService.login;
                    final pending = login(username, passwordCtrl.text);
                    final generation =
                        StandaloneAuthService.credentialGeneration;
                    await pending;
                    loggedInUser = username;
                    loginGeneration = generation;
                  }
                  if (!ctx.mounted || !current()) {
                    await discardCandidate();
                    err = '로그인하는 동안 계정이나 자료가 바뀌었어요. 다시 시도해 주세요.';
                    return;
                  }
                  retryOwner = true;
                  final ownerError = await _confirmReloginOwner(
                    ctx,
                    current: current,
                    onVerifying: () => setDlg(() => verifying = true),
                  );
                  if (ownerError != null || !current()) {
                    await discardCandidate();
                    err = ownerError ?? '로그인하는 동안 계정이나 자료가 바뀌었어요. 다시 시도해 주세요.';
                    return;
                  }
                  retryOwner = false;
                  setDlg(() => verifying = false);
                }
                if (!ctx.mounted || !mounted) return;
                applying = true;
                await provider.setStandaloneConfig(
                  username,
                  phoneNumber: isDemoLogin
                      ? (rawPhone.isEmpty
                            ? LocalDbService.playReviewDemoPhone
                            : rawPhone)
                      : phone,
                  isDemoMode: isDemoLogin,
                  confirmAccountReset: () => confirmOfficialAccountReset(ctx),
                );
                if (!ctx.mounted || !mounted) return;
                Navigator.pop(ctx);
                showSrSnack(
                  context,
                  isDemoLogin ? '데모 모드로 바꿨어요' : '다시 로그인했어요',
                  kind: SrSnackKind.success,
                );
              } catch (e, st) {
                final ownerCheckFailed = retryOwner;
                if (!applying) await discardCandidate();
                final dbFailure = isDbFailure(e);
                if (dbFailure) {
                  await DbFailureDiagnostics.record(
                    e,
                    st,
                    stage: DbFailureStage.relogin,
                    dbPath: LocalDbService.getDbPath,
                  );
                }
                recoverSharing = e is CommunityAccountError && e.isAuth;
                err = ownerCheckFailed && !dbFailure
                    ? '카카오 계정을 확인하지 못했어요. 다시 확인해 주세요.'
                    : describeLoginFailure(e);
              } finally {
                if (ctx.mounted) {
                  setDlg(() {
                    loggingIn = false;
                    verifying = false;
                  });
                }
              }
            }

            return PopScope(
              canPop: !loggingIn,
              child: AlertDialog(
                scrollable: true,
                title: const Text('안전신문고 재로그인'),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: usernameCtrl,
                      enabled: !loggingIn,
                      decoration: const InputDecoration(
                        labelText: '아이디',
                        prefixIcon: Icon(Icons.person_outline),
                      ),
                      autocorrect: false,
                      textInputAction: TextInputAction.next,
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: passwordCtrl,
                      enabled: !loggingIn,
                      decoration: InputDecoration(
                        labelText: '비밀번호',
                        prefixIcon: const Icon(Icons.lock_outline),
                        suffixIcon: IconButton(
                          icon: Icon(
                            obscurePw ? Icons.visibility_off : Icons.visibility,
                            size: 20,
                          ),
                          tooltip: obscurePw ? '비밀번호 보기' : '비밀번호 숨기기',
                          onPressed: () => setDlg(() => obscurePw = !obscurePw),
                        ),
                      ),
                      obscureText: obscurePw,
                      autocorrect: false,
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: phoneCtrl,
                      enabled: !loggingIn,
                      decoration: const InputDecoration(
                        labelText: '휴대폰번호',
                        helperText: '별점 사유 조회에 사용됩니다.',
                        helperMaxLines: 2,
                        prefixIcon: Icon(Icons.phone_outlined),
                      ),
                      keyboardType: TextInputType.phone,
                      autocorrect: false,
                    ),
                    if (verifying) const Text('카카오 계정을 확인하고 있어요.'),
                    if (err != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        err!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                          fontSize: 13,
                        ),
                      ),
                    ],
                    if (recoverSharing)
                      TextButton(
                        onPressed: loggingIn
                            ? null
                            : () => SharingSetupScreen.open(ctx),
                        child: const Text('카카오 다시 로그인'),
                      ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: loggingIn ? null : () => Navigator.pop(ctx),
                    child: const Text('취소'),
                  ),
                  FilledButton(
                    onPressed: loggingIn ? null : submit,
                    child: loggingIn
                        ? SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Theme.of(ctx).colorScheme.onPrimary,
                            ),
                          )
                        : Text(retryOwner ? '카카오 계정 확인' : '로그인'),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  /// 신고 내역 다시 불러오기가 진행 중이면 DB 파일 작업(백업·복원·되돌리기·모드 전환)을 막고 이유를 보인다(무결성 §3-1).
  /// 서비스 계층도 같은 시간에 [DbBusyException] 으로 거절한다 — 여기서는 파일 선택·확인 전에 먼저 알린다.
  bool _blockedByRebuild(String action) {
    final reason = StandaloneRebuildRunner.instance.fileOperationBlockReason(
      action,
    );
    if (reason == null) return false;
    showSrSnack(context, reason, kind: SrSnackKind.error);
    return true;
  }

  /// 공유 기록 저장(설정 > 데이터 관리). 개인 DB 파일 내보내기 화면 버튼은
  /// 없앴다(#156 3-a) — 예전 파일(.db)은 아래 복원으로만 다룬다.
  Future<void> _saveSharingRecords() async {
    if (_isBackingUpDb) return;
    if (context.read<ReportProvider>().appMode != AppMode.standalone) {
      showSrSnack(context, '이 휴대폰에서 직접 사용하는 방식으로 바꾼 뒤 다시 시도해 주세요.');
      return;
    }
    if (_blockedByRebuild('공유 기록 저장을')) return;
    setState(() => _isBackingUpDb = true);

    File? staged;
    try {
      if (!await ExportStorageAccess.ensure(context: context) || !mounted) {
        return;
      }
      final fileName =
          'sharing_records_${DateTime.now().millisecondsSinceEpoch}.db';
      final targetFile = await DbExportLocation.stage(fileName);
      staged = targetFile;

      final export = SettingsScreen.sharingRecordsExportOverride;
      if (export != null) {
        await export(targetFile.path);
      } else {
        await (await CommunityStore.open()).exportDiagnostics(targetFile.path);
      }

      final saved = await DbExportLocation.publish(
        targetFile,
        context: mounted ? context : null,
      );
      if (saved != null) {
        if (mounted) {
          await DbExportLocation.completed(context, saved);
        } else {
          await DbExportLocation.notify(saved);
        }
      }
      if (saved == null && mounted) {
        if (ExportStorageAccess.foreground) {
          showSrSnack(context, '파일을 저장하지 않았어요.');
        }
      }
    } on DatabaseStorageBusy catch (e) {
      // 저장 위치·권한 문제가 아니다: 다른 작업이 아직 DB를 쓰고 있어 복사를 시작하지 않았다.
      if (mounted) showSrSnack(context, e.toString(), kind: SrSnackKind.error);
    } on DbBusyException catch (e) {
      if (mounted) showSrSnack(context, e.toString(), kind: SrSnackKind.error);
    } catch (e) {
      if (mounted) {
        showSrSnack(
          context,
          '파일을 저장하지 못했어요. 잠시 뒤 다시 시도해 주세요.',
          kind: SrSnackKind.error,
        );
      }
    } finally {
      try {
        if (staged != null && await staged.exists()) {
          await DbExportLocation.releaseStage(staged);
        }
      } catch (_) {
        debugPrint('FILE_STORAGE backup_cache_cleanup_failed');
      }
      if (mounted) setState(() => _isBackingUpDb = false);
    }
  }

  String _selectedBackupPath(List<PlatformFile> files) {
    final path = LocalDbService.requireSingleBackupFile(
      files.map((f) => f.path).toList(),
    );
    if (!files.single.name.toLowerCase().endsWith('.db')) {
      throw const BackupInputException();
    }
    return path;
  }

  Future<List<PlatformFile>> _pickDbFiles() async {
    if (!Platform.isIOS) {
      final file = await FilePicker.pickFile(type: FileType.any);
      return file == null ? [] : [file];
    }
    try {
      return await IosFileTransfer.pickDatabaseFiles();
    } catch (error) {
      if (mounted) {
        showSrSnack(
          context,
          (error is PlatformException ? error.message : null) ??
              '파일을 가져오지 못했어요. 파일 앱에서 내려받은 뒤 다시 선택해 주세요.',
          kind: SrSnackKind.error,
        );
      }
      return [];
    }
  }

  Future<String?> _stagePickedDbFiles(List<PlatformFile> result) async {
    try {
      return await _stagePickedDbFilesInner(result);
    } finally {
      await IosFileTransfer.releaseSelection(result);
    }
  }

  Future<String?> _stagePickedDbFilesInner(List<PlatformFile> result) async {
    final source = _selectedBackupPath(result);
    final stageDir = await PrivateFiles.preparedImportsDirectory();
    final stagedDbPath =
        '${stageDir.path}/picked_db_${DateTime.now().microsecondsSinceEpoch}.db';
    try {
      await DatabaseFiles.copy(File(source), File(stagedDbPath));
    } catch (_) {
      await PreparedDbImports.release(stagedDbPath);
      rethrow;
    }
    return stagedDbPath;
  }

  /// 가져오기·복원 직전 사본(단독 모드, 없으면 null — 되돌리기 버튼 표시용, 감사 SOL-05).
  String? _previousImportBackup;

  Future<void> _loadPreviousImportBackup() async {
    try {
      final path = await LocalDbService.latestImportBackup();
      if (mounted) setState(() => _previousImportBackup = path);
    } catch (_) {}
  }

  /// 가져오기·복원·되돌리기 직전의 직접 확인으로 일회용 티켓을 받는다.
  /// 취소면 null(호출자는 진입하지 않는다). 확인 실패면 안내를 보이고 null.
  /// `verify()`·`verifyForImport`가 던지는 프로그램 오류(LocalOwnerFailure가
  /// 아닌 예외)는 삼키지 않고 그대로 올린다(진단에 드러나게).
  /// 206 세션 값을 기본값·대체값으로 쓰지 않는다.
  Future<ImportOwnerTicket?> _verifyImportTicket({
    required ImportPurpose purpose,
    required String sourcePath,
  }) async {
    final identity = _ownerIdentity;
    ImportOwnerTicket? ticket;
    try {
      ticket = await identity.verifyForImport(
        purpose: purpose,
        sourcePath: sourcePath,
        interaction: localOwnerInteraction(context),
        current: () => mounted,
        databaseScope: LocalDbService.ownerConfirmationScope,
      );
    } on LocalOwnerFailure catch (e) {
      if (mounted) {
        showSrSnack(
          context,
          reportOwnerFailure(e.kind),
          kind: SrSnackKind.error,
        );
      }
      return null;
    }
    if (ticket == null && mounted) {
      showSrSnack(context, '카카오 로그인을 취소했어요. 카카오 계정을 확인해야 복원할 수 있어요.');
    }
    return ticket;
  }

  Future<void> _revertToPreviousDb() async {
    if (_blockedByRebuild('직전 DB 로 되돌릴')) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('직전 DB로 되돌리기'),
        content: const Text(
          '마지막으로 DB를 가져오거나 복원하기 직전 상태로 되돌려요.\n'
          '지금 DB도 사본으로 남겨서 다시 되돌릴 수 있어요.\n계속할까요?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('되돌리기'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    // 되돌리기도 복원이라 직전 직접 확인의 일회용 티켓이 필요하다.
    // 취소·실패면 진입하지 않는다. 티켓은 이 1회에만 쓴다.
    final latest = await LocalDbService.latestImportBackup();
    if (latest == null) {
      if (mounted) {
        showSrSnack(context, '되돌릴 사본이 없어요.', kind: SrSnackKind.error);
      }
      return;
    }
    final revertTicket = await _verifyImportTicket(
      purpose: ImportPurpose.revertPrevious,
      sourcePath: latest,
    );
    if (revertTicket == null || !mounted) return;
    setState(() => _isRestoringDb = true);
    try {
      final done = await LocalDbService.revertToPreviousImport(
        ticket: revertTicket,
      );
      if (!mounted) return;
      await context.read<ReportProvider>().refreshAll();
      if (!mounted) return;
      showSrSnack(
        context,
        done ? '직전 DB로 되돌렸어요.' : '되돌릴 사본이 없어요.',
        kind: done ? SrSnackKind.success : SrSnackKind.error,
      );
    } catch (e) {
      if (mounted) {
        showSrSnack(context, '되돌리지 못했어요: $e', kind: SrSnackKind.error);
      }
    } finally {
      if (mounted) setState(() => _isRestoringDb = false);
      await _loadPreviousImportBackup();
      // 되돌리기 완료(성공·실패 공통)에서 Standalone 이면 최적화 재판단.
      if (mounted) {
        try {
          context.read<ReportProvider>().reevaluateDbOptimize();
        } catch (_) {}
      }
    }
  }

  Future<void> _restoreDb() async {
    if (isStagingBuild) {
      if (mounted) {
        showSrSnack(context, '시험 환경에서는 합성 자료만 사용합니다.');
      }
      return;
    }
    if (_blockedByRebuild('DB 복원을')) return;
    if (context.read<ReportProvider>().appMode != AppMode.standalone) {
      showSrSnack(context, '이 휴대폰에서 직접 사용하는 방식으로 바꾼 뒤 다시 시도해 주세요.');
      return;
    }

    if (_isRestoringDb) return;

    final result = await _pickDbFiles();

    if (result.isEmpty) return;

    try {
      _selectedBackupPath(result);
    } on BackupInputException catch (e) {
      await IosFileTransfer.releaseSelection(result);
      if (mounted) showSrSnack(context, e.toString(), kind: SrSnackKind.error);
      return;
    }
    const dialogMsg = '이 앱에서 만든 백업 파일 하나로 신고 자료를 되살려요.\n계속할까요?';

    if (!mounted) {
      await IosFileTransfer.releaseSelection(result);
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('DB 복원'),
        content: Text(dialogMsg),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            child: const Text('복원 시작'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) {
      await IosFileTransfer.releaseSelection(result);
      return;
    }

    setState(() => _isRestoringDb = true);

    try {
      final selectedPath = await _stagePickedDbFiles(result);
      if (selectedPath == null || selectedPath.isEmpty) return;

      // D178: 앱 형식 백업만 받는다. 카카오 확인을 묻기 전에 종류부터 거절한다
      // (교체 경로도 같은 거절을 다시 한다).
      if (await LocalDbService.detectDbKind(selectedPath) != 'mobile') {
        throw const BackupInputException();
      }
      // 복원·가져오기는 그 자리에서 새로 한 직접 확인의 일회용 티켓으로 진입한다.
      // 취소·실패면 진입하지 않는다. 206 세션 값을 대신 쓰지 않는다.
      final restoreTicket = await _verifyImportTicket(
        purpose: ImportPurpose.backupRestore,
        sourcePath: selectedPath,
      );
      if (restoreTicket == null || !mounted) {
        await IosFileTransfer.releaseSelection(result);
        return;
      }
      await PreparedDbImports.applying(
        selectedPath,
        () => LocalDbService.replaceFromBackupFiles([
          selectedPath,
        ], ticket: restoreTicket),
      );
      if (mounted) {
        await context.read<ReportProvider>().refreshAll();
        if (mounted) {
          showSrSnack(context, '백업을 복원했어요.', kind: SrSnackKind.success);
        }
      }
    } catch (e) {
      if (mounted) {
        showSrSnack(context, 'DB를 복원하지 못했어요: $e', kind: SrSnackKind.error);
      }
    } finally {
      if (mounted) setState(() => _isRestoringDb = false);
      await _loadPreviousImportBackup();
      // 복원 완료(성공·실패 공통)에서 Standalone 이면 최적화 재판단.
      if (mounted) {
        try {
          context.read<ReportProvider>().reevaluateDbOptimize();
        } catch (_) {}
      }
    }
  }

  Future<void> _openBugReport() async {
    final device = await _deviceInfo;
    if (!mounted) return;
    Uri bugReport({String? symptom}) => SupportLinks.bugReport(
      appVersion: _appVersion,
      buildNumber: _appBuildNumber,
      modeLabel: '',
      platformLabel: device.platform,
      osLabel: device.osLabel,
      deviceModel: device.model,
      symptom: symptom,
    );

    final summary = RecentFailureBuffer.summary();
    if (summary.isEmpty) {
      await _openSupportLink(bugReport());
      return;
    }

    final includeSummary = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('오류 요약을 함께 보낼까요?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '최근 발생한 오류의 단계와 코드 요약이에요. 아이디·차량번호·신고 내용은 들어 있지 않아요. 확인한 뒤 제보 양식을 열어 주세요.',
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 180),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Theme.of(ctx).colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: SingleChildScrollView(
                child: Text(
                  summary,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('취소'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('요약 없이 열기'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('요약 포함해서 열기'),
          ),
        ],
      ),
    );
    if (!mounted || includeSummary == null) return;
    await _openSupportLink(bugReport(symptom: includeSummary ? summary : null));
  }

  /// 도움·문의 카드 링크(버그 제보·기능 요청·사용 가이드). 양쪽 모드 공통.
  Future<void> _openSupportLink(Uri url) async {
    await openExternalOrCopy(context, url);
  }

  /// 공유 기록 파일에는 신고 내용이 들어 있어, 저장 전에 보내지 말라고 한 번 알린다.
  Future<void> _confirmSaveSharingRecords() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('공유 기록을 저장할까요?'),
        content: const Text(
          '이 파일에는 내 신고 내용과 공유 기록이 들어 있어요.\n'
          '다른 사람에게 보내거나 올리지 마세요. 문제를 확인할 때 운영자에게만 보내 주세요.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('저장'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _saveSharingRecords();
  }

  Future<void> _openOfficialSource() async {
    final url = Uri.parse(_officialSafetyReportUrl);
    await openExternalOrCopy(context, url);
  }

  String _themeModeDescription(AppThemeMode mode) {
    switch (mode) {
      case AppThemeMode.system:
        return '기기의 라이트/다크 설정을 따라갑니다.';
      case AppThemeMode.light:
        return '항상 밝은 테마로 표시합니다.';
      case AppThemeMode.dark:
        return '야간 환경에서 읽기 쉬운 다크 테마를 사용합니다.';
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final provider = context.watch<ReportProvider>();
    final mutedColor = cs.onSurfaceVariant;

    return Scaffold(
      appBar: AppBar(title: const Text('앱 설정')),
      // 마지막 항목이 3버튼 내비·가로 컷아웃 아래로 들어가지 않게(SQ-U26).
      body: SingleChildScrollView(
        padding: srPagePadding(context, const EdgeInsets.all(20)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 순서(SQ-U17): 연결·계정(맨 위 도움·문의 포함) → 데이터 관리 → 표시 → 목록·통계 기준 → 권한 → 정보(앱 정보·홈페이지).
            const _SettingsSectionHeader(
              key: ValueKey('settings-section-connection'),
              title: '연결·계정',
            ),
            // ── 도움·문의 카드 ─────────────────────────────
            // 버그 제보 위치를 사용자가 자주 찾지 못해(2026-09-24 제보) 설정 맨 위(연결 방식 카드 바로 아래)에 둔다.
            // 버그 제보는 이 카드 한 곳에만 있다(SQ-U17: 앱 정보 카드의 중복 버튼 제거).
            _SupportCard(
              onBugReport: _openBugReport,
              onFeatureRequest: () => _openSupportLink(
                SupportLinks.featureRequest(
                  appVersion: _appVersion,
                  buildNumber: _appBuildNumber,
                  modeLabel: '',
                  osLabel: '',
                ),
              ),
              onGuide: () =>
                  _openSupportLink(Uri.parse(SupportLinks.userGuide)),
              onDeleteGuide: () =>
                  _openSupportLink(Uri.parse(SupportLinks.deleteAccount)),
              onRateApp: () async {
                final messenger = ScaffoldMessenger.of(context);
                try {
                  await ReviewPromptService.openStoreListing();
                } catch (_) {
                  showSrSnackOn(
                    messenger,
                    'Play 스토어를 열지 못했어요.',
                    kind: SrSnackKind.error,
                  );
                }
              },
            ),
            // ── 안전신문고 계정 카드 ──────────────────────
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.account_circle_outlined, color: cs.primary),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '안전신문고 계정',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: cs.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _InfoRow(label: '아이디', value: provider.standaloneUsername),
                    _InfoRow(
                      label: '휴대폰번호',
                      value: provider.standalonePhoneNumber.isEmpty
                          ? '미설정'
                          : provider.standalonePhoneNumber,
                    ),
                    if (!provider.isStandaloneDemo) ...[
                      const SizedBox(height: 6),
                      const AuthStatusLine(),
                    ],
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.refresh, size: 18),
                        label: const Text('재로그인 / 휴대폰번호 갱신'),
                        onPressed: _showReloginDialog,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // 합성 자료만 쓰는 Demo 에는 커뮤니티 계정 연결이 필요 없다.
            if (!provider.isStandaloneDemo) ...[
              const SizedBox(height: 16),
              // 게이트·계정 클라이언트를 넘겨야 공유 동의(상태·철회)·업로드 연결 전환 섹션이 보인다.
              Builder(
                builder: (context) {
                  CommunityGate? gate;
                  try {
                    gate = Provider.of<CommunityGate>(context, listen: false);
                  } catch (_) {}
                  return Column(
                    children: [
                      SharingReconfirmationCard(
                        openOfficialLogin: _showReloginDialog,
                      ),
                      CommunityAccountCard(
                        gate: gate,
                        accountClient: gate?.accountClient,
                      ),
                      const AttestationIssueNotice(),
                    ],
                  );
                },
              ),
            ],
            const SizedBox(height: 24),
            const _SettingsSectionHeader(
              key: ValueKey('settings-section-data'),
              title: '데이터 관리',
            ),
            // ── 데이터베이스 관리 ──────────────────────────────
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.storage, color: cs.primary),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '데이터 관리',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: cs.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    // F8-6: 데모(합성 자료)에서는 서버 복원을 숨긴다. 데모 DB 에
                    // 주인을 채택한 뒤 서버 409 로 끝나는 경로를 열지 않는다.
                    if (provider.appMode == AppMode.standalone &&
                        !provider.isStandaloneDemo) ...[
                      Text(
                        '서버 백업에서 복원',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '서버에 보관된 신고를 이 휴대폰으로 가져와요',
                        style: TextStyle(
                          fontSize: 12,
                          color: mutedColor,
                          height: 1.5,
                        ),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.tonalIcon(
                          key: const ValueKey('settings-server-restore'),
                          icon: const Icon(Icons.cloud_download, size: 18),
                          label: const Text('서버 백업에서 복원'),
                          onPressed: !_isRestoringDb && !_isBackingUpDb
                              ? () async {
                                  await runExistingPhoneRestore(
                                    context,
                                    provider: provider,
                                  );
                                  // F7: 덮어쓰기 직후 「직전 DB 로 되돌리기」 버튼이
                                  // 바로 보이도록 사본 목록을 다시 읽는다.
                                  if (mounted) {
                                    await _loadPreviousImportBackup();
                                  }
                                }
                              : null,
                        ),
                      ),
                      const SizedBox(height: 14),
                    ],
                    // D-06: 하단 '파일' 탭이 이곳으로 이동했다(기능·화면은 그대로).
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.tonalIcon(
                        icon: const Icon(Icons.folder_open, size: 18),
                        label: const Text('파일 관리 (내보낸 파일 · Excel)'),
                        onPressed: () => AppRoutes.openFiles(context),
                      ),
                    ),
                    // 원본 응답 폴더(명세 4절): 기존 파일 탐색기를
                    // `mysafetyreport/raw_details` 에서 연다.
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.data_object, size: 18),
                        label: const Text('원본 응답 폴더'),
                        onPressed: () => AppRoutes.openRawDetails(context),
                      ),
                    ),
                    const SizedBox(height: 14),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.save_alt, size: 18),
                        label: const Text('공유 기록 저장'),
                        onPressed: _isBackingUpDb
                            ? null
                            : _confirmSaveSharingRecords,
                      ),
                    ),
                    const Text(
                      '공유 문제를 확인할 때 쓰는 파일이에요. 신고 내용과 공유 기록이 들어 있어요. DB 복원에는 쓰지 않아요.',
                      style: TextStyle(fontSize: 12, height: 1.5),
                    ),
                    const SizedBox(height: 14),
                    Text(
                      '예전에 저장해 둔 백업 파일(.db)이 있으면 아래에서 복원할 수 있어요.',
                      style: TextStyle(
                        fontSize: 12,
                        color: mutedColor,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: _isRestoringDb
                          ? const Center(
                              child: Padding(
                                padding: EdgeInsets.all(8),
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            )
                          : OutlinedButton.icon(
                              icon: const Icon(Icons.upload, size: 18),
                              label: const Text('DB 복원 (업로드)'),
                              onPressed: _restoreDb,
                            ),
                    ),
                    if (_previousImportBackup != null && !_isRestoringDb) ...[
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: TextButton.icon(
                          icon: const Icon(Icons.history, size: 18),
                          label: const Text('직전 DB 로 되돌리기'),
                          onPressed: _revertToPreviousDb,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 24),
            const _SettingsSectionHeader(
              key: ValueKey('settings-section-display'),
              title: '표시',
            ),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.dark_mode_outlined, color: cs.primary),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '화면 테마',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: cs.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    // 라디오 3줄 + 설명 상자 대신 3칸 세그먼트 한 줄(SQ-U17).
                    SegmentedButton<AppThemeMode>(
                      key: const ValueKey('settings-theme-mode'),
                      showSelectedIcon: false,
                      segments: const [
                        ButtonSegment(
                          value: AppThemeMode.system,
                          label: Text('시스템'),
                          tooltip: '시스템 설정 사용',
                        ),
                        ButtonSegment(
                          value: AppThemeMode.light,
                          label: Text('라이트'),
                          tooltip: '라이트 모드',
                        ),
                        ButtonSegment(
                          value: AppThemeMode.dark,
                          label: Text('다크'),
                          tooltip: '다크 모드',
                        ),
                      ],
                      selected: {provider.themeMode},
                      onSelectionChanged: (value) => context
                          .read<ReportProvider>()
                          .setThemeMode(value.first),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _themeModeDescription(provider.themeMode),
                      style: TextStyle(color: mutedColor, fontSize: 12),
                    ),
                    const Divider(height: 24),
                    SwitchListTile(
                      key: const ValueKey('settings-map-address-labels'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('지도 주소 라벨 표시'),
                      subtitle: const Text('지도 숫자 아래의 짧은 주소를 표시합니다.'),
                      value: provider.showMapAddressLabels,
                      onChanged: provider.setShowMapAddressLabels,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 24),
            const _SettingsSectionHeader(
              key: ValueKey('settings-section-list-basis'),
              title: '목록·통계 기준',
            ),
            // ── 목록·통계 기준 카드 (양쪽 모드 공통, 옛 이름 "기타 데이터 필터 세팅") ──────
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.filter_list, color: cs.primary),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '목록·통계 기준',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: cs.primary,
                            ),
                          ),
                        ),
                        if (_filterLoading) ...[
                          const SizedBox(width: 8),
                          const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '신고 목록·대시보드·통계에 함께 적용돼요. 바꾸면 데이터가 바로 갱신돼요.',
                      style: TextStyle(color: mutedColor, fontSize: 12),
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        '취하 데이터 숨기기',
                        style: TextStyle(fontSize: 14),
                      ),
                      subtitle: const Text(
                        '처리상태가 취하인 신고를 목록에서 제외합니다.',
                        style: TextStyle(fontSize: 12),
                      ),
                      value: _excludeWithdraw,
                      onChanged: _filterLoading
                          ? null
                          : (v) {
                              _toggleFilter('exclude_withdraw', v);
                            },
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        '중복 신고 대표건만 반영',
                        style: TextStyle(fontSize: 14),
                      ),
                      subtitle: const Text(
                        '신고 조회, 차량·주소 검색, 대시보드, 통계에서 중복 신고를 대표 신고 1건으로 묶어 셉니다.\n끄면 중복 신고도 모두 따로 셉니다. 검토가 필요한 중복 묶음은 항상 신고를 전부 보여줍니다.',
                        style: TextStyle(fontSize: 12),
                      ),
                      value: _useRepresentativeRecords,
                      onChanged: _filterLoading
                          ? null
                          : (v) {
                              _toggleFilter('use_representative_records', v);
                            },
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 24),
            const _SettingsSectionHeader(
              key: ValueKey('settings-section-permissions'),
              title: '권한',
            ),
            const NotificationSourcesCard(),
            const SizedBox(height: 16),
            Card(
              child: InkWell(
                borderRadius: BorderRadius.circular(SrRadius.lg),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const PermissionScreen()),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Row(
                    children: [
                      Icon(Icons.security, color: cs.primary),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '권한 설정',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                color: cs.primary,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '알림 접근, 배터리 최적화 제외, 백그라운드 서비스 등 권한을 관리합니다.',
                              style: TextStyle(color: mutedColor, fontSize: 13),
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.chevron_right, color: mutedColor),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 24),
            const _SettingsSectionHeader(
              key: ValueKey('settings-section-about'),
              title: '정보',
            ),
            // ── 앱 정보 카드 ──────────────────────────────
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.info_outline, color: cs.primary),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '앱 정보',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: cs.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    PlayVersionRow(version: _appVersion),
                    _InfoRow(
                      label: '빌드 번호',
                      value: _appBuildNumber.isEmpty ? '...' : _appBuildNumber,
                    ),
                    _InfoRow(
                      label: '플랫폼',
                      value: SupportDeviceInfo.platformLabel(),
                    ),
                    const _InfoRow(label: '공식 출처', value: '안전신문고'),
                    const SizedBox(height: 6),
                    SelectableText(
                      _officialSafetyReportUrl,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.4,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.open_in_browser, size: 18),
                        label: const Text('안전신문고 공식 사이트 열기'),
                        onPressed: _openOfficialSource,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: cs.secondaryContainer.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(SrRadius.lg),
                        border: Border.all(
                          color: cs.secondary.withValues(alpha: 0.22),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '이 앱은 안전신문고의 공식 앱이 아니며 행정안전부 또는 정부기관을 대표하지 않습니다.',
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.45,
                              color: cs.onSurface,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '안전신문고 데이터를 사용자의 편의를 위해 조회·정리해 보여주는 비공식 도구입니다.',
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.45,
                              color: cs.onSurface,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '원문 확인과 실제 민원 처리는 안전신문고 공식 서비스에서 진행해 주세요.',
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.45,
                              color: cs.onSurface,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '※ 인터넷 연결은 따로 권한을 허용하지 않아도 쓸 수 있어요.',
                      style: TextStyle(
                        fontSize: SrFontSize.caption,
                        color: mutedColor,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.language, size: 18),
                label: const Text('홈페이지 바로가기'),
                onPressed: () async {
                  await openExternalOrCopy(
                    context,
                    Uri.parse(SupportLinks.userGuide),
                  );
                },
              ),
            ),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;
  const _InfoRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 80,
            child: Text(
              label,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 13,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}

/// 설정 묶음 머리(SQ-U17). 모든 묶음이 같은 모양·색을 쓴다.
class _SettingsSectionHeader extends StatelessWidget {
  const _SettingsSectionHeader({super.key, required this.title});

  final String title;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 4, bottom: 8),
    child: Semantics(
      header: true,
      child: Text(
        title,
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
          fontWeight: FontWeight.w700,
          color: context.sr.textSecondary,
        ),
      ),
    ),
  );
}

/// 설정 맨 위 도움·문의 카드. 버그 제보는 설정에서 이 카드 한 곳에만 있다(2026-09-24 결정, SQ-U17).
class _SupportCard extends StatelessWidget {
  final VoidCallback onBugReport;
  final VoidCallback onFeatureRequest;
  final VoidCallback onGuide;
  final VoidCallback onDeleteGuide;
  final VoidCallback onRateApp;

  const _SupportCard({
    required this.onBugReport,
    required this.onFeatureRequest,
    required this.onGuide,
    required this.onDeleteGuide,
    required this.onRateApp,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.support_agent, color: cs.primary),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '도움·문의',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: cs.primary,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '앱이 이상하게 동작하면 알려 주세요. 앱 버전, 기기 정보와 최근 오류 요약이 미리 적힌 제보 양식이 열려요.',
              style: TextStyle(fontSize: 13, height: 1.45, color: cs.onSurface),
            ),
            const SizedBox(height: 4),
            Text(
              'GitHub 계정이 필요하고, 제보는 공개됩니다. 아이디·차량번호 같은 개인정보는 적지 마세요.',
              style: TextStyle(
                fontSize: 12,
                height: 1.45,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              icon: const Icon(Icons.bug_report_outlined),
              label: const Text('버그 제보하기'),
              onPressed: onBugReport,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.lightbulb_outline, size: 18),
                    label: const Text('기능 요청'),
                    onPressed: onFeatureRequest,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.menu_book_outlined, size: 18),
                    label: const Text('사용 가이드'),
                    onPressed: onGuide,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: const Icon(Icons.star_outline, size: 18),
              label: const Text('Play 스토어에서 평가하기'),
              onPressed: onRateApp,
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: const Icon(Icons.delete_outline, size: 18),
              label: const Text('계정·자료 삭제 안내'),
              onPressed: onDeleteGuide,
            ),
            const SizedBox(height: 4),
            Text(
              '카카오 연결 끊기로 공유한 자료와 계정이 삭제됩니다.',
              style: TextStyle(
                fontSize: 12,
                height: 1.45,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
