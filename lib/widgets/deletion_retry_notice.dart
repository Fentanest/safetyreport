// D309: 삭제 대기(공유한 자료 삭제 요청의 결과를 모름) 폰의 안내와 "삭제 요청 다시 보내기".
// - [DeletionRetryNotice]: 화면 조각만(문구·버튼·결과). 동작은 받지 않고 콜백으로 받는다.
// - [DeletionRetryNoticeHost]: 표시가 있을 때만 조각을 보이고, 누르면 [DeletionRetry.resend].
// "공유 새로 시작"(D274)은 삭제 대기 상태에서 이 둘을 그대로 쓸 수 있다.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../community/deletion_retry.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/gate/community_account_client.dart';
import '../community/gate/community_gate.dart';
import '../services/community_auth_service.dart';
import '../services/server_error_message.dart';

/// 화면 조각: 안내 + 버튼 + (있으면) 누른 뒤 결과.
class DeletionRetryNotice extends StatelessWidget {
  const DeletionRetryNotice({
    super.key,
    required this.showButton,
    required this.busy,
    this.message,
    this.onResend,
  });

  /// 삭제 대기 표시가 있을 때만 참. 거짓이면 결과 문장만 보인다.
  final bool showButton;
  final bool busy;
  final String? message;
  final VoidCallback? onResend;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const Key('deletionRetryNotice'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (showButton) ...[
              const Text(
                deletionRetryNoticeText,
                style: TextStyle(fontSize: 13, height: 1.5),
              ),
              const SizedBox(height: 8),
              FilledButton(
                key: const Key('deletionRetryButton'),
                onPressed: busy ? null : onResend,
                child: const Text(deletionRetryButtonText),
              ),
            ],
            if (message != null) ...[
              if (showButton) const SizedBox(height: 8),
              Semantics(
                liveRegion: true,
                child: Text(
                  message!,
                  key: const Key('deletionRetryResult'),
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.5,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 삭제 대기 표시를 읽어 [DeletionRetryNotice]를 보이고, 누르면 같은 삭제 요청을 다시 보낸다.
class DeletionRetryNoticeHost extends StatefulWidget {
  const DeletionRetryNoticeHost({
    super.key,
    this.gate,
    this.auth,
    this.accountClient,
    this.markPresent,
  });

  /// 없으면 Provider의 [CommunityGate]를 쓴다(없으면 보이지 않는다).
  final CommunityGate? gate;
  final CommunityAuthService? auth;
  final CommunityAccountClient? accountClient;

  /// 시험용 주입점. 기본은 [deletionMarkPresent].
  final Future<bool?> Function()? markPresent;

  @override
  State<DeletionRetryNoticeHost> createState() =>
      _DeletionRetryNoticeHostState();
}

class _DeletionRetryNoticeHostState extends State<DeletionRetryNoticeHost> {
  CommunityGate? _gate;
  bool? _marked;
  bool _busy = false;
  String? _message;
  int _serial = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final gate = widget.gate ?? _providedGate();
    if (!identical(gate, _gate)) {
      _gate?.removeListener(_reload);
      _gate = gate;
      _gate?.addListener(_reload);
      _reload();
    }
  }

  CommunityGate? _providedGate() {
    try {
      return Provider.of<CommunityGate>(context, listen: false);
    } on ProviderNotFoundException {
      return null;
    }
  }

  @override
  void dispose() {
    _gate?.removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    final serial = ++_serial;
    unawaited(() async {
      final marked = await (widget.markPresent ?? deletionMarkPresent)();
      if (!mounted || serial != _serial) return;
      setState(() => _marked = marked);
    }());
  }

  Future<void> _resend() async {
    final gate = _gate;
    if (_busy || gate == null) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    final auth = widget.auth ?? CommunityAuthService.instance;
    final client = widget.accountClient ?? gate.accountClient;
    String message;
    try {
      message = await DeletionRetry.resend(
        accessToken: auth.getAccessToken,
        deleteContributions: (token) =>
            client.deleteContributions(accessToken: token),
        handleContributionsDeleted: gate.handleContributionsDeleted,
      );
    } catch (error) {
      // 예상 밖 실패: 숨기지 않고 일반 실패 문장을 보이고 진단에 남긴다. 표시는 그대로다.
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: 'deletion_retry_failed',
        error: error,
      );
      message = serverRequestFailedMessage;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _message = message;
    });
    _reload();
  }

  @override
  Widget build(BuildContext context) {
    final marked = _marked == true;
    if (!marked && _message == null) return const SizedBox.shrink();
    return DeletionRetryNotice(
      showButton: marked,
      busy: _busy,
      message: _message,
      onResend: () => unawaited(_resend()),
    );
  }
}
