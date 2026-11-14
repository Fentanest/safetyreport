import '../services/app_storage_scope.dart';
import '../services/local_owner/local_owner_identity.dart';
import '../community/community_store.dart';
import '../services/db_export_location.dart';
import '../services/file_storage.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:http/http.dart' as http;

import '../models/app_mode.dart';
import '../models/app_theme_mode.dart';
import '../providers/report_provider.dart';
import '../services/api_service.dart';
import '../services/local_db_service.dart';
import '../services/local_owner/direct_kakao_owner.dart';
import '../services/db_failure.dart';
import '../widgets/official_account_reset_dialog.dart';
import '../services/pending_db_import_action.dart';
import '../services/prepared_db_imports.dart';
import '../services/permission_service.dart';
import '../services/server_connection_service.dart';
import '../services/server_contract.dart';
import '../services/standalone_auth_service.dart';
import '../services/review_prompt_service.dart';
import '../services/support_links.dart';
import 'permission_screen.dart';

import 'package:file_picker/file_picker.dart';

import '../services/ios_file_transfer.dart';

import '../navigation/app_routes.dart';
import '../widgets/auth_status_notice.dart';
import '../community/gate/community_gate.dart';
import '../community/rebuild/standalone_rebuild_runner.dart';
import '../widgets/community_account_card.dart';
import '../widgets/community_server_account_card.dart';
import '../widgets/dispose_on_unmount.dart';
import '../widgets/play_version_row.dart';
import '../widgets/notification_sources_card.dart';
import '../widgets/attestation_issue_notice.dart';
import '../widgets/sr_page_padding.dart';
import '../server_palette.dart';
import '../widgets/status_badge.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';
import '../widgets/external_link.dart';
import '../widgets/sr_snack_bar.dart';

const _officialSafetyReportUrl = 'https://www.safetyreport.go.kr/';

class SettingsScreen extends StatefulWidget {
  /// 대시보드 '재로그인 필요' 경고에서 열 때 true — 화면이 뜨면 바로 재로그인 창을 연다(Standalone).
  final bool openReloginOnStart;

  /// 공지의 "지금 바꾸기"(`open_mode_switch`)로 열 때 true — 화면이 뜨면 바로 모드 변경 흐름을 연다.
  final bool openModeSwitchOnStart;

  /// 직접 카카오 주인 확인. 복원·가져오기 진입 직전에 `verify()`로 새 결과를 받는다
  /// (저장해 둔 번호로 대신하지 않는다). OWNER 갈래의 인자가 나오면 그 결과를
  /// 넘긴다. 시험에서는 가짜를 넣는다.
  final LocalOwnerIdentity? localOwnerIdentity;

  const SettingsScreen({
    super.key,
    this.openReloginOnStart = false,
    this.openModeSwitchOnStart = false,
    this.localOwnerIdentity,
  });

  /// 테스트에서 실제 직접 확인 대신 쓰는 가짜. null 이면 [localOwnerIdentity].
  @visibleForTesting
  static LocalOwnerIdentity? localOwnerOverride;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _urlController = TextEditingController();
  final _apiController = TextEditingController();
  bool _obscureKey = true;
  bool _testing = false;

  /// "저장" 진행 중(연결 확인 → setConfig). 두 번 실행·연결 테스트와 겹침을 막는다(SQ-B08).
  bool _saving = false;
  _TestResult? _testResult;
  bool _wsRunning = false;
  bool _wsToggling = false;
  bool _isBackingUpDb = false;

  /// Client DB 백업 다운로드 진행(받은 바이트, 전체 — 모르면 null)과 취소. 받는 중이 아니면 null.
  final ValueNotifier<(int, int?)> _dbDownloadProgress = ValueNotifier((
    0,
    null,
  ));
  DownloadCancel? _dbDownloadCancel;
  bool _isRestoringDb = false;

  // 기타 데이터 필터 세팅
  bool _excludeWithdraw = true;
  bool _useRepresentativeRecords = true;
  bool _autoExportExcel = true;
  bool _autoExportSheet = false;
  bool _filterLoading = false;
  int _filterReadGeneration = 0;

  // 앱 버전
  String _appVersion = '';
  String _appBuildNumber = '';
  String _deviceModel = '';
  String _androidRelease = '';

  // 서버 버전
  String? _serverVersion;
  String? _serverVersionStatus; // up_to_date / outdated / unknown
  bool _serverVersionLoading = false;

  @override
  void initState() {
    super.initState();
    final provider = context.read<ReportProvider>();
    _urlController.text = provider.baseUrl;
    _apiController.text = provider.apiKey;
    _checkWsStatus();
    _loadFilterSettings();
    _loadServerVersion();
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
    _loadDeviceModel();
    if (widget.openReloginOnStart && provider.appMode == AppMode.standalone) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showReloginDialog();
      });
    }
    if (widget.openModeSwitchOnStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_confirmModeReset());
      });
    }
  }

  Future<void> _loadServerVersion() async {
    final p = context.read<ReportProvider>();
    if (p.baseUrl.isEmpty) return;
    setState(() => _serverVersionLoading = true);
    try {
      final info = await ServerConnectionService.fetchVersionInfo(
        baseUrl: p.baseUrl,
        apiKey: p.apiKey,
      );
      if (!mounted) return;
      setState(() {
        _serverVersion = info.version;
        _serverVersionStatus = info.status;
      });
    } finally {
      if (mounted) setState(() => _serverVersionLoading = false);
    }
  }

  ApiService? _buildApi() {
    final p = context.read<ReportProvider>();
    if (p.baseUrl.isEmpty) return null;
    return ApiService(baseUrl: p.baseUrl, apiKey: p.apiKey);
  }

  Future<void> _loadFilterSettings() async {
    final generation = ++_filterReadGeneration;
    final p = context.read<ReportProvider>();
    final sourceEpoch = p.accountConfigEpoch;
    // standalone 모드: SharedPreferences 기반 필터값 로드 (provider가 보유)
    if (p.appMode == AppMode.standalone) {
      if (mounted &&
          generation == _filterReadGeneration &&
          sourceEpoch == p.accountConfigEpoch) {
        setState(() {
          _excludeWithdraw = p.excludeWithdraw;
          _useRepresentativeRecords = p.useRepresentativeRecords;
          // 자동 Excel/Sheet 내보내기는 서버 기능이므로 standalone에서는 비활성
          _autoExportExcel = false;
          _autoExportSheet = false;
        });
      }
      return;
    }
    final api = _buildApi();
    if (api == null) return;
    try {
      final cfg = await api.getAppConfig();
      if (mounted &&
          generation == _filterReadGeneration &&
          sourceEpoch == p.accountConfigEpoch) {
        setState(() {
          _excludeWithdraw = cfg['exclude_withdraw'] as bool? ?? true;
          _useRepresentativeRecords =
              cfg['use_representative_records'] as bool? ?? true;
          _autoExportExcel = cfg['auto_export_excel'] as bool? ?? true;
          _autoExportSheet = cfg['auto_export_sheet'] as bool? ?? false;
        });
      }
    } catch (_) {}
  }

  Future<void> _toggleFilter(String key, bool value) async {
    if (_filterLoading) return;
    // 초기 조회의 늦은 응답이 방금 저장한 값을 되돌리지 않게 한다.
    _filterReadGeneration++;
    setState(() => _filterLoading = true);
    final p = context.read<ReportProvider>();
    final mode = p.appMode;
    final baseUrl = p.baseUrl;
    final apiKey = p.apiKey;
    final username = p.standaloneUsername;
    final demo = p.isStandaloneDemo;
    final sourceEpoch = p.accountConfigEpoch;
    bool sameSource() =>
        p.appMode == mode &&
        p.baseUrl == baseUrl &&
        p.apiKey == apiKey &&
        p.standaloneUsername == username &&
        p.isStandaloneDemo == demo &&
        p.accountConfigEpoch == sourceEpoch;
    try {
      if (mode == AppMode.standalone) {
        if (key == 'exclude_withdraw') {
          await p.setStandaloneFilter(excludeWithdraw: value);
        } else if (key == 'use_representative_records') {
          await p.setStandaloneFilter(useRepresentativeRecords: value);
        }
      } else {
        final api = _buildApi();
        if (api == null) throw StateError('서버 연결 정보가 없습니다.');
        await api.updateSettings({key: value});
      }
      if (!mounted || !sameSource()) return;
      setState(() => _setFilterValue(key, value));
      if (mode == AppMode.server) {
        unawaited(p.refreshAll());
      }
    } catch (_) {
      if (!mounted || !sameSource()) return;
      if (mode == AppMode.standalone) {
        // 저장 이후 목록 갱신이 실패한 경우에도 Provider의 확정값과 일치시킨다.
        setState(() {
          _excludeWithdraw = p.excludeWithdraw;
          _useRepresentativeRecords = p.useRepresentativeRecords;
        });
      }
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
      case 'auto_export_excel':
        _autoExportExcel = value;
      case 'auto_export_sheet':
        _autoExportSheet = value;
    }
  }

  Future<void> _checkWsStatus() async {
    final running = await PermissionService.isWsServiceRunning();
    if (mounted) setState(() => _wsRunning = running);
  }

  Future<void> _toggleWsService() async {
    setState(() => _wsToggling = true);
    if (_wsRunning) {
      await PermissionService.stopWsService();
    } else {
      await PermissionService.startWsService();
    }
    await Future.delayed(const Duration(seconds: 1));
    if (!mounted) return;
    await _checkWsStatus();
    if (!mounted) return;
    setState(() => _wsToggling = false);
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
    _dbDownloadCancel?.cancel();
    _dbDownloadProgress.dispose();
    _dbKeyProvider?.removeListener(_onDbTargetMaybeChanged);
    _urlController.dispose();
    _apiController.dispose();
    super.dispose();
  }

  Future<void> _testConnection() async {
    if (_testing || _saving) return;
    final url = _urlController.text.trim();
    final key = _apiController.text.trim();
    if (url.isEmpty || key.isEmpty) {
      setState(() {
        _testResult = _TestResult.error('URL과 API 키를 모두 입력해주세요.');
      });
      return;
    }

    setState(() {
      _testing = true;
      _testResult = null;
    });

    final cleanUrl = ServerContract.normalizeBaseUrl(url);

    try {
      final compatibility = await ServerConnectionService.checkVersion(
        baseUrl: cleanUrl,
        apiKey: key,
      );
      if (!mounted) return;
      if (!compatibility.isOk) {
        setState(
          () => _testResult = _TestResult.error(
            compatibility.message ?? '앱 정보를 확인하지 못했어요.',
          ),
        );
        return;
      }
      final response = await http
          .get(
            ServerContract.apiUri(cleanUrl, ServerContract.summaryPath),
            headers: ServerContract.apiHeaders(key),
          )
          .timeout(const Duration(seconds: 10));
      if (!mounted) return;

      final status = response.statusCode;
      String body = response.body;
      if (body.length > 300) body = '${body.substring(0, 300)}...';

      if (status == 200) {
        try {
          final json = jsonDecode(response.body);
          final total = json['data']?['total'] ?? '?';
          setState(() {
            _testResult = _TestResult.success('연결됐어요. 총 $total건을 불러왔어요.');
          });
        } catch (_) {
          setState(() {
            _testResult = _TestResult.warn(
              '서버 응답을 읽지 못했어요. (상태 $status)\n응답: $body',
            );
          });
        }
      } else if (status == 401) {
        setState(() {
          _testResult = _TestResult.error(
            '연결 정보가 맞지 않아요. (401)\n연결 정보를 다시 확인해 주세요.\n응답: $body',
          );
        });
      } else if (status == 302 || (status == 200 && body.contains('<html'))) {
        setState(() {
          _testResult = _TestResult.error(
            '연결한 곳이 로그인 화면으로 넘겼어요. ($status)\n연결 주소를 다시 확인해 주세요.\n응답: $body',
          );
        });
      } else {
        setState(() {
          _testResult = _TestResult.warn('예상하지 못한 응답이 왔어요: $status\n$body');
        });
      }
    } on Exception catch (e) {
      if (!mounted) return;
      setState(() {
        _testResult = _TestResult.error('연결하지 못했어요: $e');
      });
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _save() async {
    if (_saving || _testing) return;
    final url = _urlController.text.trim();
    final key = _apiController.text.trim();
    if (url.isEmpty || key.isEmpty) {
      showSrSnack(context, '모든 칸을 입력해 주세요.');
      return;
    }
    setState(() {
      _saving = true;
      _testing = true;
    });
    try {
      ServerConnectionResult result;
      try {
        result = await ServerConnectionService.testConnection(
          baseUrl: url,
          apiKey: key,
        );
      } catch (e) {
        if (mounted) {
          setState(() => _testResult = _TestResult.error('서버에 연결하지 못했어요: $e'));
        }
        return;
      } finally {
        if (mounted) setState(() => _testing = false);
      }
      if (!mounted) return;
      if (!result.isOk) {
        setState(
          () => _testResult = _TestResult.error(
            result.message ?? '서버에 연결하지 못했어요.',
          ),
        );
        return;
      }
      final provider = context.read<ReportProvider>();
      await provider.setConfig(result.normalizedUrl, key);
      if (mounted) unawaited(_loadFilterSettings());
      // 설정 변경 후 모든 데이터 새로고침(서버 기능 목록 포함 — setConfig 가 이전 서버 것을 비웠다)
      unawaited(provider.refreshAll());
      if (mounted) {
        showSrSnack(
          context,
          '설정을 저장했어요. 데이터를 불러오는 중...',
          kind: SrSnackKind.success,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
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
          builder: (ctx, setDlg) => AlertDialog(
            title: const Text('안전신문고 재로그인'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: usernameCtrl,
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
                  decoration: const InputDecoration(
                    labelText: '휴대폰번호',
                    helperText: '별점 사유 조회에 사용됩니다.',
                    helperMaxLines: 2,
                    prefixIcon: Icon(Icons.phone_outlined),
                  ),
                  keyboardType: TextInputType.phone,
                  autocorrect: false,
                ),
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
              ],
            ),
            actions: [
              TextButton(
                onPressed: loggingIn ? null : () => Navigator.pop(ctx),
                child: const Text('취소'),
              ),
              FilledButton(
                onPressed: loggingIn
                    ? null
                    : () async {
                        setDlg(() {
                          loggingIn = true;
                          err = null;
                        });
                        try {
                          final username = usernameCtrl.text.trim();
                          final rawPhone = phoneCtrl.text.trim();
                          final phone = rawPhone.replaceAll(
                            RegExp(r'[^0-9]'),
                            '',
                          );
                          final isDemoLogin =
                              LocalDbService.isPlayReviewDemoLogin(
                                username: username,
                                password: passwordCtrl.text,
                                rawPhone: rawPhone,
                              );
                          if (!isDemoLogin && phone.isEmpty) {
                            throw Exception('휴대폰번호를 입력해주세요.');
                          }
                          if (isDemoLogin) {
                            await LocalDbService.seedPlayReviewDemo();
                          } else {
                            await StandaloneAuthService.login(
                              username,
                              passwordCtrl.text,
                            );
                          }
                          if (ctx.mounted) {
                            await ctx
                                .read<ReportProvider>()
                                .setStandaloneConfig(
                                  username,
                                  phoneNumber: isDemoLogin
                                      ? (rawPhone.isEmpty
                                            ? LocalDbService.playReviewDemoPhone
                                            : rawPhone)
                                      : phone,
                                  isDemoMode: isDemoLogin,
                                  confirmAccountReset: () =>
                                      confirmOfficialAccountReset(ctx),
                                );
                            if (!ctx.mounted || !mounted) return;
                            Navigator.pop(ctx);
                            showSrSnack(
                              context,
                              isDemoLogin ? '데모 모드로 바꿨어요' : '다시 로그인했어요',
                              kind: SrSnackKind.success,
                            );
                          }
                        } catch (e, st) {
                          if (isDbFailure(e)) {
                            await DbFailureDiagnostics.record(
                              e,
                              st,
                              stage: DbFailureStage.relogin,
                              dbPath: LocalDbService.getDbPath,
                            );
                          }
                          if (!ctx.mounted) return;
                          setDlg(() {
                            err = describeLoginFailure(e);
                            loggingIn = false;
                          });
                        }
                      },
                child: loggingIn
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Theme.of(ctx).colorScheme.onPrimary,
                        ),
                      )
                    : const Text('로그인'),
              ),
            ],
          ),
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

  Future<void> _backupDb({bool sharingRecords = false}) async {
    if (_isBackingUpDb) return;
    if (_blockedByRebuild('DB 백업을')) return;
    setState(() => _isBackingUpDb = true);

    File? staged;
    try {
      if (!await ExportStorageAccess.ensure(context: context) || !mounted) {
        return;
      }
      final p = context.read<ReportProvider>();
      final isStandalone = p.appMode == AppMode.standalone;

      final fileName =
          '${sharingRecords ? 'sharing_records' : 'backup_data'}_${DateTime.now().millisecondsSinceEpoch}.db';
      final targetFile = await DbExportLocation.stage(fileName);
      staged = targetFile;

      if (sharingRecords) {
        await (await CommunityStore.open()).exportDiagnostics(targetFile.path);
      } else if (isStandalone) {
        await LocalDbService.exportBackup(targetFile.path);
      } else {
        final api = ApiService(baseUrl: p.baseUrl, apiKey: p.apiKey);
        // 화면이 닫혔으면 받지 않는다(dispose 가 취소할 수 없는 다운로드가 남는다).
        if (!mounted) return;
        final cancel = DownloadCancel();
        _dbDownloadProgress.value = (0, null);
        setState(() => _dbDownloadCancel = cancel);
        await api.downloadDbToFile(
          targetFile.path,
          cancel: cancel,
          onProgress: (received, total) {
            if (mounted) _dbDownloadProgress.value = (received, total);
          },
        );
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
    } on DownloadCancelled {
      if (mounted) {
        showSrSnack(context, 'DB 백업을 취소했어요.');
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
      _dbDownloadCancel = null;
      if (mounted) setState(() => _isBackingUpDb = false);
    }
  }

  bool _isPrimaryDbFileName(String name) {
    final lower = name.toLowerCase();
    return lower.endsWith('.db') &&
        !lower.endsWith('.db-wal') &&
        !lower.endsWith('.db-shm');
  }

  Future<List<PlatformFile>> _pickDbFiles() async {
    if (!Platform.isIOS) return FilePicker.pickFiles(type: FileType.any);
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
    final files = result.where((file) => file.path != null).toList();
    if (files.isEmpty) return null;

    PlatformFile? mainDb;
    for (final file in files) {
      if (_isPrimaryDbFileName(file.name)) {
        mainDb = file;
        break;
      }
    }
    if (mainDb == null || mainDb.path == null) {
      throw Exception('.db 파일도 함께 선택해 주세요.');
    }

    final stageDir = await PrivateFiles.preparedImportsDirectory();
    final stagedDbPath =
        '${stageDir.path}/picked_db_${DateTime.now().microsecondsSinceEpoch}.db';
    try {
      await DatabaseFiles.copy(File(mainDb.path!), File(stagedDbPath));

      final walName = '${mainDb.name}-wal'.toLowerCase();
      final shmName = '${mainDb.name}-shm'.toLowerCase();

      for (final file in files) {
        final path = file.path;
        if (path == null) continue;
        final lowerName = file.name.toLowerCase();
        if (lowerName == walName) {
          await DatabaseFiles.copy(File(path), File('$stagedDbPath-wal'));
        } else if (lowerName == shmName) {
          await DatabaseFiles.copy(File(path), File('$stagedDbPath-shm'));
        }
      }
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
    final identity =
        widget.localOwnerIdentity ??
        SettingsScreen.localOwnerOverride ??
        DirectKakaoOwner.instance;
    ImportOwnerTicket? ticket;
    try {
      ticket = await identity.verifyForImport(
        purpose: purpose,
        sourcePath: sourcePath,
      );
    } on LocalOwnerFailure catch (e) {
      if (mounted) {
        showSrSnack(
          context,
          e.kind == LocalOwnerFailureKind.network
              ? '카카오에 연결하지 못했어요. 다시 시도해 주세요.'
              : '자료 주인을 확인하지 못했어요. 다시 시도해 주세요.',
          kind: SrSnackKind.error,
        );
      }
      return null;
    }
    if (ticket == null && mounted) {
      showSrSnack(context, '카카오 로그인을 취소했어요. 자료 주인을 확인해야 복원할 수 있어요.');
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
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('시험 환경에서는 합성 자료만 사용합니다.')));
      }
      return;
    }
    if (_blockedByRebuild('DB 복원을')) return;
    final p = context.read<ReportProvider>();
    final isStandalone = p.appMode == AppMode.standalone;

    if (_isRestoringDb) return;

    final result = await _pickDbFiles();

    if (result.isEmpty) return;

    final dialogMsg = isStandalone
        ? '선택한 .db 파일의 형식을 자동으로 확인해요.\n'
              '이 앱에서 만든 백업 파일을 골라 주세요. 신고 자료를 그대로 되살려요.\n'
              '${Platform.isIOS ? '이 앱에서 백업해 만든 파일 하나만 선택해 주세요. 백업과 함께 쓰는 다른 자료가 있거나 사용 중인 파일은 가져오지 않아요.' : '같은 폴더에 -wal/-shm 파일이 있으면 함께 반영해요.'}\n'
              '계속할까요?'
        : '서버의 DB가 선택한 파일로 바뀌어요. (서버 DB와 앱 백업 모두 쓸 수 있어요)\n'
              '서버는 기존 DB를 자동으로 백업해요.\n계속할까요?';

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

      if (isStandalone) {
        final kind = await LocalDbService.detectDbKind(selectedPath);
        if (kind != 'server' && kind != 'mobile') {
          throw Exception('쓸 수 없는 파일이에요. 이 앱에서 만든 백업(.db) 파일을 골라 주세요.');
        }
        // 복원·가져오기는 그 자리에서 새로 한 직접 확인의 일회용 티켓으로 진입한다.
        // 취소·실패면 진입하지 않는다. 206 세션 값을 대신 쓰지 않는다.
        final restoreTicket = await _verifyImportTicket(
          purpose: kind == 'server'
              ? ImportPurpose.serverImport
              : ImportPurpose.backupRestore,
          sourcePath: selectedPath,
        );
        if (restoreTicket == null || !mounted) {
          await IosFileTransfer.releaseSelection(result);
          return;
        }
        if (kind == 'server') {
          await LocalDbService.importFromServerDb(
            selectedPath,
            ticket: restoreTicket,
          );
        } else {
          await LocalDbService.replaceFromBackup(
            selectedPath,
            ticket: restoreTicket,
          );
        }

        if (mounted) {
          await context.read<ReportProvider>().refreshAll();
          if (!mounted) return;
          showSrSnack(
            context,
            kind == 'server' ? '백업 파일의 신고 자료를 복원했어요.' : '앱 백업을 복원했어요.',
            kind: SrSnackKind.success,
          );
        }
      } else {
        // Client: 서버에 업로드 → 서버가 자동 감지/변환
        final api = ApiService(baseUrl: p.baseUrl, apiKey: p.apiKey);
        final res = await api.uploadDb(selectedPath);
        if (mounted) {
          final kind = res['kind'] as String? ?? '';
          final imported = res['imported'];
          showSrSnack(
            context,
            '서버 DB를 복원했어요 (${kind == 'mobile' ? '앱 백업을 서버 형식으로 변환' : '서버 DB'}, $imported건)',
            kind: SrSnackKind.success,
          );
        }
      }
      return; // 아래 standalone 전용 블록 스킵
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

  // ── 모드 변경 ─────────────────────────────────────────────────
  // Standalone → Client: 현재 모바일 DB 자동 백업 후 reset.
  // Client → Standalone: 3-way 선택 (서버 DB 변환 / 백업 파일 선택 / 처음부터).

  /// Documents/mysafetyreport (없으면 Download/mysafetyreport) 디렉토리 보장.

  Future<void> _confirmModeReset() async {
    if (_blockedByRebuild('모드를 전환')) return;
    final p = context.read<ReportProvider>();
    final isStandalone = p.appMode == AppMode.standalone;
    if (isStandalone) {
      // 모바일 일원화(2026-10-24): PC 버전 서비스 종료로 Client 전환을 열지 않는다(코드는 남겨 둔다).
      showSrSnack(context, '서버 연결 방식은 서비스가 끝나서 바꿀 수 없어요.');
      return;
    } else {
      await _confirmServerToStandalone();
    }
  }

  /// Standalone → Client: 현재 standalone DB 를 자동 백업 후 reset.
  // 모바일 일원화(2026-10-24): 진입만 막고 코드는 이번에 지우지 않는다(사용자 결정).
  // ignore: unused_element
  Future<void> _confirmStandaloneToServer() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('서버에 연결해 쓰기로 바꾸기'),
        content: const Text(
          '지금 이 휴대폰의 DB를 자동으로 백업한 뒤 서버에 연결해 쓰는 방식으로 바꿔요.\n'
          '백업 위치: Documents/mysafetyreport/\n'
          '저장하지 못하면 다른 위치를 고를 수 있어요.\n\n'
          '계속할까요?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('전환'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    String? backupPath;
    try {
      final fileName =
          'standalone_backup_${DateTime.now().millisecondsSinceEpoch}.db';
      final target = await DbExportLocation.stage(fileName);
      final srcPath = await LocalDbService.getDbPath();
      if (File(srcPath).existsSync()) {
        await LocalDbService.closeDb();
        try {
          await LocalDbService.exportBackup(target.path);
          if (!mounted) return;
          final saved = await DbExportLocation.publish(
            target,
            context: context,
          );
          if (saved == null) return;
          backupPath = '${saved.location}/${saved.filename}';
        } finally {
          await PrivateFiles.remove(target);
        }
      }
    } catch (e) {
      // 백업 실패해도 모드 전환 자체는 진행 (사용자가 명시 요청)
      if (mounted) {
        showSrSnack(
          context,
          '백업하지 못했어요 (모드 전환은 계속해요): $e',
          kind: SrSnackKind.error,
        );
      }
    }

    if (!mounted) return;
    await context.read<ReportProvider>().resetConfig();
    if (mounted) {
      if (backupPath != null) {
        showSrSnack(
          context,
          '백업을 마쳤어요: $backupPath',
          kind: SrSnackKind.success,
          duration: const Duration(seconds: 4),
        );
      }
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
  }

  /// Client → Standalone: 3-way 선택 (서버 DB 변환 / 백업 파일 선택 / 처음부터).
  /// 선택 결과는 [PendingDbImportAction] 으로 직렬화돼 setup_screen 의
  /// standalone 로그인 직후 [PendingDbImportAction.apply] 로 실행된다.
  Future<void> _confirmServerToStandalone() async {
    final p = context.read<ReportProvider>();

    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('이 휴대폰에서 쓰는 방식으로 바꾸기'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '기존 데이터를 어떻게 시작할지 골라 주세요.',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 16),
              _ChoiceTile(
                icon: Icons.cloud_download,
                title: '연결된 기기에서 신고 내역 받기',
                subtitle:
                    '연결해 쓰던 기기에서 신고 내역을 받아 앱 형식으로 바꿔요.\n'
                    '받은 내역을 이 휴대폰으로 그대로 가져와요.',
                onTap: () => Navigator.pop(ctx, 'server'),
              ),
              const SizedBox(height: 8),
              _ChoiceTile(
                icon: Icons.folder_open,
                title: '백업 파일 선택',
                subtitle:
                    '.db 파일을 직접 찾아 선택해요.\n'
                    '서버에서 쓰던 DB라면 같은 폴더의 -wal/-shm도 함께 반영해요.',
                onTap: () => Navigator.pop(ctx, 'pick_backup'),
              ),
              const SizedBox(height: 8),
              _ChoiceTile(
                icon: Icons.add_circle_outline,
                title: '처음부터 시작',
                subtitle: '빈 DB로 시작해요. 로그인 후 첫 동기화로 안전신문고에서 모두 가져와요.',
                onTap: () => Navigator.pop(ctx, 'fresh'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('취소'),
          ),
        ],
      ),
    );

    if (choice == null || !mounted) return;

    PendingDbImportAction? pendingAction;
    File? downloadedPreparation;

    if (choice == 'server') {
      // 서버 DB 다운로드 (지금) → 앱 내부 준비 폴더에 저장 → pending action 으로 표기.
      // 다운로드는 모드 reset 전에 (Client 자격증명 살아있을 때) 해야 함.
      // 화면이 닫혔으면 다운로드·모드 전환을 시작하지 않는다.
      if (!mounted) return;
      // 진행 다이얼로그(받은 크기·취소). 뒤로가기도 취소로 처리하고(SQ-B06),
      // 닫을 때는 이 route 만 닫는다 — Navigator.of(context).pop() 은 그 사이 맨 위가 바뀌면 설정 화면을 닫는다.
      final cancel = DownloadCancel();
      final progress = ValueNotifier<(int, int?)>((0, null));
      // showDialog 와 같은 설정(루트 navigator·테마 캡처·배경색)으로 route 를 직접 만들어 그 route 만 닫을 수 있게 한다.
      final dialogNavigator = Navigator.of(context, rootNavigator: true);
      final dialogRoute = DialogRoute<void>(
        context: context,
        themes: InheritedTheme.capture(
          from: context,
          to: dialogNavigator.context,
        ),
        barrierColor:
            DialogTheme.of(context).barrierColor ??
            Theme.of(context).dialogTheme.barrierColor ??
            Colors.black54,
        barrierDismissible: false,
        traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
        builder: (ctx) => PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) cancel.cancel();
          },
          child: AlertDialog(
            content: ValueListenableBuilder<(int, int?)>(
              valueListenable: progress,
              builder: (_, v, _) => DbDownloadProgressView(
                title: '서버 DB 다운로드 중',
                received: v.$1,
                total: v.$2,
              ),
            ),
            actions: [
              TextButton(onPressed: cancel.cancel, child: const Text('취소')),
            ],
          ),
        ),
      );
      unawaited(dialogNavigator.push(dialogRoute));
      void closeDialog() {
        if (!dialogRoute.isActive) return;
        final navigator = dialogRoute.navigator;
        if (navigator == null) return;
        if (dialogRoute.isCurrent) {
          navigator.pop();
        } else {
          navigator.removeRoute(dialogRoute);
        }
      }

      try {
        final api = ApiService(baseUrl: p.baseUrl, apiKey: p.apiKey);
        final dir = await PrivateFiles.preparedImportsDirectory();
        final fileName =
            'server_db_${DateTime.now().millisecondsSinceEpoch}.db';
        final target = File('${dir.path}/$fileName');
        await api.downloadDbToFile(
          target.path,
          cancel: cancel,
          onProgress: (received, total) => progress.value = (received, total),
        );
        downloadedPreparation = target;
        pendingAction = ConvertServerDbAction(target.path);
      } on DownloadCancelled {
        if (mounted) {
          showSrSnack(context, '서버 DB 받기를 취소했어요. 모드는 바꾸지 않았어요.');
        }
        return;
      } catch (e) {
        if (mounted) {
          showSrSnack(context, '서버 DB를 받지 못했어요: $e', kind: SrSnackKind.error);
        }
        return;
      } finally {
        closeDialog();
        progress.dispose();
      }
    } else if (choice == 'pick_backup') {
      try {
        final result = await _pickDbFiles();
        if (result.isEmpty) return;
        final selectedPath = await _stagePickedDbFiles(result);
        if (selectedPath == null || selectedPath.isEmpty) return;
        pendingAction = DetectAndApplyDbFileAction(selectedPath);
        downloadedPreparation = File(selectedPath);
      } catch (e) {
        if (mounted) {
          showSrSnack(context, '백업 파일을 선택하지 못했어요: $e', kind: SrSnackKind.error);
        }
        return;
      }
    }
    // 'fresh' 는 pendingAction = null

    // 대기 작업 저장과 모드 초기화는 함께 하거나 둘 다 하지 않는다(SQ-B06). 다운로드·파일 선택 중 화면이
    // 사라졌으면 여기서 멈춘다 — 대기 작업만 남으면 나중에 엉뚱한 Standalone 로그인에서 적용된다.
    // 사용자가 고른 원본은 보존한다. 아직 대기 작업에 연결하지 않은 내부 다운로드 사본만 정리한다.
    if (!mounted) {
      if (downloadedPreparation != null) {
        await PreparedDbImports.release(downloadedPreparation.path);
      }
      return;
    }
    await PendingDbImportAction.save(pendingAction);
    await p.resetConfig();
    if (mounted) {
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
  }

  String get _osLabel => Platform.isAndroid
      ? (_androidRelease.isEmpty
            ? 'Android ${Platform.operatingSystemVersion}'
            : 'Android $_androidRelease')
      : Platform.operatingSystem;

  /// 버그 제보 양식의 기기 모델명·OS 버전. 사용자가 붙인 기기 이름은 쓰지 않는다(공개 게시판).
  Future<void> _loadDeviceModel() async {
    if (!Platform.isAndroid) return;
    try {
      final info = await const MethodChannel(
        'com.fentanest.mysafetyreport/permissions',
      ).invokeMapMethod<String, Object?>('getDeviceModel');
      if (!mounted || info == null) return;
      setState(() {
        _deviceModel = (info['model'] as String? ?? '').trim();
        _androidRelease = (info['release'] as String? ?? '').trim();
      });
    } catch (_) {}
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
    await _backupDb(sharingRecords: true);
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

  /// 기준색을 카드 표면 위 AA 글자색으로.
  Color _fg(BuildContext context, Color base) {
    final theme = Theme.of(context);
    return StatusTone.of(
      base,
      brightness: theme.brightness,
      surface: theme.colorScheme.surface,
    ).foreground;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final provider = context.watch<ReportProvider>();
    final isStandalone = provider.appMode == AppMode.standalone;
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
            // 연결 방식 카드는 연결해 쓰는 사용자(옛 방식)에게만 보인다. 이 휴대폰에서 직접 쓰는 화면에는 없다.
            if (!isStandalone) ...[
              Card(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 16,
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.dns_rounded, color: cs.primary),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              '연결해서 쓰는 중',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            Text(
                              provider.baseUrl.isEmpty
                                  ? '미설정'
                                  : provider.baseUrl,
                              style: TextStyle(fontSize: 12, color: mutedColor),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                      TextButton(
                        onPressed: _confirmModeReset,
                        child: const Text('변경'),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],
            // ── 도움·문의 카드 ─────────────────────────────
            // 버그 제보 위치를 사용자가 자주 찾지 못해(2026-09-24 제보) 설정 맨 위(연결 방식 카드 바로 아래)에 둔다.
            // 버그 제보는 이 카드 한 곳에만 있다(SQ-U17: 앱 정보 카드의 중복 버튼 제거).
            _SupportCard(
              onBugReport: () => _openSupportLink(
                SupportLinks.bugReport(
                  appVersion: _appVersion,
                  buildNumber: _appBuildNumber,
                  modeLabel: '',
                  osLabel: _osLabel,
                  deviceModel: _deviceModel,
                ),
              ),
              onFeatureRequest: () => _openSupportLink(
                SupportLinks.featureRequest(
                  appVersion: _appVersion,
                  buildNumber: _appBuildNumber,
                  modeLabel: '',
                  osLabel: _osLabel,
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
            // ── 스탠드어론: 계정 카드 ──────────────────────
            if (isStandalone) ...[
              const SizedBox(height: 16),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.account_circle_outlined,
                            color: cs.primary,
                          ),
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
                      _InfoRow(
                        label: '아이디',
                        value: provider.standaloneUsername,
                      ),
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
            ],
            // ── 서버 모드 전용 섹션 시작 ──────────────────────
            if (!isStandalone) ...[
              const SizedBox(height: 16),
              Card(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 16,
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.cloud_outlined, color: cs.primary),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _serverVersionLoading
                            ? Text(
                                '연결 정보 확인 중...',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: mutedColor,
                                ),
                              )
                            : _serverVersion == null
                            ? Text(
                                '연결 정보를 확인하지 못했어요.',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: mutedColor,
                                ),
                              )
                            : Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '연결 정보',
                                    style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                  if (_serverVersionStatus != null)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 2),
                                      child: Text(
                                        _serverVersionStatus == 'up_to_date'
                                            ? '연결 정보를 확인했어요.'
                                            : _serverVersionStatus == 'outdated'
                                            ? '앱을 최신 버전으로 업데이트해 주세요.'
                                            : '연결 정보를 확인하지 못했어요.',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color:
                                              _serverVersionStatus ==
                                                  'up_to_date'
                                              ? _fg(context, serverAcceptColor)
                                              : _serverVersionStatus ==
                                                    'outdated'
                                              ? _fg(
                                                  context,
                                                  serverPartialAcceptColor,
                                                )
                                              : mutedColor,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                      ),
                      if (_serverVersionLoading)
                        const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      else
                        IconButton(
                          icon: const Icon(Icons.refresh, size: 20),
                          visualDensity: VisualDensity.compact,
                          onPressed: _loadServerVersion,
                          tooltip: '새로고침',
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              // ── 서버 연결 카드 ─────────────────────────────
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.dns_rounded, color: cs.primary),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              '서버 연결',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                color: cs.primary,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '내 서버 주소를 입력해 주세요.',
                        style: TextStyle(color: mutedColor, fontSize: 13),
                      ),
                      const SizedBox(height: 16),
                      TextField(
                        controller: _urlController,
                        decoration: InputDecoration(
                          labelText: '서버 URL',
                          hintText: 'https://example.com',
                          border: const OutlineInputBorder(),
                          prefixIcon: const Icon(Icons.link),
                          suffixIcon: IconButton(
                            icon: const Icon(Icons.clear, size: 18),
                            tooltip: '서버 URL 지우기',
                            onPressed: () => _urlController.clear(),
                          ),
                        ),
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                      ),
                      const SizedBox(height: 14),
                      TextField(
                        controller: _apiController,
                        decoration: InputDecoration(
                          labelText: 'API Key',
                          hintText: 'sk-...',
                          border: const OutlineInputBorder(),
                          prefixIcon: const Icon(Icons.vpn_key),
                          suffixIcon: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: Icon(
                                  _obscureKey
                                      ? Icons.visibility_off
                                      : Icons.visibility,
                                  size: 20,
                                ),
                                tooltip: _obscureKey ? 'API 키 보기' : 'API 키 숨기기',
                                onPressed: () =>
                                    setState(() => _obscureKey = !_obscureKey),
                              ),
                              IconButton(
                                icon: const Icon(Icons.copy, size: 18),
                                tooltip: '복사',
                                onPressed: () {
                                  Clipboard.setData(
                                    ClipboardData(text: _apiController.text),
                                  );
                                  showSrSnack(context, 'API 키를 복사했어요.');
                                },
                              ),
                            ],
                          ),
                        ),
                        obscureText: _obscureKey,
                        autocorrect: false,
                      ),
                      const SizedBox(height: 16),
                      // 연결 테스트 결과
                      if (_testResult != null) _buildTestResult(_testResult!),
                      if (_testResult != null) const SizedBox(height: 12),
                      // 버튼 행
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              icon: _testing
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.wifi_find, size: 18),
                              label: Text(_testing ? '테스트 중...' : '연결 테스트'),
                              onPressed: _testing || _saving
                                  ? null
                                  : _testConnection,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: FilledButton.icon(
                              icon: const Icon(Icons.save, size: 18),
                              label: const Text('저장'),
                              onPressed: _testing || _saving ? null : _save,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // ── 서버의 커뮤니티 계정(서버가 세션 주인, 폰은 토큰을 받지 않음) ──
              if (provider.communityAccountSupported) ...[
                // 휴대폰과 서버의 카카오 계정이 다르면 게이트가 앱을 잠근다(CLIENT-RULES 7절 — 예전 안내 카드를 대신함).
                CommunityServerAccountCard(
                  baseUrl: provider.baseUrl,
                  apiKey: provider.apiKey,
                ),
              ],
            ], // if (!isStandalone) 서버 연결
            if (!isStandalone) ...[
              const SizedBox(height: 16),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.wifi_tethering,
                            color: _wsRunning
                                ? _fg(context, serverAcceptColor)
                                : mutedColor,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '백그라운드 서버 연결',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                color: cs.primary,
                              ),
                            ),
                          ),
                          StatusBadge(
                            label: _wsRunning ? '● 실행 중' : '○ 중지됨',
                            color: _wsRunning
                                ? serverAcceptColor
                                : serverRejectColor,
                            fontSize: 12,
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '앱을 닫아도 서버의 동기화 시작·완료 소식을 바로 알림으로 받아요.\n상단 상태바에 알림이 계속 표시돼요.',
                        style: TextStyle(
                          color: mutedColor,
                          fontSize: 12,
                          height: 1.5,
                        ),
                      ),
                      const SizedBox(height: 14),
                      SizedBox(
                        width: double.infinity,
                        child: _wsToggling
                            ? const Center(
                                child: Padding(
                                  padding: EdgeInsets.all(8),
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                              )
                            : OutlinedButton.icon(
                                icon: Icon(
                                  _wsRunning
                                      ? Icons.stop_circle_outlined
                                      : Icons.play_circle_outline,
                                  size: 18,
                                ),
                                label: Text(_wsRunning ? '서비스 중지' : '서비스 시작'),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: _fg(
                                    context,
                                    _wsRunning
                                        ? serverRejectColor
                                        : serverAcceptColor,
                                  ),
                                  side: BorderSide(
                                    color: _fg(
                                      context,
                                      _wsRunning
                                          ? serverRejectColor
                                          : serverAcceptColor,
                                    ),
                                  ),
                                ),
                                onPressed: _toggleWsService,
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ], // if (!isStandalone) WS service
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
                    // D-06: 하단 '파일' 탭이 이곳으로 이동했다(기능·화면은 그대로).
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.tonalIcon(
                        icon: const Icon(Icons.folder_open, size: 18),
                        label: Text(
                          provider.appMode == AppMode.standalone
                              ? '파일 관리 (내보낸 파일 · Excel)'
                              : '파일 관리 (서버 파일)',
                        ),
                        onPressed: () => AppRoutes.openFiles(context),
                      ),
                    ),
                    // 원본 응답 폴더(Standalone만, 명세 4절): 기존 파일 탐색기를
                    // `mysafetyreport/raw_details` 에서 연다. Client 는 서버 웹의
                    // 파일 탐색기를 쓴다.
                    if (provider.appMode == AppMode.standalone) ...[
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          icon: const Icon(Icons.data_object, size: 18),
                          label: const Text('원본 응답 폴더'),
                          onPressed: () => AppRoutes.openRawDetails(context),
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    Text(
                      '이 휴대폰의 데이터를 파일로 백업해요.\n${DbExportLocation.backupLocationHint}',
                      style: TextStyle(
                        fontSize: 12,
                        color: mutedColor,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 14),
                    SizedBox(
                      width: double.infinity,
                      child: _isBackingUpDb && _dbDownloadCancel != null
                          ? ValueListenableBuilder<(int, int?)>(
                              valueListenable: _dbDownloadProgress,
                              builder: (_, v, _) => Row(
                                children: [
                                  Expanded(
                                    child: DbDownloadProgressView(
                                      title: '서버 DB 받는 중',
                                      received: v.$1,
                                      total: v.$2,
                                    ),
                                  ),
                                  TextButton(
                                    key: const Key('dbBackupCancel'),
                                    onPressed: _dbDownloadCancel?.cancel,
                                    child: const Text('취소'),
                                  ),
                                ],
                              ),
                            )
                          : _isBackingUpDb
                          ? const Center(
                              child: Padding(
                                padding: EdgeInsets.all(8),
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            )
                          : OutlinedButton.icon(
                              icon: const Icon(Icons.download, size: 18),
                              label: const Text('DB 백업 (다운로드)'),
                              onPressed: _backupDb,
                            ),
                    ),
                    if (provider.appMode == AppMode.standalone) ...[
                      const SizedBox(height: 8),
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
                    ],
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
                    if (context.watch<ReportProvider>().appMode ==
                            AppMode.standalone &&
                        _previousImportBackup != null &&
                        !_isRestoringDb) ...[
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
            if (!isStandalone) ...[
              const SizedBox(height: 16),
              // ── 크롤링 자동 저장 카드 ──────────────────────
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.save_outlined, color: cs.primary),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              '동기화 후 자동 저장',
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
                        '동기화가 끝나면 자동으로 내보내요.',
                        style: TextStyle(color: mutedColor, fontSize: 12),
                      ),
                      const SizedBox(height: 12),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          '엑셀 자동 저장',
                          style: TextStyle(fontSize: 14),
                        ),
                        subtitle: const Text(
                          '동기화가 끝나면 서버에 Excel 파일을 자동으로 만들어요.',
                          style: TextStyle(fontSize: 12),
                        ),
                        value: _autoExportExcel,
                        onChanged: _filterLoading
                            ? null
                            : (v) {
                                _toggleFilter('auto_export_excel', v);
                              },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          '구글 스프레드시트 자동 업로드',
                          style: TextStyle(fontSize: 14),
                        ),
                        subtitle: const Text(
                          '동기화가 끝나면 구글 시트에 자동으로 올려요.',
                          style: TextStyle(fontSize: 12),
                        ),
                        value: _autoExportSheet,
                        onChanged: _filterLoading
                            ? null
                            : (v) {
                                _toggleFilter('auto_export_sheet', v);
                              },
                      ),
                    ],
                  ),
                ),
              ),
            ],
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
                      isStandalone
                          ? '신고 목록·대시보드·통계에 함께 적용돼요. 바꾸면 데이터가 바로 갱신돼요.'
                          : '신고 목록·대시보드·통계에 함께 적용되고 서버 설정과도 맞춰져요. 바꾸면 데이터가 바로 갱신돼요.',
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
                    const _InfoRow(label: '플랫폼', value: 'Android / iOS'),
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

  Widget _buildTestResult(_TestResult result) {
    final (tone, icon) = switch (result.type) {
      _ResultType.success => (context.tone(SrTone.success), Icons.check_circle),
      _ResultType.warn => (context.tone(SrTone.warning), Icons.warning),
      _ResultType.error => (context.tone(SrTone.danger), Icons.error),
    };
    final fg = tone.foreground;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tone.background,
        borderRadius: BorderRadius.circular(SrRadius.md),
        border: Border.all(color: tone.border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: fg, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: SelectableText(
              result.message,
              style: TextStyle(color: fg, fontSize: 12, height: 1.5),
            ),
          ),
        ],
      ),
    );
  }
}

class _TestResult {
  final _ResultType type;
  final String message;
  const _TestResult.success(this.message) : type = _ResultType.success;
  const _TestResult.warn(this.message) : type = _ResultType.warn;
  const _TestResult.error(this.message) : type = _ResultType.error;
}

enum _ResultType { success, warn, error }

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

/// Server → Standalone 전환 시 3-way 선택 다이얼로그용 타일.
class _ChoiceTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  const _ChoiceTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(SrRadius.lg),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          border: Border.all(color: cs.primary.withValues(alpha: 0.4)),
          borderRadius: BorderRadius.circular(SrRadius.lg),
          color: cs.primary.withValues(alpha: 0.04),
        ),
        child: Row(
          children: [
            Icon(icon, color: cs.primary, size: 28),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: SrFontSize.caption,
                      color: cs.onSurfaceVariant,
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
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
              '앱이 이상하게 동작하면 알려 주세요. 앱 버전과 기기 정보가 미리 적힌 제보 양식이 열려요.',
              style: TextStyle(fontSize: 13, height: 1.45, color: cs.onSurface),
            ),
            const SizedBox(height: 4),
            Text(
              'GitHub 계정이 필요하고, 제보는 공개됩니다. 아이디·API 키·차량번호 같은 개인정보는 적지 마세요.',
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

/// DB 다운로드 진행 표시: 제목, 받은 크기 / 전체 크기, 진행 막대(전체를 모르면 흐르는 막대).
class DbDownloadProgressView extends StatelessWidget {
  const DbDownloadProgressView({
    super.key,
    required this.title,
    required this.received,
    required this.total,
  });

  final String title;
  final int received;
  final int? total;

  static String _mb(int bytes) => (bytes / 1048576).toStringAsFixed(1);

  @override
  Widget build(BuildContext context) {
    final t = total;
    final known = t != null && t > 0;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          known
              ? '$title ${_mb(received)} / ${_mb(t)}MB'
              : '$title ${_mb(received)}MB',
          style: const TextStyle(fontSize: 13),
        ),
        const SizedBox(height: 8),
        LinearProgressIndicator(
          value: known ? (received / t).clamp(0.0, 1.0) : null,
        ),
      ],
    );
  }
}
