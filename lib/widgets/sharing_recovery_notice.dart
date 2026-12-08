// "동의는 했는데 막혔던" 사용자의 안내 1회 + 확인 카드(대시보드).
// 확인하면 영속 의도를 남기고 원래 동의의 미완료 전체 확인·전송을 시작한다.
// 개인 사용은 안내·서버 응답 완료에 묶지 않는다.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../community/community_store.dart';
import '../community/gate/community_gate.dart';
import '../community/sharing/sharing_assembly.dart';
import '../community/sharing/sharing_recovery.dart';
import '../providers/report_provider.dart';
import '../screens/settings_screen.dart';
import '../screens/sharing_setup_screen.dart';
import '../services/server_error_message.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';

class SharingRecoveryNotice extends StatefulWidget {
  const SharingRecoveryNotice({
    super.key,
    this.starter,
    this.progressReader,
    this.sessionFingerprint,
    this.dbOwner,
    this.store,
    this.localDatasetId,
    this.recordConsent,
    this.sessionOwnerId,
  });

  final ShareUploadStarter? starter;
  final ShareProgressReader? progressReader;
  final Future<String?> Function()? sessionFingerprint;

  /// 시험 주입용 공유 서버 사용자 UUID. null이면 실제 세션에서 읽는다.
  final Future<String?> Function()? sessionOwnerId;
  final Future<String?> Function()? dbOwner;
  final CommunityStore? store;

  /// 시험 주입용 로컬 관측 기록. null이면 실제 저장소에 쓴다.
  final Future<void> Function(ShareUploadScope scope)? recordConsent;

  /// 시험 주입용 로컬 데이터셋 ID. null이면 저장소에서 읽는다.
  final String? localDatasetId;

  @override
  State<SharingRecoveryNotice> createState() => _SharingRecoveryNoticeState();
}

class _SharingRecoveryNoticeState extends State<SharingRecoveryNotice> {
  Future<bool>? _visible;
  bool _confirming = false;
  String? _message;

  /// 확인 뒤 막힌 이유(없으면 확인 버튼). 이유마다 실제로 할 일을 보인다.
  SharingRecoveryOutcome? _blocked;
  CommunityGate? _gate;

  @override
  void initState() {
    super.initState();
    _gate = Provider.of<CommunityGate?>(context, listen: false);
    if (_gate == null) {
      // 게이트 없이 단독으로 띄운 화면(시험·미리보기)에서는 보이지 않는다.
      _visible = Future.value(false);
      return;
    }
    _refresh();
    _gate!.addListener(_refresh);
  }

  @override
  void dispose() {
    _gate?.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    final gate = _gate;
    if (!mounted || gate == null) return;
    if (!gate.canEnter && (gate.localCheckPending || gate.isChecking)) {
      // 게이트 확인 전이면 과거 동의 이력만으로 복구 카드를 띄우지 않는다.
      // 확인이 끝나 상태가 바뀌면 리스너가 다시 평가한다(이슈 157).
      setState(() {
        _visible = Future.value(false);
      });
      return;
    }
    final username = context.read<ReportProvider>().standaloneUsername;
    setState(() {
      _visible = SharingRecovery.shouldShow(
        gate: gate,
        store: widget.store,
        sessionFingerprint: widget.sessionFingerprint,
        sessionOwnerId: widget.sessionOwnerId,
        dbOwner: widget.dbOwner,
        starter: widget.starter,
        progressReader: widget.progressReader,
        officialUsername: username,
        localDatasetId: widget.localDatasetId,
      );
    });
  }

  Future<void> _confirm() async {
    if (_confirming) return;
    final gate = context.read<CommunityGate>();
    final username = context.read<ReportProvider>().standaloneUsername;
    setState(() {
      _confirming = true;
      _message = null;
      _blocked = null;
    });
    try {
      final store = widget.store ?? await CommunityStore.open();
      final outcome = await SharingRecovery.confirm(
        gate: gate,
        store: store,
        officialUsername: username,
        starter: widget.starter,
        sessionFingerprint: widget.sessionFingerprint,
        sessionOwnerId: widget.sessionOwnerId,
        localDatasetId: widget.localDatasetId,
        recordConsent: widget.recordConsent,
      );
      if (!mounted) return;
      switch (outcome) {
        case SharingRecoveryStarted():
          _refresh();
        case SharingRecoveryNeedsConsent():
          setState(() {
            _blocked = outcome;
            _message = '공유하려면 동의를 다시 확인해야 해요.';
          });
        case SharingRecoveryNeedsOfficialLogin():
          setState(() {
            _blocked = outcome;
            _message = '공유를 시작하려면 안전신문고 로그인이 필요해요.';
          });
        case SharingRecoveryBlocked(:final code):
          setState(() {
            _blocked = outcome;
            _message = serverErrorMessage(
              code,
              fallback: '지금은 공유를 시작할 수 없는 상태예요. 공유 설정에서 확인해 주세요.',
            );
          });
        case SharingRecoveryCheckFailed():
          setState(
            () => _message = '지금은 서버를 확인하지 못했어요. 잠시 뒤 다시 눌러 주세요.',
          );
        case SharingRecoveryPendingSetup():
          setState(
            () => _message = '공유 시작을 준비하고 있어요. 다음 업데이트 뒤에 이어서 할 수 있어요.',
          );
        case SharingRecoveryFailed():
          setState(() => _message = '지금은 시작하지 못했어요. 잠시 뒤 다시 눌러 주세요.');
      }
    } catch (_) {
      if (mounted) {
        setState(() => _message = '지금은 시작하지 못했어요. 잠시 뒤 다시 눌러 주세요.');
      }
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<bool>(
      future: _visible,
      builder: (context, snapshot) {
        if (snapshot.data != true) return const SizedBox.shrink();
        return Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: context.sr.surfaceAlt,
            borderRadius: BorderRadius.circular(SrRadius.lg),
            border: Border.all(color: context.sr.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '이제 앱을 계속 사용할 수 있어요. 전에 동의한 자료 공유를 시작하려고 신고를 전체 확인해요. 확인된 신고부터 차례로 전송해요.',
                style: TextStyle(fontSize: 13, height: 1.6),
              ),
              const SizedBox(height: 12),
              if (_blocked is SharingRecoveryNeedsOfficialLogin)
                FilledButton(
                  key: const Key('sharingRecoveryOfficialLogin'),
                  // 앱의 안전신문고 재로그인 경로(auth_status_notice의 '재로그인'과 같은 화면).
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) =>
                            const SettingsScreen(openReloginOnStart: true),
                      ),
                    );
                  },
                  child: const Text('안전신문고 로그인하기'),
                )
              else if (_blocked != null)
                FilledButton(
                  key: const Key('sharingRecoveryOpenSetup'),
                  onPressed: () {
                    unawaited(SharingSetupScreen.open(context));
                  },
                  child: const Text('공유 설정으로 이동'),
                )
              else
                FilledButton(
                  key: const Key('sharingRecoveryConfirm'),
                  onPressed: _confirming ? null : _confirm,
                  child: Text(_confirming ? '시작하는 중...' : '확인'),
                ),
              if (_message != null) ...[
                const SizedBox(height: 8),
                Text(
                  _message!,
                  style: TextStyle(
                    fontSize: 12,
                    color: context.sr.textSecondary,
                    height: 1.5,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}
