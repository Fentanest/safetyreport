import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const fixtureBuild = bool.fromEnvironment('SR_OFFICIAL_IOS_TEST');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final profile = <String, String>{
    'portalUA': 'WKWebView synthetic fixture UA',
    'cfNetwork': 'fixture-cf',
    'darwin': 'fixture-darwin',
    'systemVersion': 'fixture-os',
    'deviceModel': 'iPhone',
    'deviceID': 'A1234567-1234-1234-1234-123456789ABC',
  };
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  });
  tearDown(() async {
    await SafepeopleClientIdentity.revokeIosFixture();
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(OfficialIosTransport.channel, null);
  });
  test(
    'release rejects every combination of fixture flag and ready profile',
    () {
      for (final build in [false, true]) {
        for (final ready in [false, true]) {
          expect(
            officialIosFixtureAvailable(
              release: true,
              fixtureBuild: build,
              prepared: ready,
            ),
            isFalse,
          );
        }
      }
    },
  );
  test(
    'fixture profile succeeds only in explicitly defined test build',
    () async {
      var calls = 0;
      messenger.setMockMethodCallHandler(OfficialIosTransport.channel, (
        call,
      ) async {
        calls++;
        return profile;
      });
      expect(
        SafepeopleClientIdentity.requireSupported,
        throwsA(isA<OfficialIosIdentityPending>()),
      );
      if (!fixtureBuild) {
        expect(
          SafepeopleClientIdentity.prepareIosFixture,
          throwsA(isA<OfficialIosIdentityPending>()),
        );
        expect(calls, 0);
        return;
      }
      await Future.wait([
        SafepeopleClientIdentity.prepareIosFixture(),
        SafepeopleClientIdentity.prepareIosFixture(),
      ]);
      expect(calls, 1);
      await SafepeopleClientIdentity.prepareIosFixture();
      expect(
        calls,
        1,
        reason: 'successful engine profile stays cached until revoke',
      );
      final head = await SafepeopleClientIdentity.head();
      expect(head, {
        'appid': 'kr.go.safepeople',
        'system_name': 'iOS',
        'app_name': 'MobileClient',
        'system_version': 'fixture-os',
        'app_version': '2.5.4',
        'screen_id': '',
        'service_id': 'smartOffice',
        'phone_no': '',
        'action': 'defensiveCode',
        'callback_function': '',
        'device_md': 'iPhone',
        'callback_request_data_flag': '',
        'device_id': profile['deviceID'],
      });
      expect(SafepeopleClientIdentity.jsonHeaders('WMONID=mobile'), {
        'User-Agent':
            'MobileClient/2.1.5.5 CFNetwork/fixture-cf Darwin/fixture-darwin',
        'Accept': 'application/json',
        'Content-Type': 'application/json; charset=utf-8',
        'Accept-Encoding': 'gzip, deflate, br',
        'Accept-Language': 'ko-KR,ko;q=0.9',
        'Cookie': 'WMONID=mobile',
      });
      final file = SafepeopleClientIdentity.fileHeaders('WMONID=mobile');
      expect(file['Accept'], '*/*');
      expect(file.containsKey('Content-Type'), isFalse);
      expect(file.containsKey('Range'), isFalse);
      expect(SafepeopleClientIdentity.portalUserAgent, profile['portalUA']);
      await SafepeopleClientIdentity.revokeIosFixture();
      for (final host in ['m.safetyreport.go.kr', 'www.safetyreport.go.kr']) {
        expect(
          () => SafepeopleClientIdentity.requireSupportedUri(
            Uri.https(host, '/fileDown/a'),
          ),
          throwsA(isA<OfficialIosIdentityPending>()),
        );
      }
    },
  );
  test('failed preparation retries and revoke rejects late success', () async {
    if (!fixtureBuild) return;
    var calls = 0;
    messenger.setMockMethodCallHandler(OfficialIosTransport.channel, (
      call,
    ) async {
      if (++calls == 1) throw PlatformException(code: 'profile_unavailable');
      return profile;
    });
    await expectLater(
      SafepeopleClientIdentity.prepareIosFixture(),
      throwsA(isA<OfficialIosTransportException>()),
    );
    await SafepeopleClientIdentity.prepareIosFixture();
    expect(calls, 2);
    await SafepeopleClientIdentity.revokeIosFixture();
    final reply = Completer<Map<String, String>>();
    messenger.setMockMethodCallHandler(
      OfficialIosTransport.channel,
      (call) => reply.future,
    );
    final pending = SafepeopleClientIdentity.prepareIosFixture();
    final failure = expectLater(
      pending,
      throwsA(isA<OfficialIosTransportException>()),
    );
    await SafepeopleClientIdentity.revokeIosFixture();
    reply.complete(profile);
    await failure;
    expect(
      SafepeopleClientIdentity.requireSupported,
      throwsA(isA<OfficialIosIdentityPending>()),
    );
  });
}
