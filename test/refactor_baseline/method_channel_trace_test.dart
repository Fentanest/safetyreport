import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/services/app_exit.dart';
import 'package:safetyreport/services/community_auth_link_channel.dart';
import 'package:safetyreport/services/file_export_service.dart';
import 'package:safetyreport/services/file_manager_service.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/services/permission_service.dart';
import 'package:safetyreport/services/secure_storage_migration.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/system_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import 'support/native_trace_recorder.dart';

const _permissions = 'com.fentanest.mysafetyreport/permissions';
const _attestation = 'com.fentanest.mysafetyreport/attestation';
const _communityAuth = 'com.fentanest.mysafetyreport/community_auth';
const _fileExport = 'com.fentanest.mysafetyreport/file_export';
const _appExit = 'com.fentanest.mysafetyreport/app_exit';
const _secureStorage = 'com.fentanest.mysafetyreport/secure_storage';
const _appFileStorage = 'com.fentanest.app_file_storage/files';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('Dart to native channel calls stay on the recorded contract', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final trace = NativeChannelTrace(messenger, reply: _reply);
    trace.install(const [
      _permissions,
      _attestation,
      _communityAuth,
      _fileExport,
      _appExit,
      _secureStorage,
      _appFileStorage,
    ]);
    addTearDown(trace.dispose);

    await PermissionService.isNotificationListenerEnabled();
    await PermissionService.openNotificationListenerSettings();

    await SystemNotifications.cancelRead(
      reportNumbers: const [' 12345 ', 'abC', ''],
      groupIds: const [' grp-1 ', ''],
      all: true,
    );
    await SystemNotifications.cancelRead();

    await UserActionNotifier.show({
      'title': '나만의 안전신문고',
      'body': '앱을 열어 확인해 주세요.',
      'nav_tab': 0,
      'event_type': 'user_action_community_check_required',
      'scope': 'owner:dataset',
    });

    await SyncEngine.acquireFgs('신고 내역을 확인하는 중이에요.');
    await SyncEngine.updateFgsNotification(
      title: '동기화',
      message: '3/10',
      current: 3,
      total: 10,
    );
    await SyncEngine.releaseFgs();

    await const NativeWorkScheduler().registerPeriodicTask(
      'baseline-unique',
      'baseline-task',
      frequency: const Duration(minutes: 30),
      initialDelay: const Duration(minutes: 5),
      constraints: Constraints(
        networkType: NetworkType.connected,
        requiresBatteryNotLow: true,
      ),
    );
    await const NativeWorkScheduler().cancelByUniqueName('baseline-unique');

    CommunityAuthLinkChannel.start((_) async {});
    await pumpEventQueue(times: 20);

    await FileExportService().export(const <ManagedFile>[], (_, _) {});
    await FileExportService().cancel();

    await AppExit.pop();

    await SecureStorageMigration.checkReady(isAndroid: true);

    await ChannelSharingRestartNative().eligibility();

    expectJsonSnapshot(trace.calls, 'method_channel_trace.json');
  });
}

Object? _reply(MethodCall call) {
  switch (call.method) {
    case 'startSyncFgs':
    case 'clearSecureStorageUnreadableStarts':
      return true;
    case 'isNotificationListenerEnabled':
      return false;
    case 'storedSecureEntries':
      return 0;
    case 'scheduleWork':
      return {'registered': true, 'states': <String>['ENQUEUED']};
    case 'export':
      return {'exported': 0, 'failed': 0, 'cancelled': false};
    default:
      return null;
  }
}
