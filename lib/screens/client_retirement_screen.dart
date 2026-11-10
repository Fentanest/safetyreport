import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/report_provider.dart';
import '../services/api_service.dart';
import '../services/app_prefs_keys.dart';
import '../services/file_storage.dart';
import '../services/local_db_service.dart';
import '../services/pending_db_import_action.dart';
import '../services/prepared_db_imports.dart';
import '../services/server_connection_service.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';
import 'settings_screen.dart' show DbDownloadProgressView;

enum _Phase { intro, working, failed }

/// 모바일 일원화(2026-10-24 사용자 결정): 업데이트 뒤 처음 실행한 기존 Client 사용자에게 Standalone 전환을 안내한다.
/// - 확인: 저장된 PC 접속 정보로 PC 앱 연결을 확인하고 DB를 내려받아 형식을 검사한 뒤, 로그인 직후 변환·탑재하도록
///   기존 대기 작업([ConvertServerDbAction])으로 남기고 Client 설정을 지운다(→ 로그인 화면).
/// - 나중에 하기: PC에서 백업 후 설정의 DB 복원을 쓰라고 안내하고 Client 설정을 지운다. 첫 로그인 뒤 한 번
///   "동기화 전에 복원" 안내를 띄우도록 표시를 남긴다([AppPrefsKeys.pcRestoreHintPending]).
/// 실패해도 기존 데이터·설정은 바꾸지 않는다. Client 설정 지우기는 [ReportProvider.resetConfig] 가 백그라운드
/// Client 동작(WebSocket 서비스 등)을 멈추는 것까지 맡는다.
class ClientRetirementScreen extends StatefulWidget {
  const ClientRetirementScreen({super.key});

  /// 테스트에서 실제 PC 연결 확인 대신 쓰는 함수. null 이면 [ServerConnectionService.testConnection].
  @visibleForTesting
  static Future<ServerConnectionResult> Function(String baseUrl, String apiKey)?
  connectionCheckOverride;

  /// 테스트용: PC DB 다운로드와 받은 파일의 형식 판별.
  @visibleForTesting
  static Future<void> Function(String targetPath)? downloadOverride;
  @visibleForTesting
  static Future<String> Function(String path)? detectKindOverride;

  /// 테스트용: 가져오기 사전 검사([LocalDbService.preflightServerDbImport]).
  @visibleForTesting
  static Future<void> Function(String path)? preflightOverride;

  @override
  State<ClientRetirementScreen> createState() => _ClientRetirementScreenState();
}

class _ClientRetirementScreenState extends State<ClientRetirementScreen> {
  _Phase _phase = _Phase.intro;
  String _step = '';
  String? _error;
  DownloadCancel? _cancel;
  int _attempt = 0;
  bool _canCancel = false;
  final _progress = ValueNotifier<(int, int?)>((0, null));

  @override
  void dispose() {
    _attempt++;
    _cancel?.cancel();
    _progress.dispose();
    super.dispose();
  }

  void _cancelAttempt() {
    if (!_canCancel || _phase != _Phase.working) return;
    _attempt++; // 연결·파일 검사가 끝나더라도 이 시도는 다시 이어 가지 않는다.
    _cancel?.cancel();
    _cancel = null;
    _fail('취소했어요. 기존 자료와 설정은 그대로예요.');
  }

  Future<void> _confirm() async {
    final provider = context.read<ReportProvider>();
    final baseUrl = provider.baseUrl;
    final apiKey = provider.apiKey;
    final attempt = ++_attempt;
    bool isCurrent() => mounted && attempt == _attempt;
    final cancel = DownloadCancel();
    setState(() {
      _phase = _Phase.working;
      _step = '연결하는 중…';
      _error = null;
      _cancel = cancel;
      _canCancel = true;
      _progress.value = (0, null);
    });
    File? target;
    var pendingSaved = false;
    try {
      final check =
          await (ClientRetirementScreen.connectionCheckOverride?.call(
                baseUrl,
                apiKey,
              ) ??
              ServerConnectionService.testConnection(
                baseUrl: baseUrl,
                apiKey: apiKey,
              ));
      if (!isCurrent()) return;
      if (!check.isOk) {
        throw Exception(check.message ?? '연결하지 못했어요.');
      }
      setState(() => _step = '저장된 신고 자료를 받는 중…');
      final dir = await PrivateFiles.preparedImportsDirectory();
      if (!isCurrent()) return;
      target = File(
        '${dir.path}/server_db_${DateTime.now().microsecondsSinceEpoch}.db',
      );
      final download = ClientRetirementScreen.downloadOverride;
      if (download != null) {
        await download(target.path);
      } else {
        await ApiService(
          baseUrl: check.normalizedUrl,
          apiKey: apiKey,
        ).downloadDbToFile(
          target.path,
          cancel: cancel,
          onProgress: (received, total) {
            if (isCurrent()) _progress.value = (received, total);
          },
        );
      }
      if (!isCurrent()) return;
      if (cancel.isCancelled) throw const DownloadCancelled();
      setState(() => _step = '받은 DB를 확인하는 중…');
      final kind =
          await (ClientRetirementScreen.detectKindOverride?.call(target.path) ??
              LocalDbService.detectDbKind(target.path));
      if (!isCurrent()) return;
      if (kind != 'server') {
        throw Exception('받은 파일이 신고 자료 파일이 아니에요.');
      }
      // 검사는 취소할 수 있지만 작업 자체에 제한 시간을 씌우지는 않는다.
      await (ClientRetirementScreen.preflightOverride?.call(target.path) ??
          LocalDbService.preflightServerDbImport(target.path));
      if (!isCurrent()) return;
      // 여기부터는 대기 작업 저장·설정 변경을 끝까지 마친다. 중간 취소는 허용하지 않는다.
      setState(() {
        _step = '신고 자료를 옮길 준비를 마무리하는 중…';
        _canCancel = false;
        _cancel = null;
      });
      await PendingDbImportAction.save(ConvertServerDbAction(target.path));
      pendingSaved = true;
      await _leaveClient(hint: false, provider: provider);
    } on DownloadCancelled {
      if (isCurrent()) _fail('취소했어요. 기존 자료와 설정은 그대로예요.');
    } catch (e) {
      // 저장 이후 실패하면 대기 작업부터 거둔다. 거두지 못한 파일은 참조를 보존한다.
      if (pendingSaved) {
        try {
          await PendingDbImportAction.save(null);
          pendingSaved = false;
        } catch (_) {}
      }
      if (isCurrent()) _fail(e.toString().replaceFirst('Exception: ', ''));
    } finally {
      // 늦은 받기·검사가 끝난 뒤 이번 시도의 임시 파일만 정리한다.
      if (!pendingSaved) await _deletePartial(target);
      if (isCurrent()) {
        setState(() {
          _cancel = null;
          _canCancel = false;
        });
      }
    }
  }

  void _fail(String message) {
    if (mounted) {
      setState(() {
        _phase = _Phase.failed;
        _canCancel = false;
        _error = message;
      });
    }
  }

  Future<void> _deletePartial(File? file) async {
    if (file == null) return;
    await PreparedDbImports.release(file.path);
  }

  Future<void> _later() async {
    final provider = context.read<ReportProvider>();
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('나중에 옮기기'),
        content: const Text(
          '백업해 둔 신고 자료가 있다면 앱의 설정 > 데이터 관리 > DB 복원으로 가져와 주세요.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('확인'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    await _leaveClient(hint: true, provider: provider);
  }

  /// [provider] 는 호출부가 await 전에 잡아 둔 것(화면이 닫힌 뒤 context 를 읽지 않게).
  Future<void> _leaveClient({
    required bool hint,
    required ReportProvider provider,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.pcRestoreHintPending, hint);
    // Client 설정(PC 주소·API 키)을 지우고 백그라운드 Client 동작을 멈춘다 → 루트가 로그인 화면을 연다.
    await provider.resetConfig();
  }

  @override
  Widget build(BuildContext context) {
    final sr = context.sr;
    final theme = Theme.of(context);
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: Container(
                  padding: const EdgeInsets.all(24),
                  decoration: BoxDecoration(
                    color: sr.surface,
                    borderRadius: BorderRadius.circular(SrRadius.xl),
                    border: Border.all(color: sr.border),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Icon(
                        Icons.phone_android_rounded,
                        size: 40,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        '이 휴대폰에서 직접 쓰기로 바꾸기',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '예전에 쓰던 연결 방식은 이제 끝났어요. 앞으로는 이 휴대폰에 신고를 모아서 써요.\n\n'
                        '확인을 누르면 예전에 저장해 둔 신고 자료를 받아 이 앱에서 쓸 수 있게 바꿔요. '
                        '인터넷에 연결된 상태에서 눌러 주세요.',
                        style: TextStyle(color: sr.textSecondary, height: 1.5),
                      ),
                      const SizedBox(height: 20),
                      ..._body(context),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _body(BuildContext context) {
    switch (_phase) {
      case _Phase.working:
        return [
          ValueListenableBuilder<(int, int?)>(
            valueListenable: _progress,
            builder: (_, v, _) => v.$1 > 0
                ? DbDownloadProgressView(
                    title: _step,
                    received: v.$1,
                    total: v.$2,
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_step, style: const TextStyle(fontSize: 13)),
                      const SizedBox(height: 8),
                      const LinearProgressIndicator(),
                    ],
                  ),
          ),
          if (_canCancel) ...[
            const SizedBox(height: 12),
            TextButton(onPressed: _cancelAttempt, child: const Text('취소')),
          ],
        ];
      case _Phase.failed:
        return [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: context.tone(SrTone.danger).background,
              borderRadius: BorderRadius.circular(SrRadius.lg),
              border: Border.all(color: context.tone(SrTone.danger).border),
            ),
            child: Text(
              _error ?? '저장된 신고 자료를 받지 못했어요.',
              style: TextStyle(
                color: context.tone(SrTone.danger).foreground,
                height: 1.5,
              ),
            ),
          ),
          const SizedBox(height: 16),
          _buttons(confirmLabel: '다시 시도'),
        ];
      case _Phase.intro:
        return [_buttons(confirmLabel: '확인')];
    }
  }

  Widget _buttons({required String confirmLabel}) => Row(
    children: [
      Expanded(
        child: OutlinedButton(onPressed: _later, child: const Text('나중에 하기')),
      ),
      const SizedBox(width: 12),
      Expanded(
        child: FilledButton(onPressed: _confirm, child: Text(confirmLabel)),
      ),
    ],
  );
}
