import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../community/gate/community_account_client.dart';
// 공유한 자료 전체 삭제(아직 구현하지 않는 기능)에서만 쓰던 import — 되살릴 때 함께 해제한다.
// import '../community/upload_hooks.dart';
import '../community/gate/community_gate.dart';
import '../community/gate/community_device_label.dart';
import '../screens/sharing_setup_screen.dart';
import '../services/community_auth_service.dart';
import 'community_card_parts.dart';
import 'writer_reconnect_notice.dart';
import 'device_sharing_status.dart';
import 'sr_snack_bar.dart';

/// 앱 전체에서 한 번만 쓰는 전역 키 — 로그인 복귀 링크는 어느 화면에서나 올 수 있어서
/// 계정 확인 창·안내를 루트 Navigator/ScaffoldMessenger 로 띄운다(`main.dart` 의 MaterialApp).
final communityAuthNavigatorKey = GlobalKey<NavigatorState>();
final communityAuthMessengerKey = GlobalKey<ScaffoldMessengerState>();

/// 커뮤니티 공유 카드의 상태 안내 문구. null 이면 그릴 문구가 없다.
///
/// 같은 상태를 지도·대시보드의 [WriterReconnectNotice] 도 보여 준다. 그 안내가 같은
/// 카드 안(아래 공유 섹션)에 이미 있으면 같은 문장을 두 번 적지 않는다.
String? deviceSharingGuidance(
  GateState sharing, {
  required bool checking,
  bool writerNoticeInCard = false,
}) {
  if (checking) {
    return '확인이 끝나면 지도 탭의 "지도에 자료 공유하기"에서 공유를 시작할 수 있어요.';
  }
  return switch (sharing.state) {
    'sharing_startup_unavailable' => '이 휴대폰의 공유 준비를 마치지 못했어요.',
    sharingRepairRequiredState => sharingRepairGuidance,
    'writer_superseded' => writerNoticeInCard
        ? null
        : WriterReconnectNotice.message,
    'writer_conflict' => writerNoticeInCard
        ? null
        : WriterReconnectNotice.conflictMessage,
    _ => '지도 탭의 "지도에 자료 공유하기"에서 공유를 시작할 수 있어요. 공유하지 않아도 앱을 계속 쓸 수 있어요.',
  };
}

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
    if (widget.gate == null) unawaited(_svc.load());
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

  // D219: 설정에서는 연동(카카오 로그인·동의)을 시작하지 않는다. 연동 진입은
  // 지도 탭의 공유 버튼 하나뿐이다. 이 카드는 연동 중이면 공유 중 표시를,
  // 아니면 지도 탭 안내만 보인다. 예전 연결 해제·로그아웃 버튼은 없앴다.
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
            child: DeviceSharingStatusBuilder(
              gate: widget.gate,
              builder: (context, sharing) {
                final checking = deviceSharingChecking(sharing);
                // 아래 공유 섹션이 같은 안내(버튼 포함)를 그리면 문장을 두 번 적지 않는다.
                final guidance = deviceSharingGuidance(
                  sharing,
                  checking: checking,
                  writerNoticeInCard:
                      widget.accountClient != null &&
                      widget.gate?.canEnter == true,
                );
                final guidanceStyle = TextStyle(
                  color: muted,
                  fontSize: 12.5,
                  height: 1.5,
                );
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const CommunityCardHeader(
                      icon: Icons.forum_outlined,
                      title: '커뮤니티 공유',
                    ),
                    const SizedBox(height: 4),
                    if (sharing.canEnter) ...[
                      const CommunityStatusLine(
                        label: '공유 중',
                        tone: CommunityTone.positive,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '지도 탭의 커뮤니티 지도에 내 신고가 함께 보여요.',
                        style: TextStyle(color: muted, fontSize: 12.5),
                      ),
                    ] else ...[
                      if (sharing.state == 'kakao_reauth_required') ...[
                        const CommunityStatusLine(
                          label: '다시 로그인 필요',
                          tone: CommunityTone.attention,
                        ),
                        const SizedBox(height: 4),
                      ],
                      if (checking)
                        Text(
                          '이 휴대폰의 공유 상태를 확인하고 있어요.',
                          style: guidanceStyle,
                        ),
                      if (guidance != null)
                        Text(guidance, style: guidanceStyle),
                      if (sharing.state == sharingRepairRequiredState)
                        TextButton(
                          onPressed: () => SharingSetupScreen.open(context),
                          child: const Text('지도에 자료 공유하기'),
                        ),
                    ],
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
    if (!mounted) return;
    final st = _svc.state.value;
    if (st.noticeSerial != _seenNotice) {
      _seenNotice = st.noticeSerial;
      final notice = st.notice;
      if (notice != null) {
        final messenger = communityAuthMessengerKey.currentState;
        if (messenger != null) {
          showSrSnackOn(
            messenger,
            notice,
            infoReplacementKey: 'community-auth-notice',
            isInfoRelevant: () =>
                mounted &&
                _svc.state.value.noticeSerial == st.noticeSerial &&
                _svc.state.value.phase == st.phase &&
                _svc.state.value.notice == notice,
          );
        }
      }
    }
    if (st.generalCandidate case final candidate? when !_dialogOpen) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _showConfirm(candidate),
      );
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  Future<void> _showConfirm(CommunityCandidate candidate) async {
    if (!mounted || _dialogOpen) return;
    final st = _svc.state.value;
    final ctx = communityAuthNavigatorKey.currentContext;
    if (ctx == null || !identical(st.generalCandidate, candidate)) return;
    _dialogOpen = true;
    try {
      final ok = await showDialog<bool>(
        context: ctx,
        barrierDismissible: false,
        builder: (dctx) => CommunityConfirmDialog(
          displayName: candidate.displayName,
          replacingName: candidate.isDifferentAccount
              ? (st.account?.displayName ?? '다른')
              : null,
        ),
      );
      if (!mounted ||
          !identical(_svc.state.value.generalCandidate, candidate)) {
        return;
      }
      if (ok == true) {
        await _svc.confirmCandidate(expected: candidate);
      } else if (ok == false) {
        await _svc.cancelCandidate(expected: candidate);
      }
    } finally {
      _dialogOpen = false;
      if (mounted && !identical(_svc.state.value.generalCandidate, candidate)) {
        _onState();
      }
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

  /// 철회 실패 뒤 다시 시도할 수 있게 남긴다. 성공·진행이면 게이트가 바뀌어
  /// 섹션이 달라진다.
  bool _revokeFailed = false;

  CommunityGate get _gate => widget.gate;

  @override
  void initState() {
    super.initState();
    _gate.addListener(_onGate);
    widget.auth.state.addListener(_onGate);
    _loadDeviceName();
  }

  Future<void> _loadDeviceName() async {
    final name = await CommunityDeviceLabel.read();
    if (mounted) setState(() => _deviceName = name);
  }

  @override
  void dispose() {
    _gate.removeListener(_onGate);
    widget.auth.state.removeListener(_onGate);
    super.dispose();
  }

  void _onGate() {
    if (mounted) setState(() {});
  }

  /// 기다리는 철회를 이 휴대폰의 로그인으로 마칠 수 없는 상태: 세션이 없거나
  /// 다시 로그인해야 한다. 로그인 진행 중·준비 중은 끊긴 것으로 보지 않는다.
  bool get _kakaoLoginLost => const {
    CommunityAccountPhase.disconnected,
    CommunityAccountPhase.reauthRequired,
  }.contains(widget.auth.state.value.phase);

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
    var grantId = _gate.lastStatus?.consentGrantId;
    if (grantId == null || grantId.isEmpty) {
      // 동의 정보를 아직 받지 못했다: 다시 시도할 철회가 없으니 '다시 시도'를 띄우지 않는다
      // (P3-13). 상태를 한 번 다시 받아 보고, 받으면 그대로 철회를 이어 간다.
      try {
        await _gate.refreshNow(silent: true);
      } catch (error) {
        if (mounted) setState(() => _message = _revokeFailureText(error));
        return;
      }
      grantId = _gate.lastStatus?.consentGrantId;
      if (grantId == null || grantId.isEmpty) {
        if (mounted) {
          setState(() {
            _message = '동의 정보를 불러오지 못했어요. 잠시 뒤 다시 눌러 주세요.';
            _revokeFailed = false;
          });
        }
        return;
      }
      if (!mounted) return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('동의를 철회할까요?'),
        content: const Text(
          '철회하면 지도 서비스에 보낸 신고 내용이 지워져요. 휴대폰에 저장된 신고는 그대로 남고, 앱도 계속 쓸 수 있어요. 다시 공유하려면 지도 탭에서 다시 시작하면 돼요.',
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
    setState(() {
      _revokeFailed = false;
      _message = null;
    });
    // 실패는 조용히 넘기지 않는다. 실패로 보이고 다시 시도할 수 있게 둔다.
    try {
      await widget.run(() async {
        await _gate.recordLocalRevocation(client: widget.client);
        await _gate.retryRevocation(client: widget.client);
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _message = _revokeFailureText(error);
          _revokeFailed = true;
        });
      }
    }
  }

  /// 철회 실패 안내는 원인대로 쓴다: 연결·서버 문제만 인터넷 확인을 권한다.
  static String _revokeFailureText(Object error) {
    final network =
        error is SocketException ||
        error is TimeoutException ||
        (error is CommunityAccountError && error.serviceUnavailable);
    return network
        ? '공유 끊기에 실패했어요. 인터넷을 확인하고 다시 시도해 주세요.'
        : '공유 끊기에 실패했어요. 다시 시도해 주세요. (${error.runtimeType})';
  }

  /// 철회 재시도(진행 중·실패 뒤). 성공하면 게이트가 바뀌어 섹션이 사라진다.
  Future<void> _retryRevoke() async {
    setState(() {
      _revokeFailed = false;
      _message = null;
    });
    try {
      await widget.run(() => _gate.retryRevocation(client: widget.client));
    } catch (error) {
      if (mounted) {
        setState(() {
          _message = _revokeFailureText(error);
          _revokeFailed = true;
        });
      }
    }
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

  @override
  Widget build(BuildContext context) {
    // D219: 공유 중인 폰에만 공유 섹션을 보인다. 철회 진행·실패 중에도 보인다
    // (진행 안내·다시 시도). 그 밖에는 숨긴다(위 안내 카드가 맡는다).
    final revoking = _gate.state.state == 'revoke_pending';
    final active = _gate.canEnter;
    if (!active && !revoking && !_revokeFailed) {
      return const SizedBox.shrink();
    }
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
            if (revoking) ...[
              const SizedBox(height: 8),
              Text(
                // D292-1: 카카오 로그인이 끊긴 채(세션 없음·다시 로그인 필요, 계정이
                // 지워진 경우 포함) 기다리는 철회는 저절로 끝나지 않는다 — 다시
                // 로그인해야 끝난다(CommunityReset.attempt·finishIfRejoined).
                _kakaoLoginLost
                    ? '카카오 로그인이 끊겨 공유 끊기를 마치지 못했어요. 지도 탭에서 카카오로 다시 로그인하면 끝나요.'
                    : '공유를 끊는 중이에요. 서버에서 확인되면 끝나요. 앱은 계속 쓸 수 있어요.',
                key: const Key('communityRevokePendingLine'),
                style: const TextStyle(fontSize: 12.5),
              ),
            ],
            const SizedBox(height: 12),
            CommunityButtonBar(
              children: [
                // 실패 뒤에는 철회 대신 다시 시도를 보인다(중복 진입 방지).
                if (active && !_revokeFailed)
                  OutlinedButton(
                    onPressed: widget.busy ? null : _revoke,
                    child: const Text('동의 철회'),
                  ),
                if (_revokeFailed)
                  OutlinedButton(
                    onPressed: widget.busy ? null : _retryRevoke,
                    child: const Text('다시 시도'),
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
