import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemNavigator;

import '../theme/app_theme.dart';
import '../services/secure_storage_migration.dart';

class SecureStorageRecoveryApp extends StatelessWidget {
  const SecureStorageRecoveryApp({
    super.key,
    this.exit,
    this.reset,
    this.onRecovered,
    this.readiness = SecureStorageReadiness.unavailable,
  });

  /// 시험 주입용.
  final Future<void> Function()? exit;
  final Future<void> Function()? reset;
  final Future<void> Function()? onRecovered;
  final SecureStorageReadiness readiness;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: '나만의 안전신문고',
    debugShowCheckedModeBanner: false,
    theme: AppTheme.light(),
    darkTheme: AppTheme.dark(),
    home: SecureStorageRecoveryScreen(
      exit: exit,
      readiness: readiness,
      reset: reset,
      onRecovered: onRecovered,
    ),
  );
}

class SecureStorageRecoveryScreen extends StatefulWidget {
  const SecureStorageRecoveryScreen({
    super.key,
    this.exit,
    this.reset,
    this.onRecovered,
    this.readiness = SecureStorageReadiness.unavailable,
  });
  final Future<void> Function()? exit;
  final Future<void> Function()? reset;
  final Future<void> Function()? onRecovered;
  final SecureStorageReadiness readiness;

  @override
  State<SecureStorageRecoveryScreen> createState() =>
      _SecureStorageRecoveryScreenState();
}

class _SecureStorageRecoveryScreenState
    extends State<SecureStorageRecoveryScreen> {
  bool _busy = false;
  String? _error;

  Future<void> _confirmReset() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('저장된 로그인 정보를 초기화할까요?'),
        content: const Text(
          '저장된 안전신문고 비밀번호, 카카오 로그인 정보, 커뮤니티 연결 정보가 지워져요. '
          '신고 내용, 앱 설정, 휴대폰에 저장된 커뮤니티 자료는 그대로 남아요. '
          '계속하려면 다시 로그인하고 커뮤니티 연결도 다시 해야 해요.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('초기화하고 다시 로그인'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await (widget.reset ?? SecureStorageMigration.resetForReauthentication)();
      await widget.onRecovered?.call();
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = '로그인 정보를 초기화하지 못했어요. 다시 시도해 주세요. 신고 내용과 설정은 그대로예요.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const SizedBox(height: 24),
                      Text(
                        widget.readiness ==
                                SecureStorageReadiness.reauthenticationRequired
                            ? '다시 로그인하고 커뮤니티를 다시 연결해야 해요'
                            : '저장된 로그인 정보를 읽지 못했어요',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        widget.readiness ==
                                SecureStorageReadiness.reauthenticationRequired
                            ? '이전 버전의 로그인 정보를 이 버전에서 옮겨 올 수 없어요. '
                                  '카카오와 안전신문고에 다시 로그인하고 커뮤니티도 다시 연결해야 해요. '
                                  '아래 버튼으로 저장된 로그인 정보만 지운 뒤 다시 로그인해 주세요. '
                                  '신고 내용, 앱 설정, 휴대폰에 저장된 커뮤니티 자료는 그대로 남아요.'
                            : '저장된 정보를 확인하다 오류가 났어요. 저장된 자료를 지우지는 않았어요. '
                                  '앱을 다시 열어 확인해 주세요. 계속 안 되면 앱을 지우거나 데이터를 초기화하지 말고 개발자에게 문의해 주세요.',
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              if (_error != null) Text(_error!),
              if (widget.readiness ==
                  SecureStorageReadiness.reauthenticationRequired)
                FilledButton(
                  onPressed: _busy ? null : _confirmReset,
                  child: Text(_busy ? '초기화 중…' : '저장된 로그인 정보 초기화하고 다시 로그인'),
                ),
              FilledButton(
                onPressed: _busy
                    ? null
                    : () => (widget.exit ?? () => SystemNavigator.pop())(),
                child: const Text('앱 종료'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
