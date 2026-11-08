import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../services/db_failure.dart';
import '../widgets/sr_snack_bar.dart';

/// Standalone '신고 내역 다시 불러오기' 필요 판정이 실패했을 때의 화면(2026-10-17 제보 대응).
///
/// 예전에는 원인 없이 '다시 시도'만 있어, 같은 실패가 반복되면 앱에 들어갈 수 없었다.
/// - 원인별 안내(저장공간 부족·DB 잠금·그 밖)와 복사 가능한 오류 내용(제보용).
/// - '기존 내용으로 들어가기': 판정 없이 메인으로 간다. 다시 불러오기가 필요한데 아직 모르면 일반 동기화는
///   [SyncEngine.rebuildBlocks] 가 막는다(확인 실패도 막음 — fail-closed). 판정은 다음 실행 때 다시 한다.
/// - '다시 확인': 실제로 다시 판정한다. 없어진 화면·작업이 남긴 연결·미완료 쓰기는 그 판정 안에서 그 작업 공간이
///   닫게 한 뒤 회수된다(file-storage-c2.md "고아 연결 회수"). 앱을 껐다 켜라고 안내하지 않는다.
/// - '앱 종료': 사용자가 고르는 선택지일 뿐 회복 방법으로 안내하지 않는다.
class RebuildPrepareFailureScreen extends StatelessWidget {
  const RebuildPrepareFailureScreen({
    super.key,
    required this.kind,
    required this.detail,
    required this.onRetry,
    required this.onEnter,
    required this.onExit,
    this.exiting = false,
    this.cause,
  });

  final DbFailureKind kind;
  final String detail;

  /// 쉬운 말 원인([plainDbFailureCause]). 'other'일 때 본문에 보인다.
  final String? cause;
  final VoidCallback onRetry;
  final VoidCallback onEnter;
  final VoidCallback onExit;
  final bool exiting;

  /// 앱을 껐다 켜라는 안내는 하지 않는다. '다시 확인'이 실제로 다시 판정한다(다른 엔진이 남긴 연결은 그 판정 안에서 회수된다).
  static String messageFor(DbFailureKind kind, {String? cause}) => switch (kind) {
    DbFailureKind.storageFull =>
      '휴대폰 저장공간이 부족해 신고 내용을 열지 못했어요. 앱이 만든 임시 파일은 정리했어요. '
          '기존 내용은 그대로예요.\n저장공간을 확보한 뒤 다시 시도해 주세요.',
    DbFailureKind.locked =>
      '다른 작업이 신고 내용을 쓰고 있어 다시 불러오기가 필요한지 확인하지 못했어요. '
          '기존 내용은 그대로예요.\n다시 확인을 눌러 주세요.',
    DbFailureKind.inUse =>
      '지금은 자료를 사용 중이라 다시 불러오기가 필요한지 확인하지 못했어요. 기존 내용은 그대로예요.',
    DbFailureKind.other =>
      '다시 불러오기가 필요한지 확인하지 못했어요. 기존 내용은 그대로예요.\n'
          '${cause ?? '알 수 없는 문제로 확인하지 못했어요.'}\n다시 확인을 눌러 주세요.',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('신고 내역 다시 불러오기')),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  messageFor(kind, cause: cause),
                  key: const Key('rebuildPrepareMessage'),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  key: const Key('rebuildPrepareRetry'),
                  onPressed: exiting ? null : onRetry,
                  icon: const Icon(Icons.refresh),
                  label: const Text('다시 확인'),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  key: const Key('rebuildPrepareEnter'),
                  onPressed: exiting ? null : onEnter,
                  icon: const Icon(Icons.login),
                  label: const Text('기존 내용으로 들어가기'),
                ),
                if (kind != DbFailureKind.storageFull) ...[
                  const SizedBox(height: 8),
                  TextButton.icon(
                    key: const Key('rebuildPrepareExit'),
                    onPressed: exiting ? null : onExit,
                    icon: const Icon(Icons.power_settings_new),
                    label: const Text('앱 종료'),
                  ),
                ],
                const SizedBox(height: 8),
                Text(
                  '기존 내용으로 들어가면 다시 불러오기 확인은 다음에 앱을 열 때 해요. '
                  '확인이 끝날 때까지 동기화가 시작되지 않을 수 있어요.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 24),
                Text(
                  '오류 내용(문의할 때 함께 보내 주세요)',
                  style: theme.textTheme.labelMedium,
                ),
                const SizedBox(height: 4),
                SelectableText(
                  detail,
                  key: const Key('rebuildPrepareDetail'),
                  style: theme.textTheme.bodySmall,
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    key: const Key('rebuildPrepareCopy'),
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: detail));
                      if (context.mounted) {
                        showSrSnack(context, '오류 내용을 복사했어요.');
                      }
                    },
                    icon: const Icon(Icons.copy, size: 18),
                    label: const Text('복사'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
