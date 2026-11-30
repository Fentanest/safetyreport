// OPTLINK-BACKFILL-3X ③: 예약 작업(공유 업로드) 안의 예외는 삼키지 않는다.
// 예전에는 업로드 작업의 바깥 catch가 false를 돌려 디스패처가 'deferred'로 받고
// WorkManager에 성공(true)으로 보고했다. 디스패처 본문의 catch도 원 오류를 다시
// 던지지 않아 dispatch_exception 기록에 닿지 않았다.
// 이제 원 오류가 dispatch_exception으로 기록되고, Exception은 실패(false),
// Error는 다시 던져진다 — 그 기록·보고는 runLegacyBackgroundTask(:55-91)가 한다.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const secureChannel = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );
  final scheduleCalls = <MethodCall>[];
  const username = 'fixture-account';
  const session = OfficialSession(
    token: 'fixture-token',
    username: username,
    epoch: '',
    cookies: {'JSESSIONID': 'fixture-cookie'},
  );
  var sessionReads = 0;
  PlatformException? sessionFailure;

  void expectTracked(String result) {
    expect(scheduleCalls.map((call) => call.method), [
      'workLogBegin',
      'workLogFinish',
    ]);
    expect(scheduleCalls.first.arguments['category'], 'schedule');
    expect(scheduleCalls.first.arguments['stage'], 'schedule');
    expect(
      scheduleCalls.last.arguments['execution_id'],
      '11111111-1111-4111-8111-111111111111:1',
    );
    expect(scheduleCalls.last.arguments['result_code'], result);
  }

  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'safetyreport',
      packageName: 'x',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.secureStorageV10Migrated: true,
      AppPrefsKeys.sharingSelected: true,
      AppPrefsKeys.standaloneUsername: username,
    });
    scheduleCalls.clear();
    sessionReads = 0;
    sessionFailure = null;
    WorkLog.enabledForTest = true;
    messenger.setMockMethodCallHandler(secureChannel, (call) async {
      if (call.method == 'read' &&
          call.arguments['key'] == StandaloneAuthService.sessionStorageKey) {
        sessionReads++;
        if (sessionFailure case final error?) throw error;
        return session.encode();
      }
      return null;
    });
    messenger.setMockMethodCallHandler(WorkLog.channel, (call) async {
      if (call.method == 'workLogBegin' || call.method == 'workLogFinish') {
        scheduleCalls.add(call);
      }
      if (call.method != 'workLogBegin') return null;
      return {
        'execution_id': '11111111-1111-4111-8111-111111111111:1',
        'wire_run_id': '22222222-2222-4222-8222-222222222222',
        'correlation_run_id': null,
        'stream_epoch': '33333333-3333-4333-8333-333333333333',
        'start_seq': 1,
      };
    });
  });
  tearDown(() {
    communityUploadTaskForTest = null;
    WorkLog.enabledForTest = null;
    WorkLog.resetDiagnosticsForTest();
    messenger.setMockMethodCallHandler(WorkLog.channel, null);
    messenger.setMockMethodCallHandler(secureChannel, null);
  });

  // runLegacyBackgroundTask(engine-orphan 소유)는 이 시험 환경에서 소유 제어 정리를
  // 끝낼 수 없어 결과가 늘 false다. 그래서 이 갈래가 고친 디스패처 본문의 값을 본다:
  // 원 오류가 그대로 올라가야 바깥 진입이 dispatch_exception으로 기록한다.
  test(
    'an exception in the upload task reaches the outer entry unchanged',
    () async {
      communityUploadTaskForTest = (_) async =>
          throw StateError('upload exploded');
      await expectLater(
        dispatchFixedBackgroundTask(communityPeriodicTaskName),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'upload exploded',
          ),
        ),
      );
      expectTracked('request_failed');
    },
  );

  test(
    'an Error in the upload task reaches the outer entry unchanged',
    () async {
      communityUploadTaskForTest = (_) async =>
          throw ArgumentError('bad state');
      await expectLater(
        dispatchFixedBackgroundTask(communityPeriodicTaskName),
        throwsA(isA<ArgumentError>()),
      );
    },
  );

  test('a normal upload task result is unchanged', () async {
    communityUploadTaskForTest = (_) async => true;
    expect(
      await dispatchFixedBackgroundTask(communityPeriodicTaskName),
      'executed',
    );
    expectTracked('completed');
    scheduleCalls.clear();
    communityUploadTaskForTest = (_) async => false;
    expect(
      await dispatchFixedBackgroundTask(communityPeriodicTaskName),
      'deferred',
    );
  });
  test(
    'personal login check reads the official session without shared schedule tracking',
    () async {
      expect(
        await dispatchFixedBackgroundTask(BackgroundLoginCheck.taskName),
        'executed',
      );
      expect(sessionReads, 1);
      expect(scheduleCalls, isEmpty);
    },
  );

  test(
    'personal login read failure reaches the outer entry without shared schedule tracking',
    () async {
      sessionFailure = PlatformException(code: 'session-unavailable');
      await expectLater(
        dispatchFixedBackgroundTask(BackgroundLoginCheck.taskName),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'session-unavailable',
          ),
        ),
      );
      expect(sessionReads, 1);
      expect(scheduleCalls, isEmpty);
    },
  );

  test(
    'status worker retains its shared schedule record on a store failure',
    () async {
      var opens = 0;
      expect(
        await dispatchFixedBackgroundTask(
          communityStatusTaskName,
          openStore: () async {
            opens++;
            throw StateError('status store unavailable');
          },
        ),
        'bootstrap_failed',
      );
      expect(opens, 1);
      expectTracked('bootstrap_failed');
    },
  );

  test(
    'the consent withdrawal retry keeps its shared schedule tracking',
    () async {
      final dir = await Directory.systemTemp.createTemp('withdrawal-dispatch-');
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await databaseFactory.setDatabasesPath(dir.path);
      final path = '${dir.path}/community.db';
      addTearDown(() async {
        await CommunityStore.closeForTest(path);
        await dir.delete(recursive: true);
      });
      await CommunityStore.open(path: path, scopeRoot: '${dir.path}/creation');
      expect(
        await dispatchFixedBackgroundTask(CommunityReset.retryTask),
        'executed',
      );
      expectTracked('completed');

      scheduleCalls.clear();
      // The next invocation reaches the real open failure before checking pending revocation.
      await CommunityStore.closeForTest(path);
      await File(path).writeAsString('invalid sqlite header');
      await expectLater(
        dispatchFixedBackgroundTask(CommunityReset.retryTask),
        throwsA(isA<DatabaseException>()),
      );
      expectTracked('request_failed');
    },
  );
}
