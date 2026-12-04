import 'package:safetyreport/community/auth/auth_commit_fence.dart'
    show AuthFreshSharingRequired;
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/gate_state.dart'
    show communityGateFreshMaxAge;
import 'package:safetyreport/community/gate/status_verification.dart'
    show statusVerificationKey;
import 'package:safetyreport/community/upload/community_uploader.dart' show UploadRunResult;
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import '../community/uploader_test.dart' as fixture;
import '../community/sharing_fixture.dart' show seedBoundWriterAuthority;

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
    WorkLog.resetDiagnosticsForTest();
    WorkLog.enabledForTest = null;
    SharingScope.resetForTest();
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
  test('logout cancellation records a refused shared-work admission', () async {
    final lines = <String>[];
    final savedSink = RuntimeDiagnostics.sink;
    final savedEnabled = RuntimeDiagnostics.enabled;
    RuntimeDiagnostics.sink = lines.add;
    RuntimeDiagnostics.enabled = true;
    addTearDown(() {
      RuntimeDiagnostics.sink = savedSink;
      RuntimeDiagnostics.enabled = savedEnabled;
    });
    messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (call) async {
      expect(call.method, 'cancelWork');
      throw PlatformException(code: 'shared_work_fenced');
    });
    await cancelBackgroundJobs();
    expect(lines.where((line) => line.contains('"code":"cancel_background_jobs_fenced"')), hasLength(1));
  });
  test(
    'unconfirmed registration is persisted outside community DB and fails',
    () async {
      messenger.setMockMethodCallHandler(
        NativeWorkScheduler.channel,
        (call) async {
          if (call.method == 'scheduleWork') return {'registered': false};
          expect(call.method, 'recordSharedScheduleFailure');
          expect(call.arguments, {'task': communityStatusTaskName});
          await (await SharedPreferences.getInstance()).setString(
            'community_schedule_failure',
            'schedule_registration_failed',
          );
          return true;
        },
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
  for (final transportFailure in [false, true]) {
    test(
      'personal registration failure stays outside shared prefs ($transportFailure)',
      () async {
        const personalDiagnostics = MethodChannel(
          'com.fentanest.app_file_storage/files',
        );
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (
          call,
        ) async {
          if (transportFailure) throw MissingPluginException();
          return {'registered': false};
        });
        messenger.setMockMethodCallHandler(personalDiagnostics, (call) async {
          calls.add(call);
          return true;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(personalDiagnostics, null),
        );

        await BackgroundLoginCheck.schedule();

        expect(calls.single.method, 'recordPersonalLoginScheduleFailure');
        expect(calls.single.arguments, isNull);
        expect(
          (await SharedPreferences.getInstance()).containsKey(
            'community_schedule_failure',
          ),
          isFalse,
        );
      },
    );
  }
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
  test('headless status proof schedules diagnostics before releasing sharing', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.secureStorageV11Initialized: true,
      AppPrefsKeys.sharingSelected: true,
    });
    WorkLog.enabledForTest = true;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(WorkLog.channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'workLogBegin' => {
          'execution_id': '11111111-1111-4111-8111-111111111111:1',
          'wire_run_id': '22222222-2222-4222-8222-222222222222',
          'correlation_run_id': null,
          'stream_epoch': '33333333-3333-4333-8333-333333333333',
          'start_seq': 1,
        },
        'scheduleWork' => {'registered': true},
        _ => null,
      };
    });
    final store = await fixture.openStore();
    addTearDown(() => fixture.closeStore(store));
    await store.setContext({
      'dataset_key': 'synthetic-dataset',
      'connection_id': 'synthetic-connection',
      'writer_epoch': 1,
    });
    await store.setMeta('local_dataset_id', 'synthetic-local');
    await store.setMeta('db_incarnation', 'synthetic-db');
    const confirmed = 'confirmed:11111111-1111-4111-8111-111111111111';
    await store.setMeta(statusVerificationKey, confirmed);
    var probes = 0;
    final result = await SharingScope.duringBackgroundRun(
      () => WorkLog.track(
        WorkCategory.schedule,
        WorkStage.schedule,
        () => runCommunityStatusTask(
          openStore: () async => store,
          verifyGate: (store, prefs) async {
            probes++;
            final evidence = AccessEvidence(store, prefs);
            final binding = AccessBinding(
              namespace: 'synthetic-project',
              owner: 'synthetic-owner',
              memberKey: 'synthetic-member',
              dataset: 'synthetic-dataset',
              local: 'synthetic-local',
              database: 'synthetic-db',
              login: 'synthetic-login',
              configuration: 0,
              context: (await store.activeContext())!,
            );
            expect(
              await evidence.confirm(
                binding,
                await evidence.begin(),
                DateTime.now(),
                current: () async => true,
                uploadVerified: true,
                liveStatus: true,
              ),
              isTrue,
            );
            return HeadlessGate.ok;
          },
          wakeUpload: () async {
            final sharing = SharingScope.service;
            expect(sharing, isNotNull);
            await expectLater(
              SharingStatusService.withUploadLease(sharing!.checkpointUpload),
              throwsA(isA<AuthFreshSharingRequired>()),
            );
            expect(await sharing.isSharingActive(), isTrue);
            await store.setMeta(
              statusVerificationKey,
              'pending:22222222-2222-4222-8222-222222222222',
            );
            try {
              expect(await sharing.isSharingActive(), isFalse);
            } finally {
              await store.setMeta(statusVerificationKey, confirmed);
            }
          },
        ),
      ),
    );
    expect(result, 'executed');
    expect(probes, 1);
    expect(SharingScope.service, isNull);
    expect(WorkLog.diagnosticsScheduling.value.reason, 'diagnostics_scheduled');
    expect(
      calls.where((c) => c.method == 'scheduleWork').map((c) => c.arguments['unique']),
      contains(diagnosticsTaskName),
    );
  });

  for (final (result, errorCode) in [
    ('blocked_gate', 'fresh_status_required'),
    ('more_pending', null),
    ('busy_other_run', null),
  ]) {
    test('upload worker durably schedules one successor after $result $errorCode', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(AppPrefsKeys.sharingSelected, true);
      final store = await fixture.openStore();
      addTearDown(() => fixture.closeStore(store));
      final reservations = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (call) async {
        if (call.method == 'scheduleWork') {
          final args = Map<Object?, Object?>.of(call.arguments as Map);
          if (args['unique'] == communityRecoveryUniqueName) reservations.add(args);
        }
        return {'registered': true};
      });
      var uploads = 0;
      expect(
        await runCommunityUploadTask(
          communityRecoveryTaskName,
          now: DateTime(2026, 11, 30, 12),
          openStore: () async => store,
          verifyGate: (_, _) async => HeadlessGate.ok,
          recoveryCheck: (_, {now}) async => true,
          upload: (_) async {
            uploads++;
            return UploadRunResult(runId: 'synthetic', result: result, errorCode: errorCode);
          },
        ),
        isTrue,
      );
      expect(uploads, greaterThanOrEqualTo(1));
      expect(reservations, hasLength(1));
      expect(reservations.single['task'], communityRecoveryTaskName);
      expect(reservations.single['delay_ms'], 30000);
    });
  }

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
  test(
    'upload freshness outside the unit never uses the status handoff',
    () async {
      // R6-A2(a): 단위 밖(!inUnit)에서 업로드 신선도를 물으면 상태 작업 증명
      // 전달(acceptStatusHandoff)이 적용되지 않아야 한다. 전달을 업로드 쪽에도
      // 허용하는 회귀(H1)에서는 아래 둘 다 allowed가 된다.
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.secureStorageV11Initialized: true,
        AppPrefsKeys.sharingSelected: true,
      });
      final store = await fixture.openStore();
      addTearDown(() => fixture.closeStore(store));
      await store.setContext({
        'dataset_key': 'synthetic-dataset',
        'connection_id': 'synthetic-connection',
        'writer_epoch': 1,
      });
      await store.setMeta('local_dataset_id', 'synthetic-local');
      await store.setMeta('db_incarnation', 'synthetic-db');
      const confirmed = 'confirmed:11111111-1111-4111-8111-111111111111';
      await store.setMeta(statusVerificationKey, confirmed);
      var wakes = 0;
      expect(
        await runCommunityStatusTask(
          openStore: () async => store,
          verifyGate: (store, prefs) async {
            final evidence = AccessEvidence(store, prefs);
            final binding = AccessBinding(
              namespace: 'synthetic-project',
              owner: 'synthetic-owner',
              memberKey: 'synthetic-member',
              dataset: 'synthetic-dataset',
              local: 'synthetic-local',
              database: 'synthetic-db',
              login: 'synthetic-login',
              configuration: 0,
              context: (await store.activeContext())!,
            );
            expect(
              await evidence.confirm(
                binding,
                await evidence.begin(),
                DateTime.now(),
                current: () async => true,
                uploadVerified: true,
                liveStatus: true,
              ),
              isTrue,
            );
            return HeadlessGate.ok;
          },
          wakeUpload: () async {
            wakes++;
            final sharing = SharingScope.service;
            expect(sharing, isNotNull);
            expect(
              await sharing!.uploadFreshness!(
                const Duration(seconds: 35),
                false,
              ),
              isNot(SharingServerDecision.allowed),
            );
            expect(
              await sharing.ensureUploadEntry(),
              isNot(SharingServerDecision.allowed),
              reason: 'ensureUploadEntry는 35초 true 경로다',
            );
            // 같은 증명이 상태 쪽(requireFreshSharing)에서는 통한다. 위 거절이
            // 증명 자체의 결함이 아님을 보이는 양성 대조다.
            expect(await sharing.isSharingActive(), isTrue);
          },
        ),
        'executed',
      );
      expect(wakes, 1);
    },
  );
  test(
    'an expired status proof cannot enter through the handoff',
    () async {
      // R6-A2(b): last_success_at이 60초를 넘긴 상태 증명은 벽시계 만료로
      // 거절(cloud_unavailable)되어 서비스가 설치되지 않아야 한다. 나이 검증을
      // 지우는 회귀(H4)에서는 설치가 성립해 서비스가 non-null이 된다.
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.secureStorageV11Initialized: true,
        AppPrefsKeys.sharingSelected: true,
      });
      final store = await fixture.openStore();
      addTearDown(() => fixture.closeStore(store));
      await seedBoundWriterAuthority(store);
      await store.setContext({
        'dataset_key': 'synthetic-dataset',
        'connection_id': 'synthetic-connection',
        'writer_epoch': 1,
      });
      await store.setMeta('local_dataset_id', 'synthetic-local');
      await store.setMeta('db_incarnation', 'synthetic-db');
      const confirmed = 'confirmed:11111111-1111-4111-8111-111111111111';
      await store.setMeta(statusVerificationKey, confirmed);
      // 상태 전용 증명(업로드 판정 없음): 전달 자격은 되지만 61초 묵었다.
      final prefs = await SharedPreferences.getInstance();
      final evidence = AccessEvidence(store, prefs);
      final binding = AccessBinding(
        namespace: 'synthetic-project',
        owner: 'synthetic-owner',
        memberKey: 'synthetic-member',
        dataset: 'synthetic-dataset',
        local: 'synthetic-local',
        database: 'synthetic-db',
        login: 'synthetic-login',
        configuration: 0,
        context: (await store.activeContext())!,
      );
      expect(
        await evidence.confirm(
          binding,
          await evidence.begin(),
          DateTime.now().subtract(const Duration(seconds: 61)),
          current: () async => true,
        ),
        isTrue,
      );
      var wakes = 0;
      expect(
        await runCommunityStatusTask(
          openStore: () async => store,
          verifyGate: (s, p) async => HeadlessGate.ok,
          wakeUpload: () async {
            wakes++;
            expect(SharingScope.service, isNull);
          },
        ),
        'executed',
      );
      expect(wakes, 1);
      // 같은 60초 경계를 단조 시계로만 넘겨도 거절한다. 전달이 보는 술어다.
      final received = DateTime.now().subtract(const Duration(seconds: 10));
      final age = HeadlessStatusAge(
        received.millisecondsSinceEpoch,
        received,
        elapsed: () => const Duration(seconds: 61),
      );
      expect(age.isFresh(DateTime.now(), communityGateFreshMaxAge), isFalse);
    },
  );
}
