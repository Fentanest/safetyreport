// Explicit two-platform session fixture; run with SR_OFFICIAL_IOS_TEST=true.
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    group(platform.name, () {
      late Map<String, dynamic> fixture;
      final sent = <http.Request>[];
      var logins = 0;
      Object? phone = '01011111111';
      var wrongAccount = false, changeAccount = false, rejectDetail = false;
      setUp(() async {
        expect(const bool.fromEnvironment('SR_OFFICIAL_IOS_TEST'), isTrue);
        StandaloneAuthService.invalidateOperations();
        SafepeopleApiService.resetForTest();
        debugDefaultTargetPlatformOverride = platform;
        messenger.setMockMethodCallHandler(
          OfficialIosTransport.channel,
          (call) async => {
            'portalUA': 'fixture',
            'cfNetwork': 'fixture',
            'darwin': 'fixture',
            'systemVersion': 'fixture',
            'deviceModel': 'iPhone',
            'deviceID': 'A1234567-1234-1234-1234-123456789ABC',
          },
        );
        if (platform == TargetPlatform.iOS) {
          await SafepeopleClientIdentity.prepareIosFixture();
        }
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'member',
          AppPrefsKeys.secureStorageV10Migrated: true,
        });
        FlutterSecureStorage.setMockInitialValues({
          AppPrefsKeys.standalonePassword: 'synthetic-password',
        });
        fixture =
            ((jsonDecode(
                          File(
                            'contracts/safepeople-read-vectors.json',
                          ).readAsStringSync(),
                        )
                        as Map)['base']
                    as Map)
                .cast<String, dynamic>();
        sent.clear();
        logins = 0;
        phone = '01011111111';
        wrongAccount = changeAccount = rejectDetail = false;
        SafepeopleApiService.enabledForTest = true;
        SafepeopleApiService.sleepForTest = (_) async {};
        SafepeopleClientIdentity.setDeviceForTest('30', 'fixture');
        SafepeopleApiService.httpClientFactoryForTest = () =>
            MockClient((r) async {
              sent.add(r);
              Map body;
              if (r.url.path.endsWith('/login')) {
                logins++;
                body = {
                  'resCd': '0',
                  'accessToken': 'token-$logins',
                  'loginList': [
                    {
                      'cId': wrongAccount ? 'other' : 'member',
                      'cPhone2': phone,
                      'cPhone': '01099999999',
                    },
                  ],
                };
                if (changeAccount) {
                  await (await SharedPreferences.getInstance()).setString(
                    AppPrefsKeys.standaloneUsername,
                    'other',
                  );
                  StandaloneAuthService.invalidateOperations();
                }
              } else if (r.url.path.endsWith('mySingoDetail')) {
                if (rejectDetail) {
                  rejectDetail = false;
                  phone = '01022222222';
                  return http.Response(
                    jsonEncode({
                      'head': {'result_code': '401'},
                      'body': {},
                    }),
                    401,
                  );
                }
                body = fixture['detail'] as Map;
              } else if (r.url.path.endsWith('selectVhclSafeReport')) {
                body = {'resCd': '0', 'vhclData': fixture['vehicle']};
              } else {
                throw StateError('unexpected fixture path');
              }
              return http.Response(
                jsonEncode({
                  'head': {'result_code': '200'},
                  'body': body,
                }),
                200,
                headers: {
                  'content-type': 'application/json; charset=utf-8',
                  'set-cookie': 'WMONID=fixture; Path=/',
                },
              );
            });
      });
      tearDown(() async {
        await SafepeopleClientIdentity.revokeIosFixture();
        debugDefaultTargetPlatformOverride = null;
        SafepeopleApiService.enabledForTest = false;
        SafepeopleApiService.httpClientFactoryForTest = null;
        SafepeopleApiService.sleepForTest = null;
        messenger.setMockMethodCallHandler(OfficialIosTransport.channel, null);
      });
      Future<void> detail() async {
        await SafepeopleApiService.fetchDetail(
          'SYN1',
          previous: () async =>
              (fixture['previous'] as Map?)?.cast<String, dynamic>(),
        );
      }

      Map body(http.Request r) => (jsonDecode(r.body) as Map)['body'] as Map;
      test(
        '${platform.name}: legacy video does not collect phone; member detail collects exactly once',
        () async {
          final scope = (await StandaloneAuthService.nativeCredentials())!;
          await StandaloneAuthService.saveNativeSession(
            scope,
            OfficialSession(
              token: 'legacy',
              username: 'member',
              epoch: '',
              allCookies: true,
              expiresAt: DateTime.now()
                  .add(const Duration(hours: 1))
                  .millisecondsSinceEpoch,
              cookies: const {'WMONID': 'old'},
            ),
          );
          final uri = Uri.https(
            'm.safetyreport.go.kr',
            '/fileDown/fixture.mp4',
          );
          final d = fixture['detail'] as Map;
          final singo = d['singoList'] as Map;
          singo['cFilesArr'] = ['fixture.mp4'];
          singo['urlRfilesArr'] = [uri.path];
          singo['tokens'] = base64UrlEncode(utf8.encode('synthetic-video-0'));
          final video = SafepeopleVideoSession('SYN1');
          await video.resolve(uri);
          video.dispose();
          expect(logins, 0);
          expect(body(sent.single)['cPhoneNumber'], '');
          await detail();
          await detail();
          expect(logins, 1);
          final requests = sent
              .where((r) => r.url.path.endsWith('mySingoDetail'))
              .skip(1);
          expect(
            requests.map((r) => body(r)['cPhoneNumber']),
            everyElement('01011111111'),
          );
        },
      );
      test(
        '${platform.name}: explicit absence does not borrow cPhone or repeat login',
        () async {
          phone = null;
          await detail();
          await detail();
          expect(logins, 1);
          expect(
            sent
                .where((r) => r.url.path.contains('/singo/'))
                .map((r) => body(r)['cPhoneNumber']),
            everyElement(''),
          );
        },
      );
      test(
        '${platform.name}: 401 regenerates both token and phone in body',
        () async {
          rejectDetail = true;
          await detail();
          expect(logins, 2);
          final details = sent
              .where((r) => r.url.path.endsWith('mySingoDetail'))
              .toList();
          expect(body(details[0])['cPhoneNumber'], '01011111111');
          expect(body(details[1])['cPhoneNumber'], '01022222222');
          expect(body(details[1])['accessToken'], 'token-2');
          expect(body(sent.last)['cPhoneNumber'], '');
        },
      );
      test(
        '${platform.name}: malformed member info stops before detail',
        () async {
          phone = '010-1111-1111';
          await expectLater(
            detail(),
            throwsA(isA<OfficialMemberInfoException>()),
          );
          expect(sent, hasLength(1));
        },
      );
      test(
        '${platform.name}: mismatched login account stops before detail',
        () async {
          wrongAccount = true;
          await expectLater(
            detail(),
            throwsA(isA<OfficialMemberInfoException>()),
          );
          expect(sent, hasLength(1));
        },
      );
      test(
        '${platform.name}: late account A response cannot save after B takes over',
        () async {
          changeAccount = true;
          await expectLater(
            detail(),
            throwsA(isA<AuthTemporarilyUnavailableException>()),
          );
          expect(sent, hasLength(1));
          expect(
            await const FlutterSecureStorage().read(
              key: StandaloneAuthService.nativeSessionStorageKey,
            ),
            isNull,
          );
        },
      );
    });
  }
}
