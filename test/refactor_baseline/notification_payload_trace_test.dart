import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/report/report_env.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/native_trace_recorder.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final originalShow = UserActionNotifier.show;
  final originalPermission = UserActionNotifier.permissionGranted;
  final fixedNow = DateTime.utc(2026, 1, 1, 0, 30);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    UserActionNotifier.show = originalShow;
    UserActionNotifier.permissionGranted = () async => true;
    UserActionNotifier.items.value = const [];
    ReportEnv.now = () => fixedNow;
  });

  tearDown(() {
    UserActionNotifier.show = originalShow;
    UserActionNotifier.permissionGranted = originalPermission;
    UserActionNotifier.items.value = const [];
    ReportEnv.reset();
  });

  test('notification payloads and cancellation arguments stay pinned', () async {
    final trace = NativeChannelTrace(messenger);
    trace.install(const ['com.fentanest.mysafetyreport/permissions']);
    addTearDown(trace.dispose);

    await UserActionNotifier.evaluate(
      backfillReason: UserActionNotifier.reasonOfficialLogin,
      officialLoginManual: true,
      optimizeBlockedInBackground: true,
      staleHolds: 3,
      updateRequired: true,
    );
    await UserActionNotifier.clear();
    final prefs = await SharedPreferences.getInstance();
    final alert = jsonDecode(prefs.getString(UserActionNotifier.prefsAlert)!);

    final history = [
      {
        'id': 'report-1',
        'kind': 'report',
        'title': '🆕 테스트 신고',
        'body': '신고번호: R-1',
        'reportNumber': 'R-1',
        'timestamp': '2026-01-01 09:00:00',
        'isRead': false,
        'extraData': {
          '신고번호': 'R-1',
          'change_type': 'new',
          '처리상태': '접수',
          'synced_at': '2026-01-01T00:00:00Z',
        },
      },
      {
        'id': 'duplicate-1',
        'kind': 'duplicate',
        'title': '🧩 중복 신고 변경',
        'body': '상태: 처리 중',
        'reportNumber': 'R-9',
        'timestamp': '2026-01-01 09:01:00',
        'isRead': false,
        'extraData': {
          'notification_kind': 'duplicate',
          'group_id': 'G-1',
          'status': '처리 중',
          'representative_id': 'R-9',
          'member_count': 2,
        },
      },
    ];
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.notificationsHistory: jsonEncode(history),
    });

    final provider = NotificationHistoryProvider();
    addTearDown(provider.dispose);
    await provider.load();
    await provider.markReportRead('r-1');
    await provider.markDuplicateGroupRead('G-1');
    await provider.markAllRead();

    expectJsonSnapshot({
      'native_calls': trace.calls,
      'user_action_alert': alert,
    }, 'notification_payload_trace.json');
  });
}
