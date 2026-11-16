// ENGINE-ORPHAN 6 on the REAL legacy dispatcher (runLegacyBackgroundTask / backgroundTaskDispatcher):
// the WorkManager callback returns — true, false, or the dispatch's error — and the plugin's onTaskStopped
// completes ONLY after the owned control cleanup actually completed. Values, not just completion.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Completer<bool> cleanup;
  late List<String> order;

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
    });
    cleanup = Completer<bool>();
    order = [];
    legacyOwnedDisposalDone = ({broker}) {
      order.add('cleanup_started');
      return cleanup.future;
    };
  });
  tearDown(() {
    communityUploadTaskForTest = null;
  });

  Future<void> heldUntilCleanup(Future<Object?> task) async {
    var returned = false;
    unawaited(task.then((_) => returned = true, onError: (_) => returned = true));
    await pumpEventQueue(times: 50);
    expect(returned, isFalse, reason: 'engine handed back before owned cleanup completed');
    expect(order, contains('cleanup_started'));
  }

  test('executed → true only after cleanup', () async {
    communityUploadTaskForTest = (_) async => true;
    final task = runLegacyBackgroundTask(communityPeriodicTaskName);
    await heldUntilCleanup(task);
    cleanup.complete(true);
    expect(await task, isTrue);
  });

  test('deferred → true (work result) only after cleanup', () async {
    communityUploadTaskForTest = (_) async => false;
    final task = runLegacyBackgroundTask(communityPeriodicTaskName);
    await heldUntilCleanup(task);
    cleanup.complete(true);
    expect(await task, isTrue);
  });

  test('upload Exception → false (retry) only after cleanup', () async {
    communityUploadTaskForTest = (_) async => throw const FormatException('upload');
    final task = runLegacyBackgroundTask(communityPeriodicTaskName);
    await heldUntilCleanup(task);
    cleanup.complete(true);
    expect(await task, isFalse);
  });

  test('upload Error → rethrown only after cleanup', () async {
    communityUploadTaskForTest = (_) async => throw ArgumentError('bad');
    final task = runLegacyBackgroundTask(communityPeriodicTaskName);
    await heldUntilCleanup(task);
    cleanup.complete(true);
    await expectLater(task, throwsA(isA<ArgumentError>()));
  });

  test('blocked cleanup: the task never returns', () async {
    communityUploadTaskForTest = (_) async => true;
    final task = runLegacyBackgroundTask(communityPeriodicTaskName);
    var returned = false;
    unawaited(task.then((_) => returned = true, onError: (_) => returned = true));
    await pumpEventQueue(times: 200);
    expect(returned, isFalse);
  });

  test('WorkManager onTaskStopped is registered and completes only after cleanup', () async {
    backgroundTaskDispatcher();
    await pumpEventQueue();
    const channel = 'dev.flutter.pigeon.workmanager_platform_interface.WorkmanagerFlutterApi.onTaskStopped';
    // Same codec the plugin uses for [taskName, stopReason].
    final message = const StandardMessageCodec().encodeMessage(<Object?>[communityPeriodicTaskName, 1]);
    var replied = false;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      channel,
      message,
      (_) => replied = true,
    ).timeout(const Duration(milliseconds: 1), onTimeout: () => null);
    await pumpEventQueue(times: 50);
    expect(order, contains('cleanup_started'), reason: 'stop handler joins the owned disposal');
    expect(replied, isFalse, reason: 'engine teardown must wait for actual cleanup');
    cleanup.complete(true);
    await pumpEventQueue(times: 50);
    expect(replied, isTrue);
  });
}
