import 'package:flutter/material.dart';

import '../models/app_mode.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';

/// 실행 모드 표시(D-03). primary 가 두 모드 공통이 되면서 모드 구분을 이 배지가 맡는다.
class ModeBadge extends StatelessWidget {
  final AppMode mode;
  final bool isDemo;

  const ModeBadge({super.key, required this.mode, this.isDemo = false});

  @override
  Widget build(BuildContext context) {
    final isStandalone = mode == AppMode.standalone;
    // 이 휴대폰에서 직접 쓰는 일반 화면에는 표시하지 않는다. 체험(데모)과 옛 연결 방식일 때만 보인다.
    if (isStandalone && !isDemo) return const SizedBox.shrink();
    final sr = context.sr;
    final base = isStandalone ? sr.modeStandalone : sr.modeClient;
    final tone = StatusTone.of(
      base,
      brightness: Theme.of(context).brightness,
      surface: sr.background,
    );
    final label = isStandalone ? '체험 중' : '연결해서 사용';
    return Semantics(
      label: '상태 $label',
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: tone.background,
          border: Border.all(color: tone.border),
          borderRadius: BorderRadius.circular(SrRadius.pill),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isStandalone ? Icons.phone_android_rounded : Icons.dns_rounded,
              size: 13,
              color: tone.foreground,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: tone.foreground,
                  fontSize: SrFontSize.caption,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
