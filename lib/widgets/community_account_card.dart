import '../screens/community_onboarding_screen.dart';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../community/gate/community_account_client.dart';
// 공유한 자료 전체 삭제(아직 구현하지 않는 기능)에서만 쓰던 import — 되살릴 때 함께 해제한다.
// import '../community/upload_hooks.dart';
import '../community/gate/community_gate.dart';
import '../community/gate/community_device_label.dart';
import '../community/kakao_logout.dart';
import '../providers/report_provider.dart';
import '../services/community_auth_service.dart';
import 'community_card_parts.dart';
import 'writer_reconnect_notice.dart';
import 'community_candidate_confirmation.dart';
import 'sr_snack_bar.dart';

/// 앱 전체에서 한 번만 쓰는 전역 키 — 로그인 복귀 링크는 어느 화면에서나 올 수 있어서
/// 계정 확인 창·안내를 루트 Navigator/ScaffoldMessenger 로 띄운다(`main.dart` 의 MaterialApp).
final communityAuthNavigatorKey = GlobalKey<NavigatorState>();
final communityAuthMessengerKey = GlobalKey<ScaffoldMessengerState>();

/// 설정 > Standalone "커뮤니티 계정" 카드.
class CommunityAccountCard extends StatefulWidget {
  final CommunityAuthService? service;

  /// 게이트·공유 동의 섹션용(없으면 계정 카드만 보인다).
  final CommunityGate? gate;
  final CommunityAccountClient? accountClient;

  const CommunityAccountCard({
    super.key,
    this.service,
    this.gate,
    this.accountClient,
  });

  @override
  State<CommunityAccountCard> createState() => _CommunityAccountCardState();
}

class _CommunityAccountCardState extends State<CommunityAccountCard> {
  CommunityAuthService get _svc =>
      widget.service ?? CommunityAuthService.instance;
  bool _busy = false;
  @override
  void initState() {
    super.initState();
    unawaited(_svc.load());
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 2026-09-27: 카카오 로그인은 필수(사용자 결정) — 신고 자료를 남긴 채 로그인만 푸는 "연결 해제"는 지금은 쓰지 않는다.
  // 대신 카카오 로그아웃([_logout])이 이 기기의 신고 자료를 지운다. 필요해지면 되살린다(주석 처리).
  // Future<void> _confirmDisconnect(String name) async {
  //   final ok = await showDialog<bool>(
  //     context: context,
  //     builder: (ctx) => AlertDialog(
  //       title: const Text('커뮤니티 계정 연결 해제'),
  //       content: Text(
  //         '$name 계정 연결을 이 기기에서 해제합니다. '
  //         '다른 기기의 로그인과 안전신문고 계정·신고 데이터는 그대로입니다.',
  //       ),
  //       actions: [
  //         TextButton(
  //           onPressed: () => Navigator.pop(ctx, false),
  //           child: const Text('취소'),
  //         ),
  //         FilledButton(
  //           onPressed: () => Navigator.pop(ctx, true),
  //           child: const Text('연결 해제'),
  //         ),
  //       ],
  //     ),
  //   );
  //   if (ok == true) await _run(() => _svc.disconnect());
  // }

  /// 카카오 로그아웃 — 이 기기의 신고 자료를 지운다는 안내 뒤 실행([KakaoLogout]).
  Future<void> _logout() => _run(() async {
    CommunityGate? gate = widget.gate;
    ReportProvider? reports;
    try {
      gate ??= Provider.of<CommunityGate>(context, listen: false);
    } catch (_) {}
    try {
      reports = Provider.of<ReportProvider>(context, listen: false);
    } catch (_) {}
    await KakaoLogout.confirmAndRun(
      context,
      gate: gate,
      auth: _svc,
      afterWipe: reports?.refreshAll,
    );
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final muted = cs.onSurfaceVariant;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: ValueListenableBuilder<CommunityAuthState>(
              valueListenable: _svc.state,
              builder: (context, st, _) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const CommunityCardHeader(
                      icon: Icons.forum_outlined,
                      title: '카카오 계정',
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '카카오 계정으로 커뮤니티 지도에 연결해요. 안전신문고 계정과는 별개예요.',
                      style: TextStyle(color: muted, fontSize: 12),
                    ),
                    const SizedBox(height: 12),
                    ..._body(context, st),
                  ],
                );
              },
            ),
          ),
        ),
        if (widget.gate != null && widget.accountClient != null) ...[
          const SizedBox(height: 12),
          _CommunityShareSection(
            gate: widget.gate!,
            client: widget.accountClient!,
            auth: _svc,
            busy: _busy,
            run: _run,
          ),
        ],
      ],
    );
  }

  List<Widget> _body(BuildContext context, CommunityAuthState st) {
    final cs = Theme.of(context).colorScheme;
    final muted = cs.onSurfaceVariant;
    const uploadNote = '계정만 연결해서는 신고가 공유되지 않아요.';
    switch (st.phase) {
      case CommunityAccountPhase.unconfigured:
        return [
          const CommunityStatusLine(label: '설정되지 않음'),
          const SizedBox(height: 8),
          Text(
            '이 앱에는 커뮤니티 서버 설정이 없어 연결할 수 없어요.',
            style: TextStyle(color: muted, fontSize: 12.5),
          ),
        ];
      case CommunityAccountPhase.disconnected:
        return [
          const CommunityStatusLine(label: '연결 안 됨'),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              icon: const Icon(Icons.login, size: 18),
              label: const Text('카카오 계정으로 연결'),
              onPressed: _busy ? null : () => _run(_svc.startLogin),
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: const Key('communityKakaoSwitchAccount'),
              onPressed: _busy
                  ? null
                  : () => _run(() => _svc.startLogin(switchAccount: true)),
              child: const Text('다른 카카오 계정으로 로그인'),
            ),
          ),
          const SizedBox(height: 10),
          const CommunityNoticeBox(text: uploadNote),
        ];
      case CommunityAccountPhase.awaitingBrowser:
        return [
          const CommunityStatusLine(
            label: '브라우저 로그인 대기',
            tone: CommunityTone.attention,
          ),
          const SizedBox(height: 8),
          Text(
            '브라우저에서 카카오 로그인을 마치면 앱으로 돌아와요. '
            '돌아오지 않으면 로그인을 다시 시작해 주세요.',
            style: TextStyle(color: muted, fontSize: 12.5, height: 1.4),
          ),
          const SizedBox(height: 12),
          CommunityButtonBar(
            children: [
              OutlinedButton(
                onPressed: _busy ? null : () => _run(_svc.cancelPendingLogin),
                child: const Text('취소'),
              ),
              FilledButton.icon(
                icon: const Icon(Icons.open_in_browser, size: 18),
                label: const Text('다시 시작'),
                onPressed: _busy ? null : () => _run(_svc.startLogin),
              ),
            ],
          ),
        ];
      case CommunityAccountPhase.exchanging:
        return [
          Row(
            children: [
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  '계정을 확인하는 중...',
                  style: TextStyle(color: muted, fontSize: 13),
                ),
              ),
            ],
          ),
        ];
      case CommunityAccountPhase.confirmRequired:
        return [
          CommunityCandidateConfirmation(
            service: _svc,
            enabled: !_busy,
            run: _run,
          ),
        ];
      case CommunityAccountPhase.connected:
        final a = st.account;
        return [
          const CommunityStatusLine(label: '연결됨', tone: CommunityTone.positive),
          const SizedBox(height: 10),
          CommunityInfoRow(label: '계정', value: a?.displayName ?? '-'),
          CommunityInfoRow(
            label: '연결 시각',
            value: formatCommunityTime(a?.connectedAt),
          ),
          const SizedBox(height: 8),
          Text(uploadNote, style: TextStyle(color: muted, fontSize: 12)),
          const SizedBox(height: 12),
          // "연결 해제" 버튼은 주석 처리(2026-09-27 카카오 로그인 필수) — [_logout] 참고.
          // SizedBox(
          //   width: double.infinity,
          //   child: OutlinedButton.icon(
          //     icon: const Icon(Icons.link_off, size: 18),
          //     label: const Text('연결 해제'),
          //     onPressed: _busy
          //         ? null
          //         : () => _confirmDisconnect(a?.displayName ?? '이'),
          //   ),
          // ),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              key: const Key('communityKakaoLogout'),
              icon: const Icon(Icons.logout, size: 18),
              label: const Text('카카오 로그아웃'),
              onPressed: _busy ? null : _logout,
            ),
          ),
        ];
      case CommunityAccountPhase.preparing:
        final a = st.account;
        return [
          const CommunityStatusLine(
            label: '연결 준비 중',
            tone: CommunityTone.attention,
          ),
          const SizedBox(height: 10),
          if (a != null) CommunityInfoRow(label: '계정', value: a.displayName),
          Text(
            st.notice ?? '계정 연결을 준비하고 있어요. 잠시 뒤 다시 시도해 주세요.',
            style: TextStyle(color: muted, fontSize: 12.5, height: 1.4),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            key: const Key('communityPreparationRecheck'),
            onPressed: _busy ? null : () => _run(_svc.recheckPreparation),
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
            label: Text(_busy ? '확인 중' : '다시 확인'),
          ),
        ];
      case CommunityAccountPhase.reauthRequired:
        final a = st.account;
        return [
          const CommunityStatusLine(
            label: '다시 로그인 필요',
            tone: CommunityTone.danger,
          ),
          const SizedBox(height: 10),
          if (a != null) CommunityInfoRow(label: '계정', value: a.displayName),
          Text(
            '로그인이 만료되었거나 풀렸어요. 카카오 계정으로 다시 로그인해 주세요.',
            style: TextStyle(color: muted, fontSize: 12.5, height: 1.4),
          ),
          const SizedBox(height: 12),
          CommunityButtonBar(
            children: [
              // "연결 해제"는 주석 처리(2026-09-27 카카오 로그인 필수) — 카카오 로그아웃으로 바꿨다.
              // OutlinedButton(
              //   onPressed: _busy
              //       ? null
              //       : () => _confirmDisconnect(a?.displayName ?? '이'),
              //   child: const Text('연결 해제'),
              // ),
              OutlinedButton(
                key: const Key('communityKakaoLogoutReauth'),
                onPressed: _busy ? null : _logout,
                child: const Text('카카오 로그아웃'),
              ),
              FilledButton.icon(
                icon: const Icon(Icons.login, size: 18),
                label: const Text('다시 로그인'),
                onPressed: _busy ? null : () => _run(_svc.startLogin),
              ),
            ],
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: const Key('communityKakaoSwitchAccountReauth'),
              onPressed: _busy
                  ? null
                  : () => _run(() => _svc.startLogin(switchAccount: true)),
              child: const Text('다른 카카오 계정으로 로그인'),
            ),
          ),
        ];
    }
  }
}

/// 어느 화면에서든 로그인 복귀 뒤 "이 계정으로 연결" 확인 창과 안내를 띄운다.
/// `MaterialApp.builder` 로 앱 전체를 감싼다(Navigator 바깥이므로 전역 키를 쓴다).
class CommunityAuthPrompt extends StatefulWidget {
  final Widget child;
  final CommunityAuthService? service;
  const CommunityAuthPrompt({super.key, required this.child, this.service});

  @override
  State<CommunityAuthPrompt> createState() => _CommunityAuthPromptState();
}

class _CommunityAuthPromptState extends State<CommunityAuthPrompt> {
  CommunityAuthService get _svc =>
      widget.service ?? CommunityAuthService.instance;
  int _seenNotice = 0;
  bool _dialogOpen = false;

  @override
  void initState() {
    super.initState();
    _seenNotice = _svc.state.value.noticeSerial;
    _svc.state.addListener(_onState);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onState());
  }

  @override
  void dispose() {
    _svc.state.removeListener(_onState);
    super.dispose();
  }

  void _onState() {
    final st = _svc.state.value;
    if (st.noticeSerial != _seenNotice) {
      _seenNotice = st.noticeSerial;
      final notice = st.notice;
      if (notice != null) {
        final messenger = communityAuthMessengerKey.currentState;
        if (messenger != null) {
          showSrSnackOn(messenger, notice, hideCurrent: true);
        }
      }
    }
    if (st.phase == CommunityAccountPhase.confirmRequired &&
        st.candidate != null &&
        !_dialogOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _showConfirm());
    }
  }

  Future<void> _showConfirm() async {
    if (_dialogOpen) return;
    final st = _svc.state.value;
    final c = st.candidate;
    final ctx = communityAuthNavigatorKey.currentContext;
    if (c == null ||
        ctx == null ||
        st.phase != CommunityAccountPhase.confirmRequired) {
      return;
    }
    _dialogOpen = true;
    try {
      final ok = await showDialog<bool>(
        context: ctx,
        barrierDismissible: false,
        builder: (dctx) => CommunityConfirmDialog(
          displayName: c.displayName,
          replacingName: c.isDifferentAccount
              ? (st.account?.displayName ?? '다른')
              : null,
        ),
      );
      // 창이 떠 있는 동안 카드에서 먼저 처리했으면 아무것도 안 한다(서비스가 무시).
      if (ok == true) {
        await _svc.confirmCandidate();
      } else if (ok == false) {
        await _svc.cancelCandidate();
      }
    } finally {
      _dialogOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 공유 동의·연결 기기 섹션 (설정 카드 하단).
///
/// - 동의 상태·정책 버전 표시, 철회(확인 대화상자 → `consent-revoke` → 즉시 게이트 복귀).
///   응답이 `stale_grant`(409)면 status 를 다시 받아 현재 grant 로 다시 요청한다.
///   성공 응답의 `lineage_active:false` 를 확인한 뒤에만 "철회됨"으로 표시한다.
/// - `공유한 자료 삭제 요청`: 아직 구현하지 않는 기능이라 버튼·확인 창을 주석 처리했다(2026-09-27).
/// - 연결 기기(writer) 상태·전환.
class _CommunityShareSection extends StatefulWidget {
  const _CommunityShareSection({
    required this.gate,
    required this.client,
    required this.auth,
    required this.busy,
    required this.run,
  });

  final CommunityGate gate;
  final CommunityAccountClient client;
  final CommunityAuthService auth;
  final bool busy;
  final Future<void> Function(Future<void> Function() action) run;

  @override
  State<_CommunityShareSection> createState() => _CommunityShareSectionState();
}

class _CommunityShareSectionState extends State<_CommunityShareSection> {
  String? _message;
  String? _deviceName;

  CommunityGate get _gate => widget.gate;

  @override
  void initState() {
    super.initState();
    _gate.addListener(_onGate);
    _loadDeviceName();
  }

  Future<void> _loadDeviceName() async {
    final name = await CommunityDeviceLabel.read();
    if (mounted) setState(() => _deviceName = name);
  }

  @override
  void dispose() {
    _gate.removeListener(_onGate);
    super.dispose();
  }

  void _onGate() {
    if (mounted) setState(() {});
  }

  static const deleteRequestUrl =
      'https://safeauth.worklazy.net/delete-account.html';

  Future<void> _openDeleteRequest() async {
    var ok = false;
    try {
      ok = await launchUrl(
        Uri.parse(deleteRequestUrl),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {}
    if (!ok && mounted) {
      showSrSnack(context, '브라우저를 열지 못했습니다.', kind: SrSnackKind.error);
    }
  }

  Future<void> _revoke() async {
    final grantId = _gate.lastStatus?.consentGrantId;
    if (grantId == null || grantId.isEmpty) {
      setState(() => _message = '철회할 동의 정보를 찾지 못했어요.');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('신고내용 공유 동의 철회'),
        content: const Text(
          '철회하면 지도 서비스에 보낸 신고 원문이 삭제되고, 앱은 카카오 로그인부터 다시 시작해요. 이 휴대폰에 저장된 신고는 그대로 남고, 같은 카카오 계정으로 다시 동의하면 이어서 쓸 수 있어요.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('철회'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await widget.run(() async {
      await _gate.recordLocalRevocation(client: widget.client);
      await _gate.retryRevocation(client: widget.client);
    });
  }

  // 공유한 자료 전체 삭제(contributions-delete)는 아직 구현하지 않는 기능이다(2026-09-27 결정). 되살릴 때 이 주석을 해제한다.
  // Future<void> _delete() async {
  //   final controller = TextEditingController();
  //   final ok = await showDialog<bool>(
  //     context: context,
  //     builder: (ctx) => AlertDialog(
  //       title: const Text('공유한 자료 삭제 요청'),
  //       content: Column(
  //         mainAxisSize: MainAxisSize.min,
  //         crossAxisAlignment: CrossAxisAlignment.start,
  //         children: [
  //           const Text(
  //             '공개 지도와 통계에서 공유한 자료를 삭제합니다. '
  //             '삭제 전에 수집한 사본은 다시 올릴 수 없습니다. '
  //             '계속하려면 아래에 DELETE_MY_SHARED_REPORTS 를 입력하세요.',
  //             style: TextStyle(fontSize: 13),
  //           ),
  //           const SizedBox(height: 12),
  //           TextField(
  //             controller: controller,
  //             decoration: const InputDecoration(
  //               border: OutlineInputBorder(),
  //               hintText: 'DELETE_MY_SHARED_REPORTS',
  //             ),
  //           ),
  //         ],
  //       ),
  //       actions: [
  //         TextButton(
  //           onPressed: () => Navigator.pop(ctx, false),
  //           child: const Text('취소'),
  //         ),
  //         FilledButton(
  //           onPressed: () => Navigator.pop(
  //             ctx,
  //             controller.text.trim() == 'DELETE_MY_SHARED_REPORTS',
  //           ),
  //           child: const Text('삭제 요청'),
  //         ),
  //       ],
  //     ),
  //   );
  //   controller.dispose();
  //   if (ok != true) {
  //     if (ok == false && mounted) {
  //       setState(() => _message = '확인 문구가 일치하지 않습니다.');
  //     }
  //     return;
  //   }
  //   await widget.run(() async {
  //     final token = await _token();
  //     if (token == null || token.isEmpty) {
  //       setState(() => _message = '로그인이 필요합니다.');
  //       return;
  //     }
  //     try {
  //       // 로컬 표시 → 중앙 삭제 → 로컬 적용(Sol 2차 H-03a). 표시를 못 쓰면 중앙 삭제를 요청하지 않는다.
  //       final outcome = await CommunityUploadHooks.requestDeletion(
  //           () => widget.client.deleteContributions(accessToken: token));
  //       // 'done'·'local_pending' 은 중앙 삭제가 끝난 경우 — 정리 결과(남은 표시 여부)에 맞춰 안내한다(Sol 4차 1).
  //       var cleaned = true;
  //       if (outcome == 'done' || outcome == 'local_pending') {
  //         cleaned = await _gate.handleContributionsDeleted();
  //       }
  //       if (mounted) {
  //         setState(() => _message = deletionOutcomeMessage(outcome, cleaned: cleaned));
  //       }
  //     } on CommunityAccountError catch (e) {
  //       if (mounted) setState(() => _message = e.message);
  //     }
  //   });
  // }

  Future<void> _openConsentScreen() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => CommunityOnboardingScreen(
          auth: widget.auth,
          gate: _gate,
          accountClient: widget.client,
          returnable: true,
        ),
      ),
    );
    // 로그인·동의를 마치고 돌아오면 지금 상태를 다시 읽는다.
    if (mounted) unawaited(_gate.refreshNow(silent: true));
  }

  List<Widget> _consentButtons() {
    final onTap = widget.busy ? null : _openConsentScreen;
    switch (consentEntryKind(
      _gate.state.state,
      _gate.clientServerCheckPending,
    )) {
      case ConsentEntryKind.needsConsent:
        return [FilledButton(onPressed: onTap, child: const Text('공유 동의 확인'))];
      case ConsentEntryKind.waiting:
        return [
          OutlinedButton(
            onPressed: widget.busy ? null : () => unawaited(_gate.refreshNow()),
            child: const Text('다시 확인'),
          ),
          OutlinedButton(onPressed: onTap, child: const Text('동의 내용 보기')),
        ];
      case ConsentEntryKind.view:
        return [
          OutlinedButton(onPressed: onTap, child: const Text('동의 내용 보기')),
        ];
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _gate.lastStatus;
    final consentState = status == null || status.requiredPolicyVersion.isEmpty
        ? '확인 필요'
        : switch (status.consentState) {
            'active' =>
              hasCurrentConsent(status.toGateInput()) ? '동의함' : '다시 동의 필요',
            'revoked' || 'none' || 'missing' => '동의 안 함',
            'outdated' => '다시 동의 필요',
            _ => '확인 필요',
          };
    final policyVersion = status?.consentPolicyVersion ?? '-';
    final connection = status?.connection;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const CommunityCardHeader(
              icon: Icons.share_outlined,
              title: '신고내용 공유',
            ),
            const SizedBox(height: 10),
            CommunityInfoRow(label: '동의 상태', value: consentState),
            CommunityInfoRow(label: '정책 버전', value: policyVersion),
            if (connection != null)
              CommunityInfoRow(
                label: '연결한 휴대폰',
                value: CommunityDeviceLabel.connectionDisplayName(
                  connection,
                  _deviceName,
                ),
              ),
            WriterReconnectNotice(gate: _gate),
            if (_gate.writerConflict != null) ...[
              const SizedBox(height: 8),
              const CommunityNoticeBox(
                icon: Icons.warning_amber_rounded,
                tone: CommunityTone.danger,
                text: '다른 휴대폰이 이 신고자 이름으로 공유하고 있어요.',
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: widget.busy
                      ? null
                      : () => widget.run(() => _gate.requestTakeover()),
                  child: const Text('이 휴대폰으로 공유 옮기기'),
                ),
              ),
            ],
            if (_gate.clientServerCheckPending) ...[
              const SizedBox(height: 8),
              const CommunityNoticeBox(
                icon: Icons.sync_problem,
                tone: CommunityTone.neutral,
                text: '서버 연결 대기: 연결한 서버의 동의 상태를 확인하지 못했어요. 연결되면 자동으로 다시 확인해요.',
              ),
            ],
            if (_message != null) ...[
              const SizedBox(height: 8),
              Text(_message!, style: const TextStyle(fontSize: 12.5)),
            ],
            const SizedBox(height: 12),
            CommunityButtonBar(
              children: [
                ..._consentButtons(),
                OutlinedButton(
                  onPressed: widget.busy ? null : _revoke,
                  child: const Text('동의 철회'),
                ),
                // 계정·서버 자료 삭제 요청은 앱 안에서 처리하지 않고 웹 안내 페이지로 연결한다(Play 계정 삭제 요건의 앱 안 경로).
                OutlinedButton(
                  onPressed: widget.busy ? null : _openDeleteRequest,
                  child: const Text('계정·자료 삭제 요청'),
                ),
                // 공유한 자료 전체 삭제(contributions-delete)는 아직 구현하지 않는 기능이다(2026-09-27 결정). 되살릴 때 이 주석을 해제한다.
                // OutlinedButton(
                //   onPressed: widget.busy ? null : _delete,
                //   child: const Text('공유한 자료 삭제 요청'),
                // ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 계정 확인 창(Standalone 복귀 직후). 뒤로 가기로 닫히지 않는다 — 둘 중 하나를 고른다.
class CommunityConfirmDialog extends StatelessWidget {
  final String displayName;
  final String? replacingName;
  const CommunityConfirmDialog({
    super.key,
    required this.displayName,
    this.replacingName,
  });

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: const Text('이 계정으로 연결할까요?'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CommunityInfoRow(label: '카카오 계정', value: displayName),
              const SizedBox(height: 8),
              if (replacingName != null) ...[
                CommunityNoticeBox(
                  icon: Icons.warning_amber_rounded,
                  tone: CommunityTone.danger,
                  text: '지금 연결된 $replacingName 계정이 이 계정으로 바뀌어요.',
                ),
                const SizedBox(height: 8),
              ],
              const Text(
                '계정만 연결해서는 신고가 공유되지 않아요.',
                style: TextStyle(fontSize: 12.5),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('이 계정으로 연결'),
          ),
        ],
      ),
    );
  }
}

/// 설정 > 신고내용 공유 카드의 동의 버튼 종류.
/// - [needsConsent]: 동의를 새로 하거나 다시 해야 해서 '공유 동의 확인'을 눈에 띄게 보인다(로그인이 필요한 경우 포함).
/// - [waiting]: 서버가 잠시 응답하지 않아(연결 장애 포함) 상태를 모르는 때. 동의를 요구하지 않고 '다시 확인'을 먼저 보인다.
/// - [view]: 이미 동의했고 정상일 때. 동의 내용·상태를 언제든 볼 수 있게 '동의 내용 보기'만 보인다.
enum ConsentEntryKind { needsConsent, waiting, view }

ConsentEntryKind consentEntryKind(String gateState, bool serverCheckPending) {
  if (serverCheckPending ||
      gateState == 'verification_required' ||
      gateState == 'cloud_unavailable') {
    return ConsentEntryKind.waiting;
  }
  if (gateState == 'ok') return ConsentEntryKind.view;
  return ConsentEntryKind.needsConsent;
}
