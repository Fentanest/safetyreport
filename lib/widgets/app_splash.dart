import 'package:flutter/material.dart';

import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';

/// 스타팅 화면(2026-10-24 사용자 결정 A안, `docs/plans/2026-10-24-mobile-unification-plan.md` 1절).
/// 테마 배경 + 아이콘 뒤 브랜드색 방사형 그라데이션, 앱 이름·소개, 아래 진행 막대·상태 문구·비공식 고지.
/// 진행률을 모르므로 막대는 불확정으로 그린다. 최소 표시 시간을 두지 않는다.
class AppSplash extends StatelessWidget {
  const AppSplash({super.key, this.status, this.details = const []});

  /// 진행 막대 아래 문구. null 이면 "불러오는 중…".
  final String? status;

  /// 상태 문구 아래 작은 글씨 줄(DB 최적화 단계 기록 등). 최대 3줄.
  final List<String> details;

  static const iconAsset = 'assets/branding/app_icon.png';

  @override
  Widget build(BuildContext context) {
    final sr = context.sr;
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    return Scaffold(
      body: SizedBox.expand(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: const Alignment(0, -0.32),
              radius: 0.75,
              colors: [
                sr.brand.withValues(alpha: dark ? 0.22 : 0.12),
                theme.scaffoldBackgroundColor,
              ],
            ),
          ),
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Column(
                children: [
                  const Spacer(flex: 5),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(SrRadius.xxl),
                    child: Image.asset(
                      iconAsset,
                      width: 112,
                      height: 112,
                      excludeFromSemantics: true,
                    ),
                  ),
                  const SizedBox(height: 28),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: '나만의 ',
                            style: TextStyle(color: sr.textPrimary),
                          ),
                          TextSpan(
                            text: '안전신문고',
                            style: TextStyle(color: theme.colorScheme.primary),
                          ),
                        ],
                      ),
                      style: const TextStyle(
                        fontSize: 30,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.5,
                        height: 1.2,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '내가 접수한 신고의 처리 결과를 한눈에',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 15, color: sr.textSecondary),
                  ),
                  const Spacer(flex: 6),
                  SizedBox(
                    width: 132,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(SrRadius.pill),
                      child: LinearProgressIndicator(
                        minHeight: 4,
                        backgroundColor: sr.border,
                        color: theme.colorScheme.primary,
                        semanticsLabel: status ?? '불러오는 중',
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    status ?? '불러오는 중…',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, color: sr.textSecondary),
                  ),
                  if (details.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      details.take(3).join('\n'),
                      textAlign: TextAlign.center,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: sr.textSecondary),
                    ),
                  ],
                  const SizedBox(height: 36),
                  Text(
                    '안전신문고 비공식 앱',
                    style: TextStyle(fontSize: 12, color: sr.textDisabled),
                  ),
                  const SizedBox(height: 20),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
