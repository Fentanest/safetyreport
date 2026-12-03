import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const secure = FlutterSecureStorage();
  final contract =
      jsonDecode(
            File('contracts/safepeople-read-vectors.json').readAsStringSync(),
          )
          as Map;
  late Map<String, dynamic> input;
  late DateTime now;
  var logins = 0, portalCalls = 0;
  final paths = <String>[], times = <DateTime>[], sleeps = <Duration>[];
  final requests = <http.Request>[];
  // 기관 이름 검색 응답(말단명 → 결과 행). 비어 있으면 결과 없음(rowEnd 1).
  var agencyRows = <Map<String, dynamic>>[];
  Future<http.Response?> Function(http.Request)? handler;
  void loadCase(String prefix) {
    final c = (contract['cases'] as List).firstWhere(
      (c) => (c['name'] as String).startsWith(prefix),
    );
    input = jsonDecode(jsonEncode(contract['base'])) as Map<String, dynamic>;
    for (final edit in c['edits'] as List) {
      final parts = (edit['path'] as String).split('.');
      dynamic current = input;
      for (final part in parts.take(parts.length - 1)) {
        current = current is List ? current[int.parse(part)] : current[part];
      }
      final key = current is List ? int.parse(parts.last) : parts.last;
      if (edit['remove'] == true) {
        current.remove(key);
      } else {
        current[key] = jsonDecode(jsonEncode(edit['value']));
      }
    }
  }

  http.Response response(
    Map<String, dynamic> body, {
    int status = 200,
    String code = '200',
    Map<String, String>? headers,
  }) => http.Response(
    jsonEncode({
      'head': {'result_code': code},
      'body': body,
    }),
    status,
    headers: {'content-type': 'application/json; charset=UTF-8', ...?headers},
  );

  setUp(() {
    StandaloneAuthService.invalidateOperations();
    SafepeopleApiService.resetForTest();
    StandaloneApiService.resetPacingForTest();
    now = DateTime.utc(2026, 10, 24);
    input = jsonDecode(jsonEncode(contract['base'])) as Map<String, dynamic>;
    paths.clear();
    times.clear();
    sleeps.clear();
    requests.clear();
    agencyRows = [];
    SafepeopleClientIdentity.setDeviceForTest('30', 'Redmi K20 Pro');
    handler = null;
    logins = portalCalls = 0;
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.secureStorageV10Migrated: true,
    });
    FlutterSecureStorage.setMockInitialValues({
      AppPrefsKeys.standalonePassword: 'password-secret',
      StandaloneAuthService.sessionStorageKey: OfficialSession(
        token: 'portal-secret',
        username: 'tester',
        epoch: '',
        expiresAt: DateTime.now()
            .add(const Duration(hours: 1))
            .millisecondsSinceEpoch,
        cookies: const {'JSESSIONID': 'portal-cookie-secret'},
      ).encode(),
    });
    SafepeopleApiService.enabledForTest = true;
    SafepeopleApiService.nowForTest = () => now;
    SafepeopleApiService.sleepForTest = (delay) async {
      sleeps.add(delay);
      now = now.add(delay);
    };
    StandaloneApiService.abortWait = null;
    StandaloneApiService.nativeEvidenceForTest = (_) async =>
        input['previous'] as Map<String, dynamic>?;
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((request) async {
          portalCalls++;
          expect(request.url.host, 'www.safetyreport.go.kr');
          expect(request.headers['Authorization'], 'BEARER portal-secret');
          return http.Response('{"result":{"C_NO":"SYN1","portal":true}}', 200);
        });
    SafepeopleApiService.httpClientFactoryForTest = () => MockClient((
      request,
    ) async {
      paths.add(request.url.path);
      times.add(now);
      requests.add(request);
      expect(request.url.host, 'm.safetyreport.go.kr');
      expect(
        request.method,
        request.url.path.startsWith('/fileDown/') ? 'GET' : 'POST',
      );
      expect(request.followRedirects, isFalse);
      expect(request.headers.containsKey('Authorization'), isFalse);
      final custom = await handler?.call(request);
      if (custom != null) return custom;
      final body = (jsonDecode(request.body) as Map)['body'] as Map;
      if (request.url.path == '/api/sys/insttSub3') {
        expect(body.containsKey('accessToken'), isFalse);
        final start = (body['rNum'] as int) - 1;
        final page = agencyRows.skip(start).take(10).toList();
        return response({
          'resCd': '0',
          'subList': page,
          'rowEnd': start + 10 >= agencyRows.length ? '1' : '0',
        });
      }
      if (request.url.path == '/api/usr/login') {
        logins++;
        expect(body['cPass'], 'password-secret');
        return response(
          {
            'resCd': '0',
            'accessToken': 'native-secret-$logins',
            'loginList': [
              {'cId': 'tester', 'cPhone2': '01012345678'},
            ],
          },
          headers: {'set-cookie': 'JSESSIONID=native-cookie-secret; Path=/'},
        );
      }
      expect(body['accessToken'], 'native-secret-$logins');
      expect(body.containsKey('cPass'), isFalse);
      if (request.url.path.endsWith('mySingoDetail')) {
        return response(input['detail'] as Map<String, dynamic>);
      }
      if (request.url.path.endsWith('selectVhclSafeReport')) {
        return response({'resCd': '0', 'vhclData': input['vehicle']});
      }
      if (request.url.path.endsWith('selectMySafeReportSplmnt')) {
        return response({'resCd': '0', 'splmntData': input['supplement']});
      }
      fail('Unexpected read route');
    });
  });

  tearDown(() {
    SafepeopleApiService.enabledForTest = false;
    SafepeopleApiService.httpClientFactoryForTest = null;
    SafepeopleApiService.sleepForTest = null;
    SafepeopleApiService.nowForTest = null;
    StandaloneApiService.nativeEvidenceForTest = null;
    StandaloneApiService.httpClientFactoryForTest = null;
    StandaloneApiService.abortWait = null;
  });

  test(
    'actual detail entry point uses native, keeps portal session, reuses secure native token',
    () async {
      final first = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(first.envelope['source_api'], 'safepeople-app-v1');
      expect(jsonEncode(first.envelope), isNot(contains('secret')));
      await StandaloneApiService.fetchReportDetail('SYN1');
      expect(logins, 1);
      expect(portalCalls, 0);
      expect(await StandaloneAuthService.getStoredToken(), 'portal-secret');
      final stored = OfficialSession.decode(
        await secure.read(key: StandaloneAuthService.nativeSessionStorageKey),
      );
      expect(stored?.token, 'native-secret-1');
      for (var i = 1; i < times.length; i++) {
        expect(
          times[i].difference(times[i - 1]),
          greaterThanOrEqualTo(SafepeopleApiService.requestInterval),
        );
      }
    },
  );

  void useNewAnswer() {
    final cases = contract['cases'] as List;
    final testCase = cases.firstWhere(
      (c) => (c['name'] as String).startsWith('new answer without code'),
    );
    input['detail']['answerList'] = jsonDecode(
      jsonEncode(testCase['edits'][0]['value']),
    );
  }

  test(
    'agency search without a match keeps portal fallback before extra reads',
    () async {
      useNewAnswer();
      agencyRows = [
        {'cd': '7654321', 'fullNm': '다른 합성기관'},
      ];
      final result = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(result.result['portal'], true);
      expect(
        StandaloneApiService.lastPortalReason,
        'native_agency_code_unverified',
      );
      expect(
        StandaloneApiService.portalReasonLabel(
          StandaloneApiService.lastPortalReason!,
        ),
        '처리기관 코드를 앱용 조회로 확인하지 못함',
      );
      expect(portalCalls, 1);
      expect(paths, contains('/api/sys/insttSub3'));
      expect(paths.any((p) => p.endsWith('selectVhclSafeReport')), false);
    },
  );

  void portalAnswers(String Function() code) {
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((request) async {
          portalCalls++;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'result': {
                  'C_NO': 'SYN1',
                  'portal': true,
                  'answers': [
                    {'C_MANAGE_ORG_NAME': '합성기관', 'C_MANAGE_ORG': code()},
                  ],
                },
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        });
  }

  test(
    'a code learned from a portal answer keeps later reports of that agency on the app API',
    () async {
      useNewAnswer();
      portalAnswers(() => '7777777');
      final first = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(first.result['portal'], true);
      expect(portalCalls, 1);

      final second = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(second.envelope['source_api'], 'safepeople-app-v1');
      expect(
        (second.result['answers'] as List).single['C_MANAGE_ORG'],
        '7777777',
      );
      expect((second.envelope['compatibility'] as Map)['agency_code_sources'], [
        'portal_answer',
      ]);
      expect(portalCalls, 1, reason: '같은 기관의 두 번째 신고는 포털로 가지 않는다');
    },
  );

  test(
    'two different portal codes for one agency name stop the reuse',
    () async {
      useNewAnswer();
      var code = '7777777';
      portalAnswers(() => code);
      await StandaloneApiService.fetchReportDetail('SYN1');
      await SafepeopleApiService.learnAgencyCodesFromPortal({
        'result': {
          'answers': [
            {'C_MANAGE_ORG_NAME': '합성기관', 'C_MANAGE_ORG': '8888888'},
          ],
        },
      });
      code = '8888888';
      final again = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(again.result['portal'], true);
      expect(portalCalls, 2, reason: '코드가 엇갈린 이름은 다시 포털로 받는다');
    },
  );

  test(
    'unique full-name agency search fills the code, records the source and is cached',
    () async {
      useNewAnswer();
      agencyRows = [
        for (var i = 0; i < 14; i++) {'cd': '90000$i', 'fullNm': '서울 합성기관 $i'},
        {'cd': '1234567', 'fullNm': '합성기관'},
      ];
      final first = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(first.envelope['source_api'], 'safepeople-app-v1');
      expect(StandaloneApiService.lastPortalReason, isNull);
      expect(
        (first.result['answers'] as List).single['C_MANAGE_ORG'],
        '1234567',
      );
      expect((first.envelope['compatibility'] as Map)['agency_code_sources'], [
        'instt_search',
      ]);
      // 15건 → 두 쪽(1, 11)을 끝까지 읽는다.
      final searches = requests
          .where((r) => r.url.path == '/api/sys/insttSub3')
          .map((r) => ((jsonDecode(r.body) as Map)['body'] as Map)['rNum'])
          .toList();
      expect(searches, [1, 11]);
      expect(portalCalls, 0);
      requests.clear();
      await StandaloneApiService.fetchReportDetail('SYN1');
      expect(
        requests.where((r) => r.url.path == '/api/sys/insttSub3'),
        isEmpty,
      );
    },
  );

  test(
    'a business error on a later agency search page does not confirm or cache the earlier match',
    () async {
      useNewAnswer();
      agencyRows = [
        {'cd': '1234567', 'fullNm': '합성기관'},
        for (var i = 0; i < 14; i++) {'cd': '90000$i', 'fullNm': '서울 합성기관 $i'},
      ];
      handler = (request) async {
        if (request.url.path == '/api/sys/insttSub3') {
          final body = (jsonDecode(request.body) as Map)['body'] as Map;
          if (body['rNum'] == 11) return response({'resCd': '1'});
        }
        return null;
      };
      final result = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(result.result['portal'], true);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(AppPrefsKeys.nativeAgencyCodeCache), isNull);
    },
  );

  test('agency search keeps cookies the search responses set', () async {
    useNewAnswer();
    agencyRows = [
      for (var i = 0; i < 14; i++) {'cd': '90000$i', 'fullNm': '서울 합성기관 $i'},
      {'cd': '1234567', 'fullNm': '합성기관'},
    ];
    handler = (request) async {
      if (request.url.path == '/api/sys/insttSub3') {
        final body = (jsonDecode(request.body) as Map)['body'] as Map;
        if (body['rNum'] == 1) {
          return response(
            {
              'resCd': '0',
              'subList': agencyRows.take(10).toList(),
              'rowEnd': '0',
            },
            headers: {'set-cookie': 'SEARCHID=s1; Path=/'},
          );
        }
      }
      return null;
    };
    await StandaloneApiService.fetchReportDetail('SYN1');
    final second = requests.firstWhere(
      (r) =>
          r.url.path == '/api/sys/insttSub3' &&
          ((jsonDecode(r.body) as Map)['body'] as Map)['rNum'] == 11,
    );
    expect(second.headers['Cookie'], contains('SEARCHID=s1'));
    final vehicle = requests.firstWhere(
      (r) => r.url.path.endsWith('selectVhclSafeReport'),
    );
    expect(vehicle.headers['Cookie'], contains('SEARCHID=s1'));
  });

  for (final prefix in ['', '__Host-', '__Secure-']) {
    test(
      'app login, re-login and detail preserve "$prefix" cookie names',
      () async {
        final sessionName = '${prefix}JSESSIONID';
        final initial = {
          sessionName: 'native-cookie-secret',
          '${prefix}WMONID': 'monitor',
          '${prefix}safepeople.accessToken': 'cookie-access',
          '${prefix}safepeople.refreshToken': 'cookie-refresh',
          '${prefix}safepeople.loginState': 'Y',
          '${prefix}KEEP': 'k1',
        };
        var expired = false;
        handler = (request) async {
          if (request.url.path == '/api/usr/login') {
            logins++;
            final updates = logins == 1 ? initial : {sessionName: 'rotated'};
            return response(
              {
                'resCd': '0',
                'accessToken': 'native-secret-$logins',
                'loginList': [
                  {'cId': 'tester', 'cPhone2': '01012345678'},
                ],
              },
              headers: {
                'set-cookie': updates.entries
                    .map((e) => '${e.key}=${e.value}; Secure; Path=/')
                    .join(', '),
              },
            );
          }
          if (request.url.path.endsWith('mySingoDetail') && !expired) {
            expired = true;
            return response({}, status: 401, code: '401');
          }
          return null;
        };

        await StandaloneApiService.fetchReportDetail('SYN1');
        expect(logins, 2);
        final loginRequests = requests.where(
          (r) => r.url.path == '/api/usr/login',
        );
        expect(loginRequests.first.headers['Cookie'], isNull);
        expect(
          loginRequests.last.headers['Cookie']?.split('; '),
          unorderedEquals(initial.entries.map((e) => '${e.key}=${e.value}')),
        );
        final details = requests.where(
          (r) => r.url.path.endsWith('mySingoDetail'),
        );
        expect(
          details.first.headers['Cookie']?.split('; '),
          unorderedEquals(initial.entries.map((e) => '${e.key}=${e.value}')),
        );
        final rotated = {...initial, sessionName: 'rotated'};
        expect(
          details.last.headers['Cookie']?.split('; '),
          unorderedEquals(rotated.entries.map((e) => '${e.key}=${e.value}')),
        );
        final scope = (await StandaloneAuthService.nativeCredentials())!;
        expect(
          (await StandaloneAuthService.readNativeSession(scope))!.cookies,
          rotated,
        );
        expect((await StandaloneAuthService.storedSession())!.cookies, {
          'JSESSIONID': 'portal-cookie-secret',
        });
        expect(portalCalls, 0);
      },
    );
  }

  test('ambiguous agency search result uses the portal', () async {
    useNewAnswer();
    agencyRows = [
      {'cd': '1234567', 'fullNm': '합성기관'},
      {'cd': '2345678', 'fullNm': '합성기관'},
    ];
    final result = await StandaloneApiService.fetchReportDetail('SYN1');
    expect(result.result['portal'], true);
  });

  test(
    'requests carry the official app identity, head and per-path markers',
    () async {
      await StandaloneApiService.fetchReportDetail('SYN1');
      for (final r in requests) {
        expect(r.headers['User-Agent'], 'TECH_REAL');
        expect(r.headers['content_type'], 'application/json; charset=utf-8');
        expect(r.headers['Accept'], 'application/json');
        expect(r.headers.containsKey('Referer'), isFalse);
        final envelope = jsonDecode(r.body) as Map;
        final head = envelope['head'] as Map;
        expect(head['app_name'], '안전신문고');
        expect(head['app_version'], '3.3.0');
        expect(head['appid'], 'kr.go.safepeople');
        expect(head['system_name'], 'Android');
        expect(head['system_version'], '30');
        expect(head['device_id'], 'UNKNOWN');
        expect(head['device_md'], 'Redmi K20 Pro');
        expect(head['action'], 'defensiveCode');
        expect(head['service_id'], 'smartOffice');
        expect(head['callback_request_data_flag'], 'n');
        final body = envelope['body'] as Map;
        expect(body['langType'], 'K');
        if (r.url.path == '/api/usr/login') {
          expect(body.containsKey('jwtClientVersion'), isFalse);
          expect(body.containsKey('capabilityClientVersion'), isFalse);
          expect(r.headers.containsKey('Cookie'), isFalse);
        } else {
          expect(body['jwtClientVersion'], 'jwt-attach-d8a-v3');
          expect(body['capabilityClientVersion'], 'nis-auth-capability-t2-v1');
          expect(r.headers['Cookie'], 'JSESSIONID=native-cookie-secret');
        }
      }
      final ids = [
        for (final r in requests)
          int.parse(((jsonDecode(r.body) as Map)['head'] as Map)['screen_id']),
      ];
      expect(ids, List.generate(ids.length, (i) => i));
    },
  );

  test('native session keeps every cookie the app host sets', () async {
    handler = (request) async => request.url.path == '/api/usr/login'
        ? response(
            {
              'resCd': '0',
              'accessToken': 'native-secret-${++logins}',
              'loginList': [
                {'cId': 'tester', 'cPhone2': '01012345678'},
              ],
            },
            headers: {
              'set-cookie':
                  'JSESSIONID=native-cookie-secret; Path=/,SCOUTER=x1; Path=/',
            },
          )
        : null;
    await StandaloneApiService.fetchReportDetail('SYN1');
    final read = requests.firstWhere(
      (r) => r.url.path.endsWith('mySingoDetail'),
    );
    expect(
      read.headers['Cookie'],
      'JSESSIONID=native-cookie-secret; SCOUTER=x1',
    );
  });

  test(
    'active supplement stays on the app API (no portal deadline flag)',
    () async {
      loadCase('ongoing unanswered incomplete supplement stays on the app API');
      final result = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(result.envelope['source_api'], 'safepeople-app-v1');
      expect(result.result['SPLMNT_FNSH_YN'], isNull);
      expect(portalCalls, 0);
      expect(paths.last, '/api/singo/selectMySafeReportSplmnt');
    },
  );

  test('native 401 refreshes once without replacing portal token', () async {
    var expired = false;
    handler = (request) async {
      if (request.url.path.endsWith('mySingoDetail') && !expired) {
        expired = true;
        return response({}, status: 401, code: '401');
      }
      return null;
    };
    await StandaloneApiService.fetchReportDetail('SYN1');
    expect(logins, 2);
    expect(portalCalls, 0);
    expect(await StandaloneAuthService.getStoredToken(), 'portal-secret');
  });

  test(
    'login-required error code re-logs in once instead of using the portal',
    () async {
      // 공식 3.2.9 D37/D38: 무토큰·만료 토큰 요청은 200 + errorCode 로 거절된다.
      await StandaloneApiService.fetchReportDetail('SYN1'); // 앱용 세션을 먼저 만든다
      for (final errorCode in [
        'IDOR_APP_UPDATE_REQUIRED',
        'IDOR_LOGIN_REQUIRED',
      ]) {
        var rejected = false;
        handler = (request) async {
          if (request.url.path.endsWith('mySingoDetail') && !rejected) {
            rejected = true;
            return response({'resCd': '-1', 'errorCode': errorCode});
          }
          return null;
        };
        final before = logins;
        final result = await StandaloneApiService.fetchReportDetail('SYN1');
        expect(result.envelope['source_api'], 'safepeople-app-v1');
        expect(logins, before + 1, reason: errorCode);
        expect(portalCalls, 0, reason: errorCode);
      }
    },
  );

  test(
    'repeated login-required error stops instead of using the portal',
    () async {
      handler = (request) async => request.url.path.endsWith('mySingoDetail')
          ? response({'resCd': '-1', 'errorCode': 'IDOR_LOGIN_REQUIRED'})
          : null;
      await expectLater(
        StandaloneApiService.fetchReportDetail('SYN1'),
        throwsA(isA<OfficialSessionRejectedException>()),
      );
      expect(portalCalls, 0);
    },
  );

  test('numeric zero active supplement also stays on the app API', () async {
    loadCase('decimal zero ongoing incomplete supplement stays on the app API');
    final result = await StandaloneApiService.fetchReportDetail('SYN1');
    expect(result.envelope['source_api'], 'safepeople-app-v1');
    expect(portalCalls, 0);
  });

  test(
    'withdrawn incomplete round ignores the display status grouping',
    () async {
      loadCase('withdrawn incomplete supplement ignores display cNowStat');
      final result = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(result.envelope['source_api'], 'safepeople-app-v1');
      expect(result.result['C_NOW'], '20');
      expect(portalCalls, 0);
      expect(paths.last, '/api/singo/selectMySafeReportSplmnt');
    },
  );

  test(
    'disagreeing completion flags fall back after the supplement read',
    () async {
      loadCase('mismatched supplement completion flag requires portal');
      final result = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(result.result['portal'], true);
      expect(portalCalls, 1);
      expect(paths.last, '/api/singo/selectMySafeReportSplmnt');
    },
  );

  test(
    'one unavailable record does not turn off subsequent native reads',
    () async {
      var first = true;
      handler = (request) async {
        if (request.url.path.endsWith('mySingoDetail') && first) {
          first = false;
          return response({'resCd': '1'});
        }
        return null;
      };
      expect(
        (await StandaloneApiService.fetchReportDetail('SYN1')).result['portal'],
        true,
      );
      expect(
        (await StandaloneApiService.fetchReportDetail(
          'SYN1',
        )).envelope['source_api'],
        'safepeople-app-v1',
      );
      expect(portalCalls, 1);
    },
  );

  test(
    'a transient app network error is retried instead of using the portal',
    () async {
      var failed = 0;
      handler = (request) async {
        if (request.url.path.endsWith('mySingoDetail') && failed < 2) {
          failed++;
          throw http.ClientException('connection reset');
        }
        return null;
      };
      final result = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(result.envelope['source_api'], 'safepeople-app-v1');
      expect(portalCalls, 0);
      expect(failed, 2);
    },
  );

  test(
    'an app call that keeps failing stops the sync as a temporary error and never reads the portal',
    () async {
      var down = true;
      handler = (request) async {
        if (down && request.url.path.endsWith('mySingoDetail')) {
          throw http.ClientException('connection reset');
        }
        return null;
      };
      await expectLater(
        StandaloneApiService.fetchReportDetail('SYN1'),
        throwsA(isA<OfficialNetworkException>()),
      );
      expect(portalCalls, 0, reason: '앱용 호출 실패는 포털로 돌리지 않는다');
      // 재시도 대기 1·3·10초 뒤 포기.
      expect(sleeps.where((d) => d >= const Duration(seconds: 1)).take(3), [
        const Duration(seconds: 1),
        const Duration(seconds: 3),
        const Duration(seconds: 10),
      ]);
      // 복구되면 다음 신고는 곧바로 앱용으로 받는다(차단 없음).
      down = false;
      expect(
        (await StandaloneApiService.fetchReportDetail(
          'SYN1',
        )).envelope['source_api'],
        'safepeople-app-v1',
      );
      expect(portalCalls, 0);
    },
  );

  test(
    'legacy record without raw JSON stays on native when answer is unchanged',
    () async {
      loadCase('legacy DB official');
      final result = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(result.envelope['source_api'], 'safepeople-app-v1');
      expect(
        (result.result['answers'] as List).single['C_MANAGE_ORG'],
        '0012345',
      );
      expect(portalCalls, 0);
    },
  );

  test(
    'completed supplement is read and converted at the real detail entry point',
    () async {
      loadCase('completed supplement');
      final result = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(result.result['SPLMNT_VHRNO'], 'SYNTHETIC-UPDATED');
      expect(paths.last, '/api/singo/selectMySafeReportSplmnt');
      expect(portalCalls, 0);
    },
  );

  for (final status in [401, 403, 429, 503]) {
    test(
      'actual native HTTP $status survives exception translation and wait notices',
      () async {
        final notices = <String>[];
        StandaloneApiService.rateLimitNotice = notices.add;
        addTearDown(() => StandaloneApiService.rateLimitNotice = null);
        handler = (request) async => request.url.path.endsWith('mySingoDetail')
            ? response({}, status: status, code: '$status')
            : null;
        await expectLater(
          StandaloneApiService.fetchReportDetail('SYN1'),
          throwsA(
            predicate<Object>(
              (e) =>
                  e is AuthTemporarilyUnavailableException &&
                  e.toString().endsWith('($status)'),
            ),
          ),
        );
        if (status == 429) {
          expect(notices, isNotEmpty);
          expect(notices.every((n) => n.endsWith('(429)')), isTrue);
        }
        expect(portalCalls, 0);
      },
    );
  }

  test('native login 401 is not bypassed with a portal read', () async {
    handler = (request) async => response({}, status: 401, code: '401');
    await expectLater(
      StandaloneApiService.fetchReportDetail('SYN1'),
      throwsA(isA<OfficialSessionRejectedException>()),
    );
    expect(paths, ['/api/usr/login']);
    expect(portalCalls, 0);
  });

  test(
    'missing native login endpoint is a temporary error, not a portal read',
    () async {
      handler = (request) async => request.url.path == '/api/usr/login'
          ? response({}, status: 404, code: '404')
          : null;
      await expectLater(
        StandaloneApiService.fetchReportDetail('SYN1'),
        throwsA(isA<OfficialNetworkException>()),
      );
      expect(portalCalls, 0);
    },
  );

  test('403 is not bypassed using portal and does not refresh', () async {
    handler = (request) async => request.url.path.endsWith('mySingoDetail')
        ? response({}, status: 403, code: '403')
        : null;
    await expectLater(
      StandaloneApiService.fetchReportDetail('SYN1'),
      throwsA(isA<OfficialSessionRejectedException>()),
    );
    expect(logins, 1);
    expect(portalCalls, 0);
  });

  test('429 honors Retry-After and does not switch APIs', () async {
    handler = (request) async => request.url.path.endsWith('mySingoDetail')
        ? response(
            {},
            status: 429,
            code: '429',
            headers: {'retry-after': '900'},
          )
        : null;
    await expectLater(
      StandaloneApiService.fetchReportDetail('SYN1'),
      throwsA(isA<OfficialRateLimitedException>()),
    );
    expect(portalCalls, 0);
    expect(sleeps.where((d) => d == const Duration(seconds: 900)).length, 6);
  });

  test(
    'a report the app API cannot find (404) falls back to the portal alone',
    () async {
      handler = (request) async => request.url.path.endsWith('mySingoDetail')
          ? response({}, status: 404, code: '404')
          : null;
      final result = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(result.result['portal'], true);
      expect(
        StandaloneApiService.lastPortalReason,
        'native_report_unavailable',
      );
      expect(portalCalls, 1);
    },
  );

  test(
    'HTTP 200 ownership denial is not treated as a compatibility fallback',
    () async {
      handler = (request) async => request.url.path.endsWith('mySingoDetail')
          ? response({'resCd': '1', 'errorCode': 'IDOR_OWNER_MISMATCH'})
          : null;
      await expectLater(
        StandaloneApiService.fetchReportDetail('SYN1'),
        throwsA(isA<OfficialSessionRejectedException>()),
      );
      expect(portalCalls, 0);
    },
  );

  test(
    'a request stuck before headers is retried, not sent to the portal',
    () async {
      SafepeopleApiService.sendTimeout = const Duration(milliseconds: 50);
      var detailCalls = 0;
      handler = (request) async {
        if (request.url.path.endsWith('mySingoDetail') && detailCalls++ == 0) {
          await Completer<void>().future; // 응답 헤더 전에 멈춘 연결
        }
        return null;
      };
      final fetched = await StandaloneApiService.fetchReportDetail('SYN1');
      expect(fetched.envelope['source_api'], 'safepeople-app-v1');
      expect(paths.where((p) => p.endsWith('mySingoDetail')).length, 2);
      expect(sleeps, contains(const Duration(seconds: 1)));
      expect(portalCalls, 0);
    },
  );

  test('stop during short retry ends without another request', () async {
    var stopped = false;
    StandaloneApiService.abortWait = () => stopped;
    handler = (request) async => request.url.path.endsWith('mySingoDetail')
        ? response({}, status: 429, code: '429')
        : null;
    SafepeopleApiService.sleepForTest = (delay) async {
      now = now.add(delay);
      if (delay >= const Duration(seconds: 10)) stopped = true;
    };
    await expectLater(
      StandaloneApiService.fetchReportDetail('SYN1'),
      throwsA(isA<OfficialRateLimitedException>()),
    );
    expect(paths.where((p) => p.endsWith('mySingoDetail')).length, 1);
    expect(portalCalls, 0);
  });

  test(
    'logout while native login is in flight cannot recreate its token',
    () async {
      final started = Completer<void>(), release = Completer<void>();
      handler = (request) async {
        if (request.url.path == '/api/usr/login') {
          started.complete();
          await release.future;
          return response({
            'resCd': '0',
            'accessToken': 'late-native-secret',
            'loginList': [
              {'cId': 'tester', 'cPhone2': '01012345678'},
            ],
          });
        }
        return null;
      };
      final pending = StandaloneApiService.fetchReportDetail('SYN1');
      final checked = expectLater(
        pending,
        throwsA(isA<AuthTemporarilyUnavailableException>()),
      );
      await started.future;
      await StandaloneAuthService.clearToken();
      release.complete();
      await checked;
      expect(
        await secure.read(key: StandaloneAuthService.nativeSessionStorageKey),
        isNull,
      );
      expect(portalCalls, 0);
    },
  );

  test('cookie rotation preserves the collected member phone', () async {
    await StandaloneApiService.fetchReportDetail('SYN1');
    final scope = (await StandaloneAuthService.nativeCredentials())!;
    final before = (await StandaloneAuthService.readNativeSession(scope))!;
    expect(before.memberPhone, '01012345678');
    await StandaloneAuthService.updateNativeCookies(
      scope,
      before,
      'WMONID=rotated; Path=/',
    );
    final after = (await StandaloneAuthService.readNativeSession(scope))!;
    expect(after.memberPhone, before.memberPhone);
    expect(after.cookies['WMONID'], 'rotated');
  });

  test(
    'Android: corrupt stored native session is replaced by a new login as before',
    () async {
      await secure.write(
        key: StandaloneAuthService.nativeSessionStorageKey,
        value: '{broken',
      );
      await StandaloneApiService.fetchReportDetail('SYN1');
      expect(paths.first, endsWith('/login'));
    },
  );

  test(
    'Android: credential read failure keeps the earlier no-credentials path',
    () async {
      StandaloneAuthService.passwordReaderOverride = () async =>
          throw StateError('fixture read failure');
      try {
        await StandaloneApiService.fetchReportDetail('SYN1');
        expect(paths, isEmpty);
        expect(portalCalls, greaterThan(0));
      } finally {
        StandaloneAuthService.passwordReaderOverride = null;
      }
    },
  );

  test('late cookie cannot replace a refreshed native token', () async {
    final scope = (await StandaloneAuthService.nativeCredentials())!;
    final old = OfficialSession(
      token: 'old',
      username: 'tester',
      epoch: '',
      cookies: const {'JSESSIONID': 'old-cookie'},
    );
    final current = OfficialSession(
      token: 'new',
      username: 'tester',
      epoch: '',
      cookies: const {'JSESSIONID': 'new-cookie'},
    );
    await StandaloneAuthService.saveNativeSession(scope, old);
    await StandaloneAuthService.saveNativeSession(scope, current);
    await StandaloneAuthService.updateNativeCookies(
      scope,
      old,
      'JSESSIONID=late-cookie',
    );
    expect(
      (await StandaloneAuthService.readNativeSession(scope))?.token,
      'new',
    );
    expect(
      (await StandaloneAuthService.readNativeSession(
        scope,
      ))?.cookies['JSESSIONID'],
      'new-cookie',
    );
  });

  test(
    'native attachments use native cookies and never portal credentials',
    () async {
      await StandaloneApiService.fetchReportDetail('SYN1');
      handler = (request) async {
        if (request.method == 'GET') {
          expect(request.headers['Cookie'], contains('native-cookie-secret'));
          expect(
            request.headers['Cookie'],
            isNot(contains('portal-cookie-secret')),
          );
          expect(request.headers.containsKey('Authorization'), false);
          return http.Response('synthetic image bytes', 200);
        }
        return null;
      };
      final response = await StandaloneApiService.fetchOfficialAttachment(
        Uri.parse('https://m.safetyreport.go.kr/fileDown/singo/synthetic.jpg'),
      );
      expect(response.statusCode, 200);
      expect(portalCalls, 0);
      await expectLater(
        SafepeopleApiService.fetchAttachment(
          Uri.parse('https://other.invalid/fileDown/x'),
        ),
        throwsArgumentError,
      );
    },
  );
  Uri video(int i) =>
      Uri.https('m.safetyreport.go.kr', '/fileDown/synthetic/$i.mp4');
  String videoToken(int i) =>
      base64Url.encode(utf8.encode('synthetic-video-$i'));
  void addVideos() {
    input['detail']['singoList']['cFilesArr'] = ['1.mp4', '0.mp4'];
    input['detail']['singoList']['urlRfilesArr'] = [
      video(0).path,
      video(1).path,
    ];
    input['detail']['singoList']['tokens'] =
        '${videoToken(0)}|${videoToken(1)}';
  }

  Map requestBody(http.Request r) => (jsonDecode(r.body) as Map)['body'] as Map;

  test(
    'approved phone change is limited to member detail; Android envelope unchanged',
    () async {
      await StandaloneApiService.fetchReportDetail('SYN1');
      for (var i = 0; i < requests.length; i++) {
        final r = requests[i];
        final packet = jsonDecode(r.body) as Map;
        final body = packet['body'] as Map;
        expect(r.method, 'POST');
        expect(r.followRedirects, isFalse);
        expect(r.headers, {
          'User-Agent': 'TECH_REAL',
          'content_type': 'application/json; charset=utf-8',
          'Accept': 'application/json',
          'Accept-Encoding': 'gzip',
          'Content-Type': 'text/plain; charset=utf-8',
          if (i > 0) 'Cookie': 'JSESSIONID=native-cookie-secret',
        });
        expect(packet['head'], {
          'app_version': '3.3.0',
          'app_name': '안전신문고',
          'appid': 'kr.go.safepeople',
          'screen_id': '$i',
          'system_version': '30',
          'system_name': 'Android',
          'device_id': 'UNKNOWN',
          'device_md': 'Redmi K20 Pro',
          'callback_request_data_flag': 'n',
          'action': 'defensiveCode',
          'service_id': 'smartOffice',
        });
        if (r.url.path.endsWith('mySingoDetail')) {
          expect(body['cPhoneNumber'], '01012345678');
        } else if (r.url.path.contains('/singo/')) {
          expect(body['cPhoneNumber'], '');
        } else {
          expect(body.containsKey('cPhoneNumber'), isFalse);
        }
      }
      expect(
        StandaloneApiService.officialRequestInterval,
        const Duration(seconds: 3),
      );
    },
  );

  test('legacy phone is collected once only at member-detail entry', () async {
    final scope = (await StandaloneAuthService.nativeCredentials())!;
    await StandaloneAuthService.saveNativeSession(
      scope,
      OfficialSession(
        token: 'native-secret-0',
        username: 'tester',
        epoch: '',
        allCookies: true,
        expiresAt: now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
        cookies: const {},
      ),
    );
    addVideos();
    final videoSession = SafepeopleVideoSession('SYN1');
    addTearDown(videoSession.dispose);
    await videoSession.resolve(video(0));
    expect(logins, 0);
    expect(requestBody(requests.single)['cPhoneNumber'], '');
    await StandaloneApiService.fetchReportDetail('SYN1');
    await StandaloneApiService.fetchReportDetail('SYN1');
    expect(logins, 1);
    expect(
      requests
          .where((r) => r.url.path.endsWith('mySingoDetail'))
          .skip(1)
          .map((r) => requestBody(r)['cPhoneNumber']),
      everyElement('01012345678'),
    );
  });

  // 번호를 확인하지 못하는 계정(로그인 응답에 회원 목록이 없는 원래 모양)에서도
  // Android는 이전과 같은 요청을 내고, 상세를 열 때마다 로그인이 반복되지 않는다.
  Future<http.Response?> Function(http.Request) originalShapeLogin() {
    return (r) async {
      if (r.url.path == '/api/usr/login') {
        logins++;
        return response(
          {'resCd': '0', 'accessToken': 'native-secret-$logins'},
          headers: {'set-cookie': 'JSESSIONID=native-cookie-secret; Path=/'},
        );
      }
      return null;
    };
  }

  test(
    'original login response shape: Android sends the earlier empty phone, one login',
    () async {
      handler = originalShapeLogin();
      await StandaloneApiService.fetchReportDetail('SYN1');
      await StandaloneApiService.fetchReportDetail('SYN1');
      expect(logins, 1);
      final details = requests.where((r) => r.url.path.endsWith('mySingoDetail'));
      expect(details, isNotEmpty);
      expect(details.map((r) => requestBody(r)['cPhoneNumber']), everyElement(''));
      expect(
        requests.where((r) => r.url.path.endsWith('selectVhclSafeReport')),
        isNotEmpty,
      );
    },
  );

  test(
    'legacy Android session: one extra login at the first member detail, never repeated',
    () async {
      final scope = (await StandaloneAuthService.nativeCredentials())!;
      Future<void> saveLegacy() => StandaloneAuthService.saveNativeSession(
        scope,
        OfficialSession(
          token: 'native-secret-0',
          username: 'tester',
          epoch: '',
          allCookies: true,
          expiresAt: now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
          cookies: const {},
        ),
      );
      // 1) 번호가 확인되는 계정: 첫 상세에서 로그인 1회, 이후 0회.
      await saveLegacy();
      await StandaloneApiService.fetchReportDetail('SYN1');
      await StandaloneApiService.fetchReportDetail('SYN1');
      await StandaloneApiService.fetchReportDetail('SYN1');
      expect(logins, 1);
      // 2) 번호를 확인하지 못하는 계정: 마찬가지로 1회, 상세를 열 때마다 반복되지 않는다.
      logins = 0;
      handler = originalShapeLogin();
      await saveLegacy();
      await StandaloneApiService.fetchReportDetail('SYN1');
      await StandaloneApiService.fetchReportDetail('SYN1');
      await StandaloneApiService.fetchReportDetail('SYN1');
      expect(logins, 1);
    },
  );

  test(
    'supplement and vehicle keep explicit empty phone with collected member',
    () async {
      loadCase('completed supplement');
      await StandaloneApiService.fetchReportDetail('SYN1');
      for (final suffix in [
        'selectVhclSafeReport',
        'selectMySafeReportSplmnt',
      ]) {
        expect(
          requestBody(
            requests.singleWhere((r) => r.url.path.endsWith(suffix)),
          )['cPhoneNumber'],
          '',
        );
      }
    },
  );

  test(
    'account B cannot accept account A login phone or send followup',
    () async {
      handler = (r) async {
        if (r.url.path.endsWith('/login')) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(
            AppPrefsKeys.standaloneUsername,
            'other-member',
          );
          StandaloneAuthService.invalidateOperations();
          return response({
            'resCd': '0',
            'accessToken': 'late-token',
            'loginList': [
              {'cId': 'tester', 'cPhone2': '01011111111'},
            ],
          });
        }
        return null;
      };
      await expectLater(
        StandaloneApiService.fetchReportDetail('SYN1'),
        throwsA(isA<AuthTemporarilyUnavailableException>()),
      );
      expect(paths, ['/api/usr/login']);
      expect(
        await secure.read(key: StandaloneAuthService.nativeSessionStorageKey),
        isNull,
      );
    },
  );

  test(
    'confirmed absent phone stays empty without repeated login or fallback',
    () async {
      handler = (r) async {
        if (r.url.path.endsWith('/login')) {
          logins++;
          return response({
            'resCd': '0',
            'accessToken': 'native-secret-$logins',
            'loginList': [
              {'cId': 'tester', 'cPhone': '01099999999'},
            ],
          });
        }
        return null;
      };
      await StandaloneApiService.fetchReportDetail('SYN1');
      await StandaloneApiService.fetchReportDetail('SYN1');
      expect(logins, 1);
      final scope = (await StandaloneAuthService.nativeCredentials())!;
      expect(
        (await StandaloneAuthService.readNativeSession(scope))!.memberPhone,
        '',
      );
      for (final r in requests.where((r) => r.url.path.contains('/singo/'))) {
        expect(requestBody(r)['cPhoneNumber'], '');
      }
      expect(portalCalls, 0);
    },
  );

  test(
    '401 rebuilds phone and token from refreshed member, video stays empty',
    () async {
      var rejected = false;
      handler = (r) async {
        if (r.url.path.endsWith('/login')) {
          logins++;
          return response({
            'resCd': '0',
            'accessToken': 'native-secret-$logins',
            'loginList': [
              {
                'cId': 'tester',
                'cPhone2': logins == 1 ? '01011111111' : '01022222222',
              },
            ],
          });
        }
        if (r.url.path.endsWith('mySingoDetail') && !rejected) {
          rejected = true;
          return response({}, status: 401, code: '401');
        }
        return null;
      };
      await StandaloneApiService.fetchReportDetail('SYN1');
      final details = requests
          .where((r) => r.url.path.endsWith('mySingoDetail'))
          .toList();
      expect(requestBody(details[0])['cPhoneNumber'], '01011111111');
      expect(requestBody(details[1])['cPhoneNumber'], '01022222222');
      expect(requestBody(details[1])['accessToken'], 'native-secret-2');
      addVideos();
      final videoSession = SafepeopleVideoSession('SYN1');
      addTearDown(videoSession.dispose);
      await videoSession.resolve(video(0));
      expect(requestBody(requests.last)['cPhoneNumber'], '');
    },
  );

  test(
    'video session shares one detail read concurrently and sequentially, without extra APIs',
    () async {
      addVideos();
      final session = SafepeopleVideoSession('SYN1');
      addTearDown(session.dispose);
      final results = await Future.wait([
        session.resolve(video(0)),
        session.resolve(video(1)),
      ]);
      expect(results[0].queryParameters['token'], videoToken(0));
      expect(results[1].queryParameters['token'], videoToken(1));
      expect(await session.resolve(video(0)), results[0]);
      expect(paths.where((p) => p.endsWith('mySingoDetail')), hasLength(1));
      expect(paths, ['/api/usr/login', '/api/singo/mySingoDetail']);
      expect(portalCalls, 0);
      final headers = await SafepeopleApiService.officialFileHeaders(
        results[0],
      );
      expect(headers, await SafepeopleApiService.officialFileHeaders(video(0)));
      expect(headers?['User-Agent'], 'TECH_REAL');
      // Session storage retains only the member session, never attachment tokens.
      final stored = jsonEncode(await secure.readAll());
      for (var i = 0; i < 2; i++) {
        expect(stored.contains(videoToken(i)), isFalse);
      }
    },
  );

  for (final status in [403, 429, 500]) {
    test(
      'video detail $status is shared failure; explicit retry fetches fresh tokens',
      () async {
        addVideos();
        final session = SafepeopleVideoSession('SYN1');
        addTearDown(session.dispose);
        var blocked = true;
        handler = (request) async {
          if (blocked && request.url.path.endsWith('mySingoDetail')) {
            return response(
              {},
              status: status,
              code: '$status',
              headers: {'retry-after': '12'},
            );
          }
          return null;
        };
        await expectLater(session.resolve(video(0)), throwsA(isA<Exception>()));
        await expectLater(session.resolve(video(1)), throwsA(isA<Exception>()));
        expect(paths.where((p) => p.endsWith('mySingoDetail')), hasLength(1));
        expect(portalCalls, 0);
        blocked = false;
        expect(
          (await session.resolve(
            video(0),
            refresh: true,
          )).queryParameters['token'],
          videoToken(0),
        );
        expect(paths.where((p) => p.endsWith('mySingoDetail')), hasLength(2));
        if (status == 429) {
          expect(sleeps, contains(const Duration(seconds: 12)));
        }
      },
    );
  }

  test(
    'playback failure retry replaces successful cached token and dispose drops it',
    () async {
      addVideos();
      final session = SafepeopleVideoSession('SYN1');
      await session.resolve(video(0));
      input['detail']['singoList']['tokens'] =
          '${videoToken(2)}|${videoToken(3)}';
      expect(
        (await session.resolve(
          video(0),
          refresh: true,
        )).queryParameters['token'],
        videoToken(2),
      );
      expect(paths.where((p) => p.endsWith('mySingoDetail')), hasLength(2));
      session.dispose();
      await expectLater(
        session.resolve(video(0)),
        throwsA(isA<NativeUnavailable>()),
      );
      final reopened = SafepeopleVideoSession('SYN1');
      addTearDown(reopened.dispose);
      await reopened.resolve(video(0));
      expect(paths.where((p) => p.endsWith('mySingoDetail')), hasLength(3));
    },
  );

  test(
    'video cached tokens cannot cross account generation, mode or closed sheet',
    () async {
      addVideos();
      final session = SafepeopleVideoSession('SYN1');
      addTearDown(session.dispose);
      await session.resolve(video(0));
      StandaloneAuthService.invalidateOperations();
      await expectLater(session.resolve(video(0)), throwsA(isA<Exception>()));
      expect(paths.where((p) => p.endsWith('mySingoDetail')), hasLength(1));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.appMode, 'server');
      final client = SafepeopleVideoSession('SYN1');
      addTearDown(client.dispose);
      await expectLater(
        client.resolve(video(0)),
        throwsA(isA<TokenExpiredException>()),
      );
      expect(paths.where((p) => p.endsWith('mySingoDetail')), hasLength(1));
    },
  );

  test('pictures, portal and PC videos bypass the video token API', () async {
    final session = SafepeopleVideoSession('SYN1');
    addTearDown(session.dispose);
    for (final uri in [
      Uri.https('m.safetyreport.go.kr', '/fileDown/synthetic/photo.jpg'),
      Uri.https('www.safetyreport.go.kr', '/fileDown/synthetic/video.mp4'),
      Uri.https('pc.invalid', '/media/video.mp4'),
    ]) {
      expect(await session.resolve(uri), uri);
    }
    expect(paths, isEmpty);
  });
}
