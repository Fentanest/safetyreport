import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/services/system_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final originalInvoker = SystemNotifications.invoker;
  final calls = <String, Map<Object?, Object?>>{};
  final cancellations = <String>[];
  final retryPolicies = <String>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls.clear();
    cancellations.clear();
    retryPolicies.clear();
    UploadPause.scheduleForTest = null;
    BackgroundLoginCheck.schedulingEnabled = true;
    messenger.setMockMethodCallHandler(
      NativeWorkScheduler.channel,
      (call) async {
        final args = (call.arguments as Map?)?.cast<Object?, Object?>() ?? {};
        if (call.method == 'scheduleWork') {
          calls[args['unique']! as String] = args;
          if (args['unique'] == CommunityReset.retryName) {
            retryPolicies.add(args['policy']! as String);
          }
          return {'registered': true};
        }
        if (call.method == 'cancelWork') {
          cancellations.add(args['unique']! as String);
          return null;
        }
        return null;
      },
    );
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, null);
    UploadPause.scheduleForTest = null;
    SystemNotifications.invoker = originalInvoker;
  });

  test('scheduled background work keeps its names, cadence and policies', () async {
    final now = DateTime.utc(2026, 1, 1, 12);
    final nowSeconds = now.millisecondsSinceEpoch ~/ 1000;

    await NativeWorkScheduler.ensureStatusCheck();
    await BackgroundLoginCheck.schedule();
    await const NativeWorkScheduler().registerPeriodicTask(
      communityPeriodicUniqueName,
      communityPeriodicTaskName,
      frequency: const Duration(hours: 1),
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
    );
    await reserveCommunityUploadWake();
    await scheduleCloudRecovery(
      now.subtract(const Duration(seconds: 5)),
      now: () => now,
    );
    await registerMidnightTask(now: now, offsetSecondsOverride: 300);
    await UploadPause.scheduleResumeWake(
      UploadPause(
        paused: true,
        source: 'status',
        savedAt: nowSeconds,
        resumeAt: nowSeconds,
        wakeAt: nowSeconds + 120,
      ),
      now: now,
    );
    await CommunityReset.scheduleRetry(delay: const Duration(minutes: 2));
    await CommunityReset.scheduleRetry(
      delay: const Duration(minutes: 2),
      fromWorker: true,
    );

    expect(communityStatusTaskName, 'community-status-check-v3');
    expect(personalLoginWorkName, 'standalone-daily-login-check');
    expect(personalLoginTaskName, 'standaloneDailyLoginCheck');
    expect(personalLoginFrequency, const Duration(hours: 24));
    expect(personalLoginDelay, const Duration(hours: 6));

    expect(calls[communityStatusTaskName], {
      'unique': communityStatusTaskName,
      'task': communityStatusTaskName,
      'frequency_ms': 900000,
      'delay_ms': 0,
      'policy': 'keep',
      'battery_not_low': false,
    });
    expect(calls[personalLoginWorkName], {
      'unique': personalLoginWorkName,
      'task': personalLoginTaskName,
      'frequency_ms': 86400000,
      'delay_ms': 21600000,
      'policy': 'keep',
      'battery_not_low': true,
    });
    expect(calls[communityPeriodicUniqueName], {
      'unique': communityPeriodicUniqueName,
      'task': communityPeriodicTaskName,
      'frequency_ms': 3600000,
      'delay_ms': 0,
      'policy': 'keep',
      'battery_not_low': false,
    });
    expect(calls['community-upload-wake-v3'], {
      'unique': 'community-upload-wake-v3',
      'task': communityPeriodicTaskName,
      'frequency_ms': null,
      'delay_ms': 0,
      'policy': 'keep',
      'battery_not_low': false,
    });
    expect(calls[communityRecoveryUniqueName], {
      'unique': communityRecoveryUniqueName,
      'task': communityRecoveryTaskName,
      'frequency_ms': null,
      'delay_ms': 30000,
      'policy': 'replace',
      'battery_not_low': false,
    });
    expect(calls[communityMidnightUniqueName], {
      'unique': communityMidnightUniqueName,
      'task': communityMidnightTaskName,
      'frequency_ms': null,
      'delay_ms': midnightTaskDelay(now, 300).inMilliseconds,
      'policy': 'replace',
      'battery_not_low': false,
    });
    expect(calls[uploadResumeUniqueName], {
      'unique': uploadResumeUniqueName,
      'task': uploadResumeTaskName,
      'frequency_ms': null,
      'delay_ms': 120000,
      'policy': 'replace',
      'battery_not_low': false,
    });
    expect(calls[CommunityReset.retryName], {
      'unique': CommunityReset.retryName,
      'task': CommunityReset.retryTask,
      'frequency_ms': null,
      'delay_ms': 120000,
      'policy': 'append',
      'battery_not_low': false,
    });
    expect(retryPolicies, ['replace', 'append']);

    await cancelBackgroundJobs();
    await BackgroundLoginCheck.cancel();
    await UploadPause.cancelResumeWake();

    expect(cancellations, [
      communityRecoveryUniqueName,
      communityPeriodicUniqueName,
      communityMidnightUniqueName,
      personalLoginWorkName,
      uploadResumeUniqueName,
    ]);
  });

  test('system notification cancellation keeps its argument contract', () async {
    final recorded = <Map<Object?, Object?>>[];
    SystemNotifications.invoker = (args) async {
      recorded.add(Map<Object?, Object?>.of(args));
    };

    await SystemNotifications.cancelRead(
      reportNumbers: const [' 12a ', '34b', '  '],
      groupIds: const [' g-1 ', ''],
    );
    expect(recorded.single, {
      'report_numbers': ['12A', '34B'],
      'group_ids': ['g-1'],
      'all': false,
    });

    await SystemNotifications.cancelRead();
    expect(recorded, hasLength(1));

    await SystemNotifications.cancelRead(all: true);
    expect(recorded.last, {
      'report_numbers': <String>[],
      'group_ids': <String>[],
      'all': true,
    });
  });

  test('user action notification text and routing stay pinned', () {
    expect(
      UserActionNotifier.notificationText(UserActionNotifier.reasonStaleHolds, count: 3),
      '30일 넘게 공유하지 못한 신고가 3건 있어요. 앱에서 확인해 주세요.',
    );
    expect(
      UserActionNotifier.notificationText(UserActionNotifier.reasonOfficialLogin),
      '안전신문고 로그인이 필요해요. 앱에서 다시 로그인해 주세요.',
    );
    expect(
      UserActionNotifier.eventType(UserActionNotifier.reasonCommunityCheck),
      'user_action_community_check_required',
    );
    expect(UserActionNotifier.prefsAlert, 'user_action_alert');
  });
}
