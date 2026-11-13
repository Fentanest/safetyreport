import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/report_provider.dart';
import '../services/app_prefs_keys.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';

/// Existing Client installations transition to direct login, without DB transfer.
class ClientRetirementScreen extends StatefulWidget {
  const ClientRetirementScreen({super.key});
  @override
  State<ClientRetirementScreen> createState() => _ClientRetirementScreenState();
}

class _ClientRetirementScreenState extends State<ClientRetirementScreen> {
  bool _working = false;
  String? _error;

  Future<void> _confirm() async {
    if (_working) return;
    final provider = context.read<ReportProvider>();
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.remove(AppPrefsKeys.pcRestoreHintPending)) {
        throw StateError('설정 안내를 정리하지 못했어요.');
      }
      // Do not discard persisted input. Login reports legacy convert: as a refusal.
      await provider.resetConfig();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error.toString().replaceFirst('Exception: ', ''),
        );
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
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
                        '확인을 누른 뒤 로그인하면 안전신문고에서 신고 자료를 다시 받아요.',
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

  List<Widget> _body(BuildContext context) => [
    if (_error != null) ...[
      Text(
        _error!,
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
      const SizedBox(height: 16),
    ],
    if (_working)
      const LinearProgressIndicator()
    else
      FilledButton(
        onPressed: _confirm,
        child: Text(_error == null ? '확인' : '다시 시도'),
      ),
  ];
}
