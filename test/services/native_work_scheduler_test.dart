import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import '../community/uploader_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.secureStorageV11Initialized: true,
    });
    // 세션 저장소를 읽을 수 있게 둔다(없으면 "세션 없음"이지 읽기 실패가 아니다).
    FlutterSecureStorage.setMockInitialValues({});
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, null);
  });
  test(
    'iOS cancellation remains explicit and scheduled cleanup callers handle it',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var calls = 0;
      messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (
        _,
      ) async {
        calls++;
        return null;
      });
      await expectLater(
        const NativeWorkScheduler().cancelByUniqueName('synthetic'),
        throwsUnsupportedError,
      );
      await cancelBackgroundJobs();
      await BackgroundLoginCheck.cancel();
      await UploadPause.cancelResumeWake();
      expect(calls, 0);
    },
  );

  test('status schedule survives cancellation of upload jobs', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (
      call,
    ) async {
      calls.add(call);
      return call.method == 'scheduleWork'
          ? {
              'registered': true,
              'states': ['ENQUEUED'],
            }
          : null;
    });
    await NativeWorkScheduler.ensureStatusCheck();
    await cancelBackgroundJobs();
    expect(
      calls.where((c) => c.method == 'scheduleWork').single.arguments['task'],
      communityStatusTaskName,
    );
    expect(
      calls
          .where((c) => c.method == 'cancelWork')
          .map((c) => c.arguments['unique']),
      isNot(contains(communityStatusTaskName)),
    );
  });
  test(
    'unconfirmed registration is persisted outside community DB and fails',
    () async {
      messenger.setMockMethodCallHandler(
        NativeWorkScheduler.channel,
        (_) async => {'registered': false},
      );
      await expectLater(
        NativeWorkScheduler.ensureStatusCheck(),
        throwsStateError,
      );
      expect(
        (await SharedPreferences.getInstance()).getString(
          'community_schedule_failure',
        ),
        contains('schedule_registration_failed'),
      );
    },
  );
  test('unknown old task is explicit, not successful no-op', () async {
    expect(
      await dispatchFixedBackgroundTask('unknown-legacy-task'),
      'unknown_task',
    );
  });
  test(
    'status probe can run without upload eligibility and never invokes upload work',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.secureStorageV11Initialized: true,
        // 연동한 폰이다. 미선택 폰의 차단은 다음 시험이 맡는다.
        AppPrefsKeys.sharingSelected: true,
      });
      final store = await fixture.openStore();
      var probes = 0, wakes = 0;
      try {
        expect(
          await runCommunityStatusTask(
            openStore: () async => store,
            verifyGate: (s, p) async {
              probes++;
              return HeadlessGate.needsForeground;
            },
            wakeUpload: () async {
              wakes++;
            },
          ),
          'deferred',
        );
        expect(probes, 1);
        expect(wakes, 0);
        expect(await store.meta('last_status_work_at'), isNotNull);
        expect(
          await runCommunityStatusTask(
            openStore: () async => store,
            verifyGate: (s, p) async => HeadlessGate.ok,
            wakeUpload: () async {
              wakes++;
            },
          ),
          'executed',
        );
        expect(wakes, 1);
      } finally {
        await fixture.closeStore(store);
      }
    },
  );
  test('unselected phone skips the status probe without any gate check', () async {
    // 연동 선택·과거 동의·세션 없음: 206 요청 0.
    final store = await fixture.openStore();
    var probes = 0;
    try {
      expect(
        await runCommunityStatusTask(
          openStore: () async => store,
          verifyGate: (s, p) async {
            probes++;
            return HeadlessGate.ok;
          },
          wakeUpload: () async {},
        ),
        'not_eligible',
      );
      expect(probes, 0);
    } finally {
      await fixture.closeStore(store);
    }
  });
  test('storage bootstrap missing is not a reported execution', () async {    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
    });
    expect(
      await runCommunityStatusTask(
        openStore: () async => throw StateError('must not open'),
      ),
      'bootstrap_required',
    );
  });
}
