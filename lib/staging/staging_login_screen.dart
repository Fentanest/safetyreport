import 'dart:async';
import 'package:flutter/material.dart';
import '../services/community_auth_service.dart';
import 'staging_auth_service.dart';

const stagingLoginArtifactMarker = 'STAGING_PASSWORD_LOGIN_ONLY_V1';

class StagingLoginScreen extends StatefulWidget {
  const StagingLoginScreen({
    super.key,
    required this.auth,
    required this.onConnected,
  });
  final StagingAuthService auth;
  final Future<void> Function() onConnected;
  @override
  State<StagingLoginScreen> createState() => _StagingLoginScreenState();
}

class _StagingLoginScreenState extends State<StagingLoginScreen> {
  final _email = TextEditingController(), _password = TextEditingController();
  bool _busy = false, _connected = false;
  String? _error;
  @override
  void dispose() {
    if (!_connected) {
      unawaited(widget.auth.cancelPasswordAttempt().catchError((_) {}));
    }
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _login() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!await widget.auth.signInWithPassword(_email.text, _password.text) &&
          mounted) {
        setState(() => _error = '시험계정 로그인 정보를 확인해 주세요.');
      }
    } finally {
      if (mounted) {
        _password.clear();
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _confirm() async {
    setState(() => _busy = true);
    try {
      if (await widget.auth.confirmCandidate()) {
        _connected = true;
        await widget.onConnected();
      } else if (mounted) {
        setState(() => _error = '계정을 저장하지 못했습니다.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    key: const ValueKey(stagingLoginArtifactMarker),
    appBar: AppBar(title: const Text('스테이징 시험계정 로그인')),
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: ValueListenableBuilder<CommunityAuthState>(
        valueListenable: widget.auth.state,
        builder: (context, state, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('시험 환경 · 합성 자료만 사용합니다. 운영 계정은 입력하지 마세요.'),
            const SizedBox(height: 20),
            if (state.phase == CommunityAccountPhase.confirmRequired) ...[
              Text('연결할 시험계정: ${state.candidate?.displayName ?? ''}'),
              FilledButton(
                onPressed: _busy ? null : _confirm,
                child: const Text('이 시험계정으로 연결'),
              ),
            ] else ...[
              TextField(
                controller: _email,
                enabled: !_busy,
                autocorrect: false,
                autofillHints: const [],
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(labelText: '시험 이메일'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _password,
                enabled: !_busy,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                autofillHints: const [],
                decoration: const InputDecoration(labelText: '시험 비밀번호'),
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _busy ? null : _login,
                child: const Text('시험계정 로그인'),
              ),
            ],
            if (_busy) const LinearProgressIndicator(),
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            const SizedBox(height: 16),
            const Text('로그인 뒤에도 공유 동의·연결·앱 증명 검사를 거칩니다. 비밀번호는 앱에 저장하지 않습니다.'),
          ],
        ),
      ),
    ),
  );
}
