import 'dart:async';

import 'package:flutter/material.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import '../services/local_db_service.dart';
import '../services/support_links.dart';
import '../services/support_device_info.dart';
import '../widgets/external_link.dart';

/// 계정 변경 완료 안내는 앱이 종료돼도 다음 시작에 다시 표시한다.
class OfficialAccountStartScreen extends StatefulWidget {
  const OfficialAccountStartScreen({super.key, required this.child});
  final Widget child;

  /// 테스트용: 표시 읽기·저장([LocalDbService.getMeta]·[LocalDbService.setMeta]) 대신 쓴다.
  @visibleForTesting
  static Future<String?> Function(String key)? readMetaOverride;
  @visibleForTesting
  static Future<void> Function(String key, String value)? writeMetaOverride;

  @override
  State<OfficialAccountStartScreen> createState() =>
      _OfficialAccountStartState();
}

class _OfficialAccountStartState extends State<OfficialAccountStartScreen> {
  // 읽기·저장은 네트워크를 쓰지 않는다. DB 가 열린 뒤라 백업·복원 같은 파일 작업이 끝나기만 기다린다
  // (`LocalDbService._waitForFileOp`). 파일 작업을 중간에 버리지 않으므로 제한 시간으로 끊지 않고,
  // 30초가 넘으면 무엇을 기다리는지 알린다.
  static const _slowAfter = Duration(seconds: 30);

  late Future<String?> _pending = _read();
  bool _done = false;
  String? _error;
  bool _saving = false;
  bool _slow = false;
  Timer? _slowTimer;

  Future<String?> _read() {
    _slow = false;
    _slowTimer?.cancel();
    _slowTimer = Timer(_slowAfter, () {
      RuntimeDiagnostics.startupCheckDelayed('account_data');
      if (mounted) setState(() => _slow = true);
    });
    final read =
        (OfficialAccountStartScreen.readMetaOverride ?? LocalDbService.getMeta)(
          LocalDbService.officialRestartKey,
        );
    read.whenComplete(() => _slowTimer?.cancel()).ignore();
    return read;
  }

  Future<void> _start() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await (OfficialAccountStartScreen.writeMetaOverride ??
          LocalDbService.setMeta)(LocalDbService.officialRestartKey, 'false');
      if (mounted) setState(() => _done = true);
    } catch (_) {
      if (mounted) setState(() => _error = 'save_failed');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _slowTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<String?>(
    future: _pending,
    builder: (context, snapshot) {
      if (_done ||
          (snapshot.connectionState == ConnectionState.done &&
              !snapshot.hasError &&
              snapshot.data != 'true')) {
        return widget.child;
      }
      if (snapshot.connectionState != ConnectionState.done) {
        return Scaffold(
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  if (_slow) ...[
                    const SizedBox(height: 16),
                    const Text(
                      '저장된 신고 자료를 확인하고 있어요.\n백업이나 복원이 끝나면 자동으로 넘어가요. 자료는 그대로예요.',
                      textAlign: TextAlign.center,
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      }
      if (snapshot.hasError) {
        return PopScope(
          canPop: false,
          child: Scaffold(
            body: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '저장된 신고 자료를 확인하지 못했어요. 다시 시도해 주세요.\n계속 안 되면 문의하기로 알려 주세요. 저장된 자료는 지워지지 않아요.',
                    textAlign: TextAlign.center,
                  ),
                  FilledButton(
                    onPressed: () => setState(() {
                      _pending = _read();
                    }),
                    child: const Text('재시도'),
                  ),
                  const _ContactButton(),
                ],
              ),
            ),
          ),
        );
      }
      return PopScope(
        canPop: false,
        child: Scaffold(
          appBar: AppBar(
            title: const Text('새로 시작'),
            automaticallyImplyLeading: false,
          ),
          body: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '기존 신고 자료를 백업하고 계정별 자료를 초기화했어요.\n로그인한 안전신문고 계정으로 새로 시작해요.',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  if (_error != null || snapshot.hasError)
                    const Text(
                      '저장하지 못했어요. 다시 시도해 주세요. 계속 안 되면 아래 문의하기로 알려 주세요.',
                    ),
                  FilledButton(
                    onPressed: _saving ? null : _start,
                    child: Text(_saving ? '저장하는 중…' : '새 계정으로 시작'),
                  ),
                  if (_error != null || snapshot.hasError)
                    const _ContactButton(),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// 오류에서 빠져나갈 길. 자료는 건드리지 않고 문의 페이지만 연다.
class _ContactButton extends StatelessWidget {
  const _ContactButton();

  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: () async {
      final device = await SupportDeviceInfo.read();
      if (!context.mounted) return;
      await openExternalOrCopy(
        context,
        SupportLinks.bugReport(
          appVersion: '',
          buildNumber: '',
          modeLabel: '',
          platformLabel: device.platform,
          osLabel: device.osLabel,
          deviceModel: device.model,
        ),
      );
    },
    child: const Text('문의하기'),
  );
}
