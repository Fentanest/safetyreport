import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/support_device_info.dart';
import 'package:safetyreport/services/support_links.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.fentanest.mysafetyreport/permissions');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    final label = platform == TargetPlatform.iOS ? 'iOS' : 'Android';
    test('$label inquiry uses only OS release and hardware model', () async {
      final release = platform == TargetPlatform.iOS ? '18.1' : '15';
      final model = platform == TargetPlatform.iOS ? 'iPhone12,1' : 'SM-S911N';
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'getDeviceModel');
        return {
          'model': model,
          'release': release,
          'name': 'Private owner phone',
          'identifierForVendor': 'private-id',
          'serial': 'private-serial',
          'androidId': 'private-android-id',
        };
      });
      final info = await SupportDeviceInfo.read(platform: platform);
      final uri = SupportLinks.bugReport(
        appVersion: '2.7.4',
        buildNumber: '214',
        modeLabel: '',
        platformLabel: info.platform,
        osLabel: info.osLabel,
        deviceModel: info.model,
      );
      expect(uri.queryParameters['platform'], label);
      expect(uri.queryParameters['os-version'], '$label $release');
      expect(uri.queryParameters['device-model'], model);
      expect(uri.toString(), isNot(contains('Private')));
      expect(uri.toString(), isNot(contains('private-')));
      expect(uri.queryParameters.keys, isNot(contains('name')));
    });
  }

  test(
    'missing iOS bridge leaves unavailable fields empty with iOS selected',
    () async {
      final info = await SupportDeviceInfo.read(platform: TargetPlatform.iOS);
      final q = SupportLinks.bugReport(
        appVersion: '',
        buildNumber: '',
        modeLabel: '',
        platformLabel: info.platform,
        osLabel: info.osLabel,
        deviceModel: info.model,
      ).queryParameters;
      expect(q['platform'], 'iOS');
      expect(q.containsKey('os-version'), isFalse);
      expect(q.containsKey('device-model'), isFalse);
    },
  );

  test('iOS name and identifiers cannot supply a missing model', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {
        'name': 'Owner iPhone',
        'identifierForVendor': 'private-id',
        'release': '18.1',
      },
    );
    final info = await SupportDeviceInfo.read(platform: TargetPlatform.iOS);
    expect(info.model, isEmpty);
    expect(info.osLabel, 'iOS 18.1');
  });
}
