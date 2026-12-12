import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import 'support/native_trace_recorder.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('background schedule registrations keep their wire arguments', () async {
    final trace = NativeChannelTrace(
      messenger,
      reply: (call) =>
          call.method == 'scheduleWork' ? {'registered': true} : null,
    );
    trace.install(const ['com.fentanest.mysafetyreport/attestation']);
    addTearDown(trace.dispose);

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
      now.add(const Duration(seconds: 5)),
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
    await CommunityReset.scheduleRetry(
      delay: const Duration(minutes: 2),
    );
    await CommunityReset.scheduleRetry(
      delay: const Duration(minutes: 2),
      fromWorker: true,
    );
    await cancelBackgroundJobs();
    await BackgroundLoginCheck.cancel();
    await UploadPause.cancelResumeWake();

    expectJsonSnapshot(
      trace.calls,
      'workmanager_schedule_trace.json',
    );
  });
}
