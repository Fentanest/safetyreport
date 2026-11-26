import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../community/gate/community_gate.dart';
import '../community/gate/personal_access.dart';
import '../models/app_mode.dart';
import '../providers/report_provider.dart';
import '../screens/settings_screen.dart';
import '../services/standalone_auth_service.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';

String _fmt(DateTime t) =>
    '${t.month}/${t.day} ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// Standalone 에서 자동 로그인으로 해결할 수 없을 때(비밀번호 거부·로그인 정보 없음)만 보이는 경고.
/// 대시보드·동기화 화면 맨 위. 네트워크·점검 같은 일시 오류에는 띄우지 않는다.
class ReloginRequiredBanner extends StatelessWidget {
  const ReloginRequiredBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final (appMode, isDemo, configured) = context
        .select<ReportProvider, (AppMode, bool, bool)>(
          (p) => (p.appMode, p.isStandaloneDemo, p.isConfigured),
        );
    if (appMode != AppMode.standalone || isDemo) {
      return const SizedBox.shrink();
    }
    final gate = context.watch<CommunityGate?>();
    final missingSession =
        configured &&
        gate != null &&
        gate.isChecked &&
        gate.personalStatus == PersonalAccessStatus.noOfficialAccount;
    return ValueListenableBuilder<ReloginStatus?>(
      valueListenable: StandaloneAuthService.status,
      builder: (context, status, _) {
        final manual = status?.needsManualLogin == true;
        if (!manual && !(status == null && missingSession)) {
          return const SizedBox.shrink();
        }
        final theme = Theme.of(context);
        final tone = StatusTone.of(
          theme.colorScheme.error,
          brightness: theme.brightness,
          surface: theme.colorScheme.surface,
        );
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: tone.background,
              borderRadius: BorderRadius.circular(SrRadius.lg),
              border: Border.all(color: tone.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.lock_reset, color: tone.foreground, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '안전신문고에 다시 로그인해야 해요',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: tone.foreground,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  manual ? status!.message : '저장된 로그인 정보가 없어요. 다시 로그인해 주세요.',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.4,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.tonal(
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) =>
                            const SettingsScreen(openReloginOnStart: true),
                      ),
                    ),
                    child: const Text('재로그인'),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 설정 > 안전신문고 계정 카드의 "마지막 로그인" 한 줄(+ 실패 사유).
class AuthStatusLine extends StatelessWidget {
  const AuthStatusLine({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String?>(
      valueListenable: StandaloneAuthService.manualLoginFailure,
      builder: (context, failure, _) {
        if (failure != null) {
          return Text(
            '다시 로그인하지 못했어요. $failure',
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.error,
            ),
          );
        }
        return _automaticStatus();
      },
    );
  }

  Widget _automaticStatus() {
    return ValueListenableBuilder<ReloginStatus?>(
      valueListenable: StandaloneAuthService.status,
      builder: (context, status, _) {
        final sr = context.sr;
        if (status == null) {
          return Text(
            '마지막 로그인 기록 없음',
            style: TextStyle(fontSize: 12, color: sr.textSecondary),
          );
        }
        final label = switch (status.outcome) {
          ReloginOutcome.success => '성공',
          ReloginOutcome.transient => '연결하지 못함(잠시 뒤 자동으로 다시 시도)',
          ReloginOutcome.rejected => '로그인이 거부됐어요. 다시 로그인해 주세요',
          ReloginOutcome.noCredentials => '저장된 로그인 정보가 없어요. 다시 로그인해 주세요',
        };
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '마지막 로그인: ${_fmt(status.at)} $label',
              style: TextStyle(
                fontSize: 12,
                fontWeight: status.needsManualLogin
                    ? FontWeight.bold
                    : FontWeight.normal,
                color: status.needsManualLogin
                    ? Theme.of(context).colorScheme.error
                    : sr.textSecondary,
              ),
            ),
            if (status.outcome != ReloginOutcome.success &&
                status.message.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  status.message,
                  style: TextStyle(
                    fontSize: SrFontSize.caption,
                    height: 1.35,
                    color: sr.textSecondary,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
