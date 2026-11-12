import 'dart:convert';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/gate/community_device_label.dart';
import 'package:safetyreport/navigation/native_call_router.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/community_auth_link_channel.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CommunityAuthLinkChannel.channel, null);
  });

  test('keychain policy waits for first unlock and does not synchronize', () {
    expect(
      appIosSecureStorageOptions.toMap()['accessibility'],
      'first_unlock_this_device',
    );
    expect(appIosSecureStorageOptions.toMap()['synchronizable'], 'false');
    expect(appSecureStorageOptions.toMap()['resetOnError'], 'false');
  });

  test('iOS unsupported capabilities never touch Android channels', () async {
    final calls = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'com.fentanest.mysafetyreport/permissions',
      'com.fentanest.mysafetyreport/attestation',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        calls.add(call.method);
        throw StateError('Android channel invoked');
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(MethodChannel(name), null),
      );
    }
    await expectLater(
      NativeWorkScheduler.ensureStatusCheck(),
      throwsUnsupportedError,
    );
    final prefs = await SharedPreferences.getInstance();
    expect(
      jsonDecode(prefs.getString('community_schedule_failure')!)['code'],
      'unsupported_ios',
    );
    await NativeCallRouter.instance.start();
    expect(await CommunityDeviceLabel.read(), '이 기기');
    expect(calls, isEmpty);
  });

  test('iOS control uses its native contract channel', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel(campaignControlChannelName),
      (call) async {
        expect(call.method, 'status');
        return {'code': 'Recovering', 'grant': false};
      },
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(
        const MethodChannel(campaignControlChannelName),
        null,
      ),
    );
    expect(
      (await methodChannelInvoker()('status', {'protocol': 1}))?['code'],
      'Recovering',
    );
  });

  test('iOS does not reuse Android official app identity', () async {
    await expectLater(
      SafepeopleClientIdentity.head(),
      throwsA(isA<OfficialIosIdentityPending>()),
    );
  });

  test('cold and warm callbacks consume the shared inbox once', () async {
    String? pending =
        'com.fentanest.mysafetyreport://auth/callback?code=cold-fixture';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CommunityAuthLinkChannel.channel, (
          call,
        ) async {
          final value = pending;
          pending = null;
          return value;
        });
    final received = <String>[];
    CommunityAuthLinkChannel.start((link) async {
      received.add(link);
    });
    await Future<void>.delayed(Duration.zero);
    expect(received, hasLength(1));
    pending = 'com.fentanest.mysafetyreport://auth/callback?code=warm-fixture';
    await CommunityAuthLinkChannel.drain();
    await CommunityAuthLinkChannel.drainInitial();
    expect(received, hasLength(2));
    expect(received.last, contains('warm-fixture'));
  });
}
