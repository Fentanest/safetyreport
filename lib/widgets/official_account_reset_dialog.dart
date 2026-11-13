import 'package:flutter/material.dart';
import '../services/permission_service.dart';

/// 재로그인과 최초 설정이 같은 자료 분리 안내를 사용한다.
Future<bool> confirmOfficialAccountReset(BuildContext context) async {
  if (!context.mounted) return false;
  return await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('안전신문고 계정별 자료 분리'),
          content: Text(
            PermissionService.isIOS
                ? '안전신문고 계정을 바꾸려고 합니다. 기존 데이터가 지워집니다. 먼저 내 DB를 앱 안의 파일 목록에 백업합니다. '
                      '서버에 공유한 자료와 커뮤니티 계정 연결을 지운 뒤, 이 기기의 신고 내역과 감시 목록을 비우고 새로 시작합니다. '
                      '안전신문고에 접수한 신고는 그대로 남습니다.'
                : '안전신문고 계정을 바꾸려고 합니다. '
                      '기존 데이터가 지워집니다. 먼저 내 DB를 Documents/mysafetyreport에 백업합니다'
                      '(저장하지 못하면 Download/mysafetyreport). '
                      '서버에 공유한 자료와 커뮤니티 계정 연결을 지운 뒤, 이 휴대폰의 신고 내역과 감시 목록을 비우고 새로 시작합니다. '
                      '안전신문고에 접수한 신고는 그대로 남습니다.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('취소'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('자료 비우고 계속'),
            ),
          ],
        ),
      ) ??
      false;
}
