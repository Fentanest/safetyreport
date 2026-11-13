// Explicit two-platform session fixture; run with SR_OFFICIAL_IOS_TEST=true.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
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
      var wrongAccount = false,
          changeAccount = false,
          rejectDetail = false,
          oldShape = false;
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
        wrongAccount = changeAccount = rejectDetail = oldShape = false;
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
                  // 원래(회원 목록이 없던) 로그인 응답 모양도 만들 수 있다.
                  if (!oldShape)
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
      // 번호를 알 수 없는 로그인 응답(형식 오류·다른 계정): 로그인 실패가 아니다.
      // Android는 이전처럼 빈 번호로 조회하고, iPhone은 값을 지어내지 않고 보내지 않는다.
      for (final entry in {
        'malformed member info': () => phone = '010-1111-1111',
        'mismatched login account': () => wrongAccount = true,
      }.entries) {
        test('${platform.name}: ${entry.key} is not a login failure', () async {
          entry.value();
          if (platform == TargetPlatform.iOS) {
            await expectLater(
              detail(),
              throwsA(isA<OfficialMemberInfoException>()),
            );
            expect(sent, hasLength(1)); // 로그인뿐, 상세 요청 없음
            return;
          }
          await detail();
          await detail();
          expect(logins, 1, reason: 'unconfirmed is remembered, no relogin');
          final details = sent.where(
            (r) => r.url.path.endsWith('mySingoDetail'),
          );
          expect(details, isNotEmpty);
          expect(details.map((r) => body(r)['cPhoneNumber']), everyElement(''));
          // 번호를 쓰지 않는 요청은 이전과 똑같이 나간다.
          expect(
            sent.where((r) => r.url.path.endsWith('selectVhclSafeReport')),
            isNotEmpty,
          );
        });
      }
      test('${platform.name}: original login response shape', () async {
        oldShape = true;
        if (platform == TargetPlatform.iOS) {
          await expectLater(
            detail(),
            throwsA(isA<OfficialMemberInfoException>()),
          );
          expect(sent, hasLength(1));
          return;
        }
        // Android: 로그인 응답에 회원 목록이 없어도 이전과 같은 요청이 나간다.
        await detail();
        final details = sent.where((r) => r.url.path.endsWith('mySingoDetail'));
        expect(details, isNotEmpty);
        expect(details.map((r) => body(r)['cPhoneNumber']), everyElement(''));
        expect(logins, 1);
        expect(
          sent.where((r) => r.url.path.endsWith('selectVhclSafeReport')),
          isNotEmpty,
        );
      });
      Map<String, dynamic> stored() => {
        'token': 'old-token',
        'username': 'member',
        'epoch': '',
        'expires_at': DateTime.now()
            .add(const Duration(hours: 1))
            .millisecondsSinceEpoch,
        'cookies': {'WMONID': 'old-cookie'},
        'member_phone': '01011111111',
        'member_checked': true,
      };
      for (final kind in [
        'broken JSON',
        'wrong account',
        'wrong epoch',
        'broken phone',
      ]) {
        test(
          '${platform.name}: $kind stored session logs in once and persists',
          () async {
            final data = stored();
            if (kind == 'wrong account') data['username'] = 'other';
            if (kind == 'wrong epoch') data['epoch'] = 'old';
            if (kind == 'broken phone') data['member_phone'] = 'bad';
            await const FlutterSecureStorage().write(
              key: StandaloneAuthService.nativeSessionStorageKey,
              value: kind == 'broken JSON' ? '{broken' : jsonEncode(data),
            );
            await detail();
            await detail();
            expect(logins, 1);
            expect(sent.first.url.path, endsWith('/login'));
            // Android의 손상 번호 세션은 기존 쿠키를 유지한다. iOS는 전체를 거절한다.
            expect(
              sent.first.headers['cookie'] ?? '',
              platform == TargetPlatform.android && kind == 'broken phone'
                  ? contains('old-cookie')
                  : isNot(contains('old-cookie')),
            );
            final scope = (await StandaloneAuthService.nativeCredentials())!;
            final session = (await StandaloneAuthService.readNativeSession(
              scope,
            ))!;
            expect(session.token, 'token-1');
            expect(session.username, scope.username);
            expect(session.epoch, scope.epoch);
            expect(session.memberPhone, '01011111111');
            expect(session.memberPhoneChecked, isTrue);
            expect(
              sent
                  .where((r) => r.url.path.endsWith('mySingoDetail'))
                  .map((r) => body(r)['cPhoneNumber']),
              everyElement('01011111111'),
            );
          },
        );
      }
      for (final invalid in ['account', 'phone', 'shape']) {
        test(
          '${platform.name}: replacement login $invalid still validates member without repeating',
          () async {
            await const FlutterSecureStorage().write(
              key: StandaloneAuthService.nativeSessionStorageKey,
              value: '{broken',
            );
            if (invalid == 'account') wrongAccount = true;
            if (invalid == 'phone') phone = 'bad';
            if (invalid == 'shape') oldShape = true;
            if (platform == TargetPlatform.iOS) {
              await expectLater(
                detail(),
                throwsA(isA<OfficialMemberInfoException>()),
              );
              await expectLater(
                detail(),
                throwsA(isA<OfficialMemberInfoException>()),
              );
              expect(logins, 1);
              expect(sent, hasLength(1));
            } else {
              await detail();
              await detail();
              expect(logins, 1);
            }
          },
        );
      }
      test(
        '${platform.name}: replacement session write failure stops after one login',
        () async {
          final failure = StateError('synthetic session write failure');
          FlutterSecureStoragePlatform.instance = _FailSessionWrite({
            AppPrefsKeys.standalonePassword: 'synthetic-password',
            StandaloneAuthService.nativeSessionStorageKey: '{broken',
          }, failure);
          await expectLater(detail(), throwsA(same(failure)));
          expect(logins, 1);
          expect(
            sent,
            hasLength(1),
            reason: 'no detail or hidden login retry after failed save',
          );
          expect(
            await const FlutterSecureStorage().read(
              key: StandaloneAuthService.nativeSessionStorageKey,
            ),
            '{broken',
          );
        },
      );
      test('${platform.name}: credential read failure', () async {
        StandaloneAuthService.passwordReaderOverride = () async =>
            throw StateError('fixture read failure');
        try {
          if (platform == TargetPlatform.iOS) {
            await expectLater(
              StandaloneAuthService.nativeCredentials(),
              throwsA(isA<AuthTemporarilyUnavailableException>()),
            );
          } else {
            expect(await StandaloneAuthService.nativeCredentials(), isNull);
          }
          expect(sent, isEmpty);
        } finally {
          StandaloneAuthService.passwordReaderOverride = null;
        }
      });
      test(
        '${platform.name}: same-named WMONID never crosses m and www',
        () async {
          if (platform != TargetPlatform.iOS) return;
          final future = DateTime.now()
              .add(const Duration(hours: 1))
              .millisecondsSinceEpoch;
          OfficialSession session(String wmonid, bool all) => OfficialSession(
            token: 'tok-$wmonid',
            username: 'member',
            epoch: '',
            allCookies: all,
            expiresAt: future,
            memberPhone: all ? '' : null,
            cookies: {'JSESSIONID': 'sess-$wmonid', 'WMONID': wmonid},
          );
          await const FlutterSecureStorage().write(
            key: StandaloneAuthService.nativeSessionStorageKey,
            value: session('native-m', true).encode(),
          );
          await const FlutterSecureStorage().write(
            key: StandaloneAuthService.sessionStorageKey,
            value: session('portal-www', false).encode(),
          );
          final m = await SafepeopleApiService.officialFileHeaders(
            Uri.https('m.safetyreport.go.kr', '/fileDown/a.jpg'),
          );
          final www = await SafepeopleApiService.officialFileHeaders(
            Uri.https('www.safetyreport.go.kr', '/fileDown/a.jpg'),
          );
          expect(m!['Cookie'], contains('WMONID=native-m'));
          expect(m['Cookie'], isNot(contains('portal-www')));
          expect(www!['Cookie'], contains('WMONID=portal-www'));
          expect(www['Cookie'], isNot(contains('native-m')));
          expect(sent, isEmpty);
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

class _FailSessionWrite extends TestFlutterSecureStoragePlatform {
  _FailSessionWrite(super.data, this.failure);
  final Object failure;
  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    if (key == StandaloneAuthService.nativeSessionStorageKey) throw failure;
    await super.write(key: key, value: value, options: options);
  }
}
