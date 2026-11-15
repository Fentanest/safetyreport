import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../services/secure_storage_migration.dart';
import '../services/app_exit.dart';

class SecureStorageRecoveryApp extends StatelessWidget {
  const SecureStorageRecoveryApp({
    super.key,
    this.exit,
    this.reset,
    this.onRecovered,
    this.recheck,
    this.resetUndecryptable,
    this.countThisStart = false,
    this.noteStart,
    this.resetByUserChoice,
    this.userResetSupported,
    this.readiness = SecureStorageReadiness.unavailable,
  });

  final bool countThisStart;
  final Future<int> Function()? noteStart;
  final Future<void> Function()? resetByUserChoice;
  final bool? userResetSupported;

  /// 시험 주입용.
  final Future<void> Function()? exit;
  final Future<SecureStorageReadiness> Function()? recheck;
  final Future<void> Function()? reset;
  final Future<void> Function()? resetUndecryptable;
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
      recheck: recheck,
      resetUndecryptable: resetUndecryptable,
      countThisStart: countThisStart,
      noteStart: noteStart,
      resetByUserChoice: resetByUserChoice,
      userResetSupported: userResetSupported,
    ),
  );
}

class SecureStorageRecoveryScreen extends StatefulWidget {
  const SecureStorageRecoveryScreen({
    super.key,
    this.exit,
    this.reset,
    this.onRecovered,
    this.recheck,
    this.resetUndecryptable,
    this.countThisStart = false,
    this.noteStart,
    this.resetByUserChoice,
    this.userResetSupported,
    this.readiness = SecureStorageReadiness.unavailable,
  });
  final Future<void> Function()? exit;

  /// D256 escape: count this app start when it ended "unavailable" (main passes true). 시험 주입용 함수들.
  final bool countThisStart;
  final Future<int> Function()? noteStart;
  final Future<void> Function()? resetByUserChoice;

  /// Android only (the minimum scope is the plugin's own Android files). null = the current platform.
  final bool? userResetSupported;

  /// D256: 이 폰에서 풀 수 없는 값만 지운다(확인 뒤에만). 시험 주입용.
  final Future<void> Function()? resetUndecryptable;

  /// 같은 자리에서 다시 확인한다(앱을 다시 열라고 하지 않는다). 시험 주입용.
  final Future<SecureStorageReadiness> Function()? recheck;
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
  late SecureStorageReadiness _readiness = widget.readiness;
  int _unavailableStarts = 0;
  int _failedRechecks = 0;

  bool get _offerUserReset =>
      _readiness == SecureStorageReadiness.unavailable &&
      (widget.userResetSupported ??
          (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)) &&
      SecureStorageMigration.offersUserReset(
        unavailableStarts: _unavailableStarts,
        failedRechecks: _failedRechecks,
      );

  @override
  void initState() {
    super.initState();
    if (widget.countThisStart &&
        widget.readiness == SecureStorageReadiness.unavailable) {
      _countStart();
    }
  }

  Future<void> _countStart() async {
    try {
      final starts =
          await (widget.noteStart ??
              SecureStorageMigration.noteUnavailableStart)();
      if (mounted) setState(() => _unavailableStarts = starts);
    } catch (_) {
      debugPrint('SECURE_STORAGE noteStart=error');
      if (mounted) {
        setState(() => _error = '확인 기록을 남기지 못했어요. 저장된 자료는 그대로예요.');
      }
    }
  }

  Future<void> _recheck() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final next =
          await (widget.recheck ?? SecureStorageMigration.checkReady)();
      // 원인을 특정할 수 있게 상태 이름만 남긴다(값·계정 없음).
      debugPrint('SECURE_STORAGE recheck=${next.name}');
      if (next == SecureStorageReadiness.ready) {
        await widget.onRecovered?.call();
        return;
      }
      if (!mounted) return;
      setState(() {
        _readiness = next;
        if (next == SecureStorageReadiness.unavailable) _failedRechecks++;
        _error = next == SecureStorageReadiness.unavailable
            ? '다시 확인했지만 아직 저장된 정보를 읽지 못했어요. 저장된 자료는 그대로예요.'
            : null;
      });
    } catch (_) {
      debugPrint('SECURE_STORAGE recheck=error');
      if (mounted) {
        setState(() => _error = '다시 확인하지 못했어요. 저장된 자료는 그대로예요.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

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

  /// D256 escape: no established cause, so nothing is deleted unless the user explicitly chooses it.
  Future<void> _confirmResetByUserChoice() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('로그인 정보를 지우고 다시 시작할까요?'),
        content: const Text(
          '저장된 로그인 정보를 계속 읽지 못하고 있어요. 원인은 확인하지 못했어요. '
          '잠시 뒤에 다시 읽힐 수도 있어요. '
          '지우면 안전신문고나 카카오에 다시 로그인하고, 커뮤니티를 다시 연결해야 해요. '
          '신고 내용과 앱 설정은 그대로 남아요.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('지우고 다시 시작'),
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
      await (widget.resetByUserChoice ??
          SecureStorageMigration.resetUnreadableByUserChoice)();
      await widget.onRecovered?.call();
    } catch (_) {
      debugPrint('SECURE_STORAGE resetByUserChoice=error');
      if (mounted) {
        setState(
          () => _error = '로그인 정보를 지우지 못했어요. 다시 시도해 주세요. 신고 내용과 설정은 그대로예요.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmResetUndecryptable() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('읽을 수 없는 로그인 정보를 지울까요?'),
        content: const Text(
          '이 폰에서 읽을 수 없는 로그인 정보만 지워요. '
          '읽을 수 있는 정보와 신고 내용, 앱 설정, 휴대폰에 저장된 커뮤니티 자료는 그대로 남아요. '
          '지운 뒤에는 안전신문고나 카카오에 다시 로그인하고, 커뮤니티를 다시 연결해야 할 수 있어요.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('지우기'),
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
      await (widget.resetUndecryptable ??
          SecureStorageMigration.resetUndecryptable)();
      await widget.onRecovered?.call();
    } catch (_) {
      debugPrint('SECURE_STORAGE resetUndecryptable=error');
      if (mounted) {
        setState(
          () => _error = '읽을 수 없는 정보를 지우지 못했어요. 다시 시도해 주세요. 신고 내용과 설정은 그대로예요.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final undecryptable = _readiness == SecureStorageReadiness.undecryptable;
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
                        undecryptable
                            ? '저장된 로그인 정보를 이 폰에서 읽을 수 없어요'
                            : _readiness ==
                                  SecureStorageReadiness
                                      .reauthenticationRequired
                            ? '다시 로그인하고 커뮤니티를 다시 연결해야 해요'
                            : '저장된 로그인 정보를 읽지 못했어요',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        undecryptable
                            ? '로그인 정보 가운데 이 폰에서 풀 수 없는 것이 있어요. '
                                  '다른 폰에서 앱 자료를 옮겨 왔을 때 주로 생기고, 시간이 지나도 저절로 풀리지 않아요. '
                                  '읽을 수 없는 로그인 정보만 지우면 앱을 계속 쓸 수 있어요. '
                                  '신고 내용, 앱 설정, 휴대폰에 저장된 커뮤니티 자료는 그대로 남아요.'
                            : _readiness ==
                                  SecureStorageReadiness
                                      .reauthenticationRequired
                            ? '이전 버전의 로그인 정보를 이 버전에서 옮겨 올 수 없어요. '
                                  '카카오와 안전신문고에 다시 로그인하고 커뮤니티도 다시 연결해야 해요. '
                                  '아래 버튼으로 저장된 로그인 정보만 지운 뒤 다시 로그인해 주세요. '
                                  '신고 내용, 앱 설정, 휴대폰에 저장된 커뮤니티 자료는 그대로 남아요.'
                            : '저장된 정보를 확인하다 오류가 났어요. 저장된 자료를 지우지는 않았어요. '
                                  '아래 다시 확인을 눌러 주세요. 계속 안 되면 앱을 지우거나 데이터를 초기화하지 말고 개발자에게 문의해 주세요.',
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              if (_error != null) Text(_error!),
              if (_readiness == SecureStorageReadiness.reauthenticationRequired)
                FilledButton(
                  onPressed: _busy ? null : _confirmReset,
                  child: Text(_busy ? '초기화 중…' : '저장된 로그인 정보 초기화하고 다시 로그인'),
                ),
              if (undecryptable) ...[
                FilledButton(
                  key: const Key('secureStorageResetUndecryptable'),
                  onPressed: _busy ? null : _confirmResetUndecryptable,
                  child: Text(_busy ? '지우는 중…' : '읽을 수 없는 로그인 정보 지우기'),
                ),
                const SizedBox(height: 8),
              ],
              if (_readiness == SecureStorageReadiness.unavailable) ...[
                FilledButton(
                  key: const Key('secureStorageRecheck'),
                  onPressed: _busy ? null : _recheck,
                  child: Text(_busy ? '확인 중…' : '다시 확인'),
                ),
                const SizedBox(height: 8),
              ],
              if (_offerUserReset) ...[
                const Text('다시 확인해도 계속 읽지 못하면 로그인 정보를 지우고 다시 시작할 수 있어요.'),
                const SizedBox(height: 8),
                OutlinedButton(
                  key: const Key('secureStorageResetByUserChoice'),
                  onPressed: _busy ? null : _confirmResetByUserChoice,
                  child: const Text('로그인 정보를 지우고 다시 시작'),
                ),
                const SizedBox(height: 8),
              ],
              // D256 review P3-1: a way out if the "can never be read" judgment was wrong; deleting stays a choice.
              if (undecryptable) ...[
                OutlinedButton(
                  key: const Key('secureStorageRecheck'),
                  onPressed: _busy ? null : _recheck,
                  child: Text(_busy ? '확인 중…' : '다시 확인'),
                ),
                const SizedBox(height: 8),
              ],
              OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => (widget.exit ?? AppExit.closeThenPop)(),
                child: const Text('앱 종료'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
