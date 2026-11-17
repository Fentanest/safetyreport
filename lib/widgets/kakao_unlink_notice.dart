// D296: 카카오 연결이 끊겨 공유를 껐을 때 한 번 띄우는 안내.
// 서버가 "끊겼다"고 확실히 답해 적용이 끝난 뒤에만 뜬다(CommunityGate.kakaoUnlinkNoticePending).
// 화면에는 아무것도 그리지 않고, 띄울 차례가 되면 대화상자를 연다.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../community/gate/community_gate.dart';
import '../screens/sharing_setup_screen.dart';

/// D296 문장(사용자가 쓴 글). 글자·띄어쓰기를 바꾸지 않는다.
const kakaoUnlinkNoticeText =
    '카카오 연결이 끊겨 커뮤니티 동의가 철회되었습니다. 다시 커뮤니티 신고지도에 제공하려면 동의과정을 진행해주세요.';

class KakaoUnlinkNotice extends StatefulWidget {
  const KakaoUnlinkNotice({super.key, this.gate, this.setupBuilder});

  /// 시험 주입용. null 이면 Provider 의 게이트를 쓴다.
  final CommunityGate? gate;

  /// 시험 주입용. null 이면 공유 설정 화면(지도 탭의 공유 시작과 같은 화면)을 연다.
  final WidgetBuilder? setupBuilder;

  @override
  State<KakaoUnlinkNotice> createState() => _KakaoUnlinkNoticeState();
}

class _KakaoUnlinkNoticeState extends State<KakaoUnlinkNotice> {
  CommunityGate? _gate;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _gate = widget.gate ?? Provider.of<CommunityGate?>(context, listen: false);
    _gate?.addListener(_check);
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  @override
  void dispose() {
    _gate?.removeListener(_check);
    super.dispose();
  }

  void _check() {
    final gate = _gate;
    if (gate == null || _busy || !mounted || !gate.kakaoUnlinkNoticePending) {
      return;
    }
    _busy = true;
    unawaited(_show(gate).whenComplete(() => _busy = false));
  }

  Future<void> _show(CommunityGate gate) async {
    // 띄울 차례 표시를 먼저 지운다 — 다시 열어도 또 뜨지 않는다.
    if (!await gate.takeKakaoUnlinkNotice() || !mounted) return;
    final openSetup = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: const Text(kakaoUnlinkNoticeText),
        actions: [
          TextButton(
            key: const Key('kakaoUnlinkNoticeClose'),
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('확인'),
          ),
          FilledButton(
            key: const Key('kakaoUnlinkNoticeOpenSetup'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('공유 설정으로 이동'),
          ),
        ],
      ),
    );
    if (openSetup != true || !mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: widget.setupBuilder ?? (_) => const SharingSetupScreen(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
