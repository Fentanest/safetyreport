import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../community/gate/community_gate.dart';
import '../community/reconfirmation/official_account_reconfirmation.dart';
import '../providers/report_provider.dart';
import 'sharing_setup_screen.dart';

class SharingReconfirmationCard extends StatefulWidget {
  const SharingReconfirmationCard({
    super.key,
    this.fallback,
    this.openOfficialLogin,
  });

  final Widget? fallback;
  final VoidCallback? openOfficialLogin;

  @override
  State<SharingReconfirmationCard> createState() =>
      _SharingReconfirmationCardState();
}

class _SharingReconfirmationCardState extends State<SharingReconfirmationCard> {
  OfficialAccountReconfirmation? _service;
  OfficialAccountReconfirmation? _providedService;
  ReportProvider? _provider;
  int? _epoch;
  Future<ReconfirmationCandidate?>? _candidate;
  bool _setupOpen = false;
  bool? _sharingReady;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final provider = context.watch<ReportProvider?>();
    final service = context.watch<OfficialAccountReconfirmation?>();
    final startup = context.watch<CommunityGate?>()?.sharingStartup;
    final ready = startup == null || startup == SharingStartupPhase.ready;
    if (!identical(_provider, provider) ||
        _epoch != provider?.accountConfigEpoch ||
        !identical(_providedService, service) || _sharingReady != ready) {
      _provider = provider;
      _providedService = service;
      _sharingReady = ready;
      _epoch = provider?.accountConfigEpoch;
      _service = service ??
          (provider == null
              ? null
              : OfficialAccountReconfirmation(provider: provider));
      if (!_setupOpen) _candidate = ready ? _service?.candidate() : null;
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _candidate,
    builder: (context, snapshot) {
      final candidate = snapshot.connectionState == ConnectionState.done
          ? snapshot.data
          : null;
      if (candidate == null) return widget.fallback ?? const SizedBox.shrink();
      return ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 340),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '지도 공유를 다시 확인해 주세요',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                const Text(
                  '이전에 사용하던 지도 공유가 멈춰 있어요. 지금 쓰는 계정으로 이 휴대폰에서 계속 공유할 수 있는지 확인해 주세요.',
                ),
                const SizedBox(height: 8),
                FilledButton(
                  onPressed: () async {
                    if (_setupOpen) return;
                    _setupOpen = true;
                    final login = widget.openOfficialLogin;
                    var openLogin = false;
                    final service = _service;
                    try {
                      await SharingSetupScreen.open(
                        context,
                        builder: (_) => SharingSetupScreen(
                          reconfirmation: service,
                          reconfirmationCandidate: candidate,
                          openOfficialLogin: login == null
                              ? null
                              : () => openLogin = true,
                        ),
                      );
                    } finally {
                      _setupOpen = false;
                    }
                    if (!mounted) return;
                    if (openLogin) login?.call();
                    setState(() => _candidate = _service?.candidate());
                  },
                  child: const Text('계정 확인하기'),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class SharingReconfirmationView extends StatefulWidget {
  const SharingReconfirmationView({
    super.key,
    required this.maskedUsername,
    required this.confirm,
    required this.openSharing,
    required this.openSupport,
    this.reload,
    this.initialResult,
    this.postBindReapproval = false,
    this.openOfficialLogin,
  });

  final String maskedUsername;
  final bool postBindReapproval;
  final Future<ReconfirmationResult> Function(bool Function() current) confirm;
  final VoidCallback openSharing, openSupport;
  final Future<bool> Function()? reload;
  final ReconfirmationResult? initialResult;
  final VoidCallback? openOfficialLogin;

  @override
  State<SharingReconfirmationView> createState() =>
      _SharingReconfirmationViewState();
}

class _SharingReconfirmationViewState extends State<SharingReconfirmationView> {
  late ReconfirmationResult? _result = widget.initialResult;
  bool _busy = false;
  bool _left = false;
  Timer? _countdown;

  @override
  void dispose() {
    _countdown?.cancel();
    super.dispose();
  }

  Future<void> _retryChanged() async {
    final reload = widget.reload;
    if (_busy || reload == null) return;
    setState(() => _busy = true);
    final found = await reload();
    if (!mounted || _left) return;
    setState(() {
      _busy = false;
      _result = found
          ? null
          : const ReconfirmationResult(ReconfirmationOutcome.evidence);
    });
  }

  Future<void> _confirm() async {
    if (_busy) return;
    _countdown?.cancel();
    setState(() => _busy = true);
    final result = await widget.confirm(() => mounted && !_left);
    if (!mounted || _left) return;
    final retryAt = result.retryAt;
    if (retryAt != null && retryAt.isAfter(DateTime.now())) {
      _countdown = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!retryAt.isAfter(DateTime.now())) timer.cancel();
        if (mounted) setState(() {});
      });
    }
    setState(() {
      _busy = false;
      _result = result.outcome == ReconfirmationOutcome.cancelled
          ? null
          : result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final outcome = result?.outcome;
    final wait = result?.retryAt?.difference(DateTime.now()).inSeconds;
    final message = _busy
        ? '이 휴대폰의 신고 자료와 공유 연결을 확인하고 있어요.'
        : switch (outcome) {
            ReconfirmationOutcome.saved => '이 휴대폰에서 지도 공유를 계속해요.',
            ReconfirmationOutcome.account =>
              '이 휴대폰의 신고 자료를 사용하던 계정으로 로그인해 주세요.',
            ReconfirmationOutcome.pending => '전에 시작한 계정 변경을 먼저 마쳐 주세요.',
            ReconfirmationOutcome.device =>
              '다른 휴대폰에서 공유하고 있어요. 공유 설정에서 사용 중인 기기를 확인해 주세요.',
            ReconfirmationOutcome.consent => '공유 동의를 다시 확인해 주세요.',
            ReconfirmationOutcome.evidence =>
              '이 휴대폰의 이전 연결을 확인할 수 없어 공유를 멈췄어요.',
            ReconfirmationOutcome.changed =>
              '확인하는 동안 계정이나 공유 설정이 바뀌었어요. 다시 확인해 주세요.',
            ReconfirmationOutcome.wait => '지금은 연결을 확인할 수 없어요. 잠시 뒤 다시 확인해 주세요.',
            _ when widget.postBindReapproval =>
                '이전에 연결한 안전신문고 계정 ${widget.maskedUsername}의 지도 공유가 잠시 멈춰 있어요. 현재 연결과 공유한 신고는 그대로 두고, 이 휴대폰에서 공유를 계속할 수 있는지 확인해요.',
            _ =>
              '안전신문고 계정 ${widget.maskedUsername}와 카카오 계정이 이 휴대폰의 신고 자료와 맞는지 확인해요. 연결이 확인되면 기다리던 자료를 보내요.',
          };
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _left = true;
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.postBindReapproval
                ? '이 연결로 지도 공유를 계속할까요?'
                : widget.initialResult == null
                ? '이 계정으로 지도 공유를 계속할까요?'
                : '지도 공유 연결 확인',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 12),
          Text(widget.postBindReapproval && result?.code != null
              ? '$message (${result!.code})'
              : message),
          if (!_busy && wait != null && wait > 0) ...[
            const SizedBox(height: 8),
            Text('약 ${(wait / 60).ceil()}분 뒤에 다시 확인해 주세요.'),
          ],
          const SizedBox(height: 20),
          if (_busy)
            const LinearProgressIndicator()
          else if (outcome == ReconfirmationOutcome.saved)
            FilledButton(
              onPressed: () => Navigator.maybePop(context),
              child: const Text('닫기'),
            )
          else ...[
            if (outcome == ReconfirmationOutcome.device ||
                outcome == ReconfirmationOutcome.consent)
              OutlinedButton(
                onPressed: widget.openSharing,
                child: const Text('공유 설정 보기'),
              )
            else if (outcome == ReconfirmationOutcome.evidence)
              OutlinedButton(
                onPressed: widget.openSupport,
                child: const Text('문의하기'),
              )
            else if ((outcome == ReconfirmationOutcome.account ||
                    outcome == ReconfirmationOutcome.pending) &&
                widget.openOfficialLogin != null)
              OutlinedButton(
                onPressed: widget.openOfficialLogin,
                child: const Text('로그인 화면 보기'),
              )
            else
              FilledButton(
                onPressed: wait != null && wait > 0
                    ? null
                    : outcome == ReconfirmationOutcome.changed &&
                          widget.reload != null
                    ? _retryChanged
                    : _confirm,
                child: Text(outcome == null
                    ? widget.postBindReapproval
                        ? '이 연결로 공유 계속하기'
                        : '이 계정으로 공유 계속하기'
                    : '다시 확인'),
              ),
            TextButton(
              onPressed: () => Navigator.maybePop(context),
              child: const Text('나중에'),
            ),
          ],
        ],
      ),
    );
  }
}
