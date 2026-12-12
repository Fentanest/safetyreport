import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/models/sunwi.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/photo_capture_time.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/standalone_parser.dart';
import 'package:safetyreport/services/sunwi_service.dart';

// 공식 앱용 요청 식별정보·포털 요청·파서·선위 통계·사진 촬영 시각의 외부 동작을 값으로 고정한다.
// 모든 응답은 합성 값이며 실제 안전신문고 서버에 요청하지 않는다.

const _portalUserAgent =
    'Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';

final _rsaKey = {
  'RSAModulus': List.filled(128, 'c7').join(),
  'RSAExponent': '10001',
};

class _Headers implements HttpHeaders {
  final values = <String, String>{};
  @override
  ContentType? contentType;
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name.toLowerCase()] = '$value';
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _Response extends StreamView<List<int>> implements HttpClientResponse {
  _Response(this.statusCode, String body, this.cookies)
    : super(Stream.value(utf8.encode(body)));
  @override
  final int statusCode;
  @override
  final List<Cookie> cookies;
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _Request implements HttpClientRequest {
  _Request(this.uri, this.reply);
  @override
  final Uri uri;
  final _Response Function(_Request) reply;
  @override
  final _Headers headers = _Headers();
  @override
  final List<Cookie> cookies = [];
  final body = StringBuffer();
  @override
  void write(Object? value) => body.write(value);
  @override
  Future<HttpClientResponse> close() async => reply(this);
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _Client implements HttpClient {
  _Client(this.reply);
  final _Response Function(_Request) reply;
  @override
  Future<HttpClientRequest> getUrl(Uri uri) async => _Request(uri, reply);
  @override
  Future<HttpClientRequest> postUrl(Uri uri) async => _Request(uri, reply);
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _TempPaths extends PathProviderPlatform {
  _TempPaths(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

Map<String, dynamic> _listData({
  String title = '(교통위반) 신호위반 신고',
  String date = '2026-03-01 10:00:00',
}) => {
  'C_NO': 'SYN-TRAFFIC',
  'STTEMNT_NO': 'SPP-2026-0000001',
  'C_A_TITLE': title,
  'C_DATE': date,
  'STSFDG_SCORE': '0',
};

Map<String, dynamic> _detail(String contents) => {
  'C_NO': 'SYN-TRAFFIC',
  'C_A_CONTENTS': contents,
  'RN_ADRES': '서울 강서구 공항대로 1',
  'C_A_ADD2': '',
  'C_A_W': '37.5509',
  'C_A_E': '126.8495',
  'C_NOW': 11,
  'STTEMNT_NO': 'SPP-2026-0000001',
  'C_A_TITLE': '(교통위반) 신호위반 신고',
  'C_DATE': '2026-03-01 10:00:00',
  'STSFDG_SCORE': '4',
  'STTEMNT_IMAGE_URL': '/upload/MAPIMG_traffic.png',
  'ARR_C_FILES': [
    {
      'FILE_URL': 'https://m.safetyreport.go.kr/fileDown/singo/p1.jpg',
      'FILE_TY': '1',
      'ORGINL_FILE_NM': 'p1.jpg',
    },
    {
      'FILE_URL': 'https://m.safetyreport.go.kr/fileDown/singo/v1.mp4',
      'FILE_TY': '2',
      'ORGINL_FILE_NM': 'v1.mp4',
    },
  ],
  'answers': [
    {
      'C_MANAGER_TYPE_NM': '수용',
      'C_MANAGE_ORG_NAME': '서울강서경찰서',
      'C_MANAGE_ORG': '0132000',
      'C_MANAGE_MAN': '홍길동',
      'C_DATE': '2026-03-05 10:20:00',
      'C_MANAGE_CONTENTS': '범칙금 40,000원, 벌점 15점 부과',
    },
  ],
};

/// 상세 응답에서 파서 결과로 옮겨지는 필드만 값으로 비교한다.
Map<String, Object?> _fields(Report r) => {
  'id': r.id,
  'reportNumber': r.reportNumber,
  'name': r.name,
  'date': r.date,
  'responseDate': r.responseDate,
  'agency': r.agency,
  'agencyCode': r.agencyCode,
  'manager': r.manager,
  'status': r.status,
  'result': r.result,
  'fineInfo': r.fineInfo,
  'penaltyPoints': r.penaltyPoints,
  'carNumber': r.carNumber,
  'law': r.law,
  'location': r.location,
  'latitude': r.latitude,
  'longitude': r.longitude,
  'occurrenceDate': r.occurrenceDate,
  'occurrenceTime': r.occurrenceTime,
  'reportContent': r.reportContent,
  'processContent': r.processContent,
  'attachedPhotos': r.attachedPhotos,
  'attachedFiles': r.attachedFiles,
  'supplementPhotos': r.supplementPhotos,
  'supplementFiles': r.supplementFiles,
  'mapImage': r.mapImage,
  'pollStatus': r.pollStatus,
  'processingFinish': r.processingFinish,
  'rating': r.rating,
  'supplementCount': r.supplementCount,
  'supplementOpen': r.supplementOpen,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('공식 앱용 요청', () {
    final contract =
        jsonDecode(
              File(
                'contracts/safepeople-read-vectors.json',
              ).readAsStringSync(),
            )
            as Map;
    late DateTime now;
    final requests = <http.Request>[];

    setUp(() {
      StandaloneAuthService.invalidateOperations();
      SafepeopleApiService.resetForTest();
      StandaloneApiService.resetPacingForTest();
      now = DateTime.utc(2026, 10, 24);
      requests.clear();
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.standaloneUsername: 'tester',
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.secureStorageV10Migrated: true,
      });
      FlutterSecureStorage.setMockInitialValues({
        AppPrefsKeys.standalonePassword: 'password-secret',
      });
      SafepeopleClientIdentity.setDeviceForTest('30', 'Redmi K20 Pro');
      SafepeopleApiService.enabledForTest = true;
      SafepeopleApiService.nowForTest = () => now;
      SafepeopleApiService.sleepForTest = (delay) async {
        now = now.add(delay);
      };
      SafepeopleApiService.httpClientFactoryForTest = () => MockClient((
        request,
      ) async {
        requests.add(request);
        http.Response response(
          Map<String, dynamic> body, {
          int status = 200,
          Map<String, String>? headers,
        }) => http.Response(
          jsonEncode({
            'head': {'result_code': '200'},
            'body': body,
          }),
          status,
          headers: {
            'content-type': 'application/json; charset=UTF-8',
            ...?headers,
          },
        );
        switch (request.url.path) {
          case '/api/usr/login':
            return response(
              {
                'resCd': '0',
                'accessToken': 'native-access-1',
                'loginList': [
                  {'cId': 'tester', 'cPhone2': '01012345678'},
                ],
              },
              headers: {'set-cookie': 'JSESSIONID=native-cookie-1; Path=/'},
            );
          case '/api/singo/mySingoDetail':
            return response(contract['base']['detail'] as Map<String, dynamic>);
          case '/api/singo/selectVhclSafeReport':
            return response({
              'resCd': '0',
              'vhclData': contract['base']['vehicle'],
            });
        }
        fail('지원하지 않는 앱용 경로: ${request.url.path}');
      });
    });

    tearDown(() {
      SafepeopleApiService.httpClientFactoryForTest = null;
      SafepeopleApiService.sleepForTest = null;
      SafepeopleApiService.nowForTest = null;
      SafepeopleClientIdentity.setDeviceForTest('', '');
    });

    test('상세 조회 요청은 공식 앱의 헤더·JSON head·본문 표식을 값 그대로 쓴다', () async {
      final envelope = await SafepeopleApiService.fetchDetail(
        'SYN1',
        previous: () async => null,
      );
      expect(requests.map((r) => r.url.path), [
        '/api/usr/login',
        '/api/singo/mySingoDetail',
        '/api/singo/selectVhclSafeReport',
      ]);
      for (final r in requests) {
        expect(r.url.toString(), startsWith('https://m.safetyreport.go.kr/'));
        expect(r.method, 'POST');
        expect(r.followRedirects, isFalse);
        expect(r.headers['User-Agent'], 'TECH_REAL');
        expect(r.headers['content_type'], 'application/json; charset=utf-8');
        expect(r.headers['Content-Type'], 'text/plain; charset=utf-8');
        expect(r.headers['Accept'], 'application/json');
        expect(r.headers['Accept-Encoding'], 'gzip');
        expect(r.headers.containsKey('Referer'), isFalse);
        expect(r.headers.containsKey('Authorization'), isFalse);
      }

      final login = requests[0];
      expect(login.headers.containsKey('Cookie'), isFalse);
      final loginEnvelope = jsonDecode(login.body) as Map<String, dynamic>;
      expect(loginEnvelope['body'], {
        'cId': 'tester',
        'cPass': 'password-secret',
        'langType': 'K',
      });

      final detail = requests[1];
      expect(detail.headers['Cookie'], 'JSESSIONID=native-cookie-1');
      final detailEnvelope = jsonDecode(detail.body) as Map<String, dynamic>;
      expect(detailEnvelope['body'], {
        'cNo': 'SYN1',
        'sttemntNo': '',
        'cPhoneNumber': '01012345678',
        'langType': 'K',
        'jwtClientVersion': 'jwt-attach-d8a-v3',
        'capabilityClientVersion': 'nis-auth-capability-t2-v1',
        'accessToken': 'native-access-1',
      });

      final vehicle = requests[2];
      expect(vehicle.headers['Cookie'], 'JSESSIONID=native-cookie-1');
      expect((jsonDecode(vehicle.body) as Map)['body'], {
        'cNo': 'SYN1',
        'cPhoneNumber': '',
        'langType': 'K',
        'jwtClientVersion': 'jwt-attach-d8a-v3',
        'capabilityClientVersion': 'nis-auth-capability-t2-v1',
        'accessToken': 'native-access-1',
      });

      for (final (index, r) in requests.indexed) {
        final head =
            (jsonDecode(r.body) as Map)['head'] as Map<String, dynamic>;
        expect(head, {
          'app_version': '3.3.0',
          'app_name': '안전신문고',
          'appid': 'kr.go.safepeople',
          'screen_id': '$index',
          'system_version': '30',
          'system_name': 'Android',
          'device_id': 'UNKNOWN',
          'device_md': 'Redmi K20 Pro',
          'callback_request_data_flag': 'n',
          'action': 'defensiveCode',
          'service_id': 'smartOffice',
        });
      }

      expect(envelope!['source_api'], 'safepeople-app-v1');
      expect((envelope['compatibility'] as Map)['date_precision'], 'minute');
      expect((envelope['result'] as Map)['C_NO'], 'SYN1');
    });
  });

  group('포털 요청', () {
    late DateTime now;
    final authRequests = <_Request>[];

    setUp(() {
      StandaloneAuthService.invalidateOperations();
      StandaloneAuthService.transientRetryDelay = Duration.zero;
      StandaloneApiService.resetPacingForTest();
      now = DateTime.utc(2026, 10, 24);
      authRequests.clear();
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.standaloneUsername: 'tester',
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.secureStorageV10Migrated: true,
      });
      FlutterSecureStorage.setMockInitialValues({});
      StandaloneApiService.nowForTest = () => now;
      StandaloneApiService.sleepForTest = (delay) async {
        now = now.add(delay);
      };
      StandaloneAuthService.httpClientFactoryForTest = () => _Client((req) {
        authRequests.add(req);
        if (req.uri.path.endsWith('getPublicKey')) {
          return _Response(200, jsonEncode(_rsaKey), [
            Cookie('JSESSIONID', 'rsa-session')..maxAge = 600,
          ]);
        }
        return _Response(200, '{}', [
          Cookie('JSESSIONID', 'login-session')..maxAge = 600,
          Cookie('safepeople.accessToken', 'login-access')..maxAge = 600,
        ]);
      });
    });

    tearDown(() {
      StandaloneAuthService.httpClientFactoryForTest = null;
      StandaloneApiService.httpClientFactoryForTest = null;
      StandaloneApiService.sleepForTest = null;
      StandaloneApiService.nowForTest = null;
    });

    test('로그인 요청은 RSA 키 조회와 form 본문으로 나뉘고 공통 헤더를 싣는다', () async {
      expect(
        await StandaloneAuthService.login('tester', 'pw-secret'),
        'login-access',
      );
      expect(authRequests.map((r) => r.uri.path), [
        '/api/v1/common/rsa/getPublicKey',
        '/oauth/token',
      ]);
      for (final r in authRequests) {
        expect(r.uri.host, 'www.safetyreport.go.kr');
        expect(r.headers.values['user-agent'], _portalUserAgent);
        expect(
          r.headers.values['referer'],
          'https://www.safetyreport.go.kr/',
        );
        expect(r.headers.values['x-requested-with'], 'XMLHttpRequest');
        expect(
          r.headers.values['accept'],
          'application/json, text/plain, */*',
        );
        expect(
          r.headers.values['accept-language'],
          'ko-KR,ko;q=0.9,en-US;q=0.8,en;q=0.7',
        );
        expect(
          r.headers.values['origin'],
          'https://www.safetyreport.go.kr',
        );
      }
      final token = authRequests.last;
      expect(
        token.headers.contentType.toString(),
        'application/x-www-form-urlencoded; charset=utf-8',
      );
      expect(token.cookies.map((c) => '${c.name}=${c.value}'), [
        'JSESSIONID=rsa-session',
      ]);
      final form = Uri.splitQueryString(token.body.toString());
      expect(form.keys, unorderedEquals([
        'client_id',
        'grant_type',
        'loginType',
        'username',
        'password',
      ]));
      expect(form['client_id'], 'web');
      expect(form['grant_type'], 'password');
      expect(form['loginType'], '1');
      expect(form['username'], 'tester');
      expect(form['password'], isNot('pw-secret'));
      expect(
        form['password'],
        matches(RegExp(r'^[0-9a-f]{256}$')),
      );
    });

    test('목록 요청은 포털 세션 토큰·쿠키와 화면 조회 조건을 그대로 보낸다', () async {
      await StandaloneAuthService.login('tester', 'pw-secret');
      final sent = <http.Request>[];
      StandaloneApiService.httpClientFactoryForTest = () => MockClient((
        request,
      ) async {
        sent.add(request);
        return http.Response(
          '{"result":[],"totalCnt":0}',
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final today = DateTime.now();
      String two(int value) => value.toString().padLeft(2, '0');
      final toDate = '${today.year}-${two(today.month)}-${two(today.day)}';
      expect(
        await StandaloneApiService.fetchTotalCount(years: {today.year}),
        0,
      );
      final request = sent.single;
      expect(request.method, 'GET');
      expect(
        request.url.toString(),
        'https://www.safetyreport.go.kr/api/v1/portal/mypage/mysafereport'
        '?startRowNum=1&endRowNum=1&C_FRM_DATE=${today.year}-01-01'
        '&C_TO_DATE=$toDate&state&seachType=tit&C_RELATION2=1&searchKeyWord',
      );
      expect(request.headers['Authorization'], 'BEARER login-access');
      expect(
        request.headers['Cookie']?.split('; '),
        unorderedEquals([
          'JSESSIONID=login-session',
          'safepeople.accessToken=login-access',
        ]),
      );
      expect(request.headers['User-Agent'], _portalUserAgent);
      expect(request.headers['Referer'], 'https://www.safetyreport.go.kr/');
      expect(request.headers['X-Requested-With'], 'XMLHttpRequest');
      expect(
        request.headers['Accept'],
        'application/json, text/plain, */*',
      );
      expect(request.headers['Content-Type'], 'application/json');
    });

    test('목록 조회 기간은 최신 연도부터 1년 이하 구간으로 나뉜다', () {
      final windows = StandaloneApiService.listWindows(
        DateTime(2026, 12, 12),
      );
      expect(windows.length, 13);
      expect(windows.sublist(0, 2), [
        (from: '2026-01-01', to: '2026-12-12'),
        (from: '2025-01-01', to: '2025-12-31'),
      ]);
      expect(windows.last, (from: '2014-01-01', to: '2014-12-31'));
      expect(
        StandaloneApiService.listWindows(
          DateTime(2026, 12, 12),
          years: {2024},
        ),
        [(from: '2024-01-01', to: '2024-12-31')],
      );
    });
  });

  group('상세 응답 파서', () {
    test('교통위반·확정 범칙금 응답을 필드 값으로 옮긴다', () {
      final content = [
        '본 신고는 안전신문고 앱의 교통위반 메뉴로 접수된 신고입니다',
        '',
        '신호위반 차량을 신고합니다.',
        '',
        '* 차량번호 : 12가 3456',
        '발생일자 : 2026.02.28',
        '발생시각 : 08:10',
      ].join('\n');
      expect(
        _fields(parseJsonToReport(_listData(), _detail(content))),
        {
          'id': 'SYN-TRAFFIC',
          'reportNumber': 'SPP-2026-0000001',
          'name': '신호위반 신고',
          'date': '2026-03-01',
          'responseDate': '2026-03-05',
          'agency': '서울강서경찰서',
          'agencyCode': '0132000',
          'manager': '홍길동',
          'status': '수용',
          'result': '일부수용',
          'fineInfo': '범칙금: 40,000원',
          'penaltyPoints': '벌점: 15점',
          'carNumber': '12가3456',
          'law': '',
          'location': '서울 강서구 공항대로 1',
          'latitude': 37.5509,
          'longitude': 126.8495,
          'occurrenceDate': '2026-02-28',
          'occurrenceTime': '08:10',
          'reportContent':
              '본 신고는 안전신문고 앱의 교통위반 메뉴로 접수된 신고입니다\n\n신호위반 차량을 신고합니다.',
          'processContent': '범칙금 40,000원, 벌점 15점 부과',
          'attachedPhotos':
              'https://m.safetyreport.go.kr/fileDown/singo/p1.jpg',
          'attachedFiles':
              'https://m.safetyreport.go.kr/fileDown/singo/v1.mp4',
          'supplementPhotos': '',
          'supplementFiles': '',
          'mapImage':
              'https://www.safetyreport.go.kr/upload/MAPIMG_traffic.png',
          'pollStatus': '참여 완료',
          'processingFinish': 'Y',
          'rating': 4,
          'supplementCount': 0,
          'supplementOpen': false,
        },
      );
    });

    test('주정차 메뉴의 확정 과태료를 원문 그대로 옮긴다', () {
      final detail = _detail(
        '본 신고는 안전신문고 앱의 불법주정차신고 메뉴로 접수된 신고입니다\n\n'
        '소화전 앞 주차\n\n* 차량번호 : 34나5678\n'
        '발생일자 : 2026.02.27\n발생시각 : 21:05',
      );
      detail['C_NOW'] = 10;
      detail['answers'] = [
        {
          'C_MANAGER_TYPE_NM': '수용',
          'C_MANAGE_ORG_NAME': '부천시청 교통행정과',
          'C_MANAGE_ORG': '0138000',
          'C_MANAGE_MAN': '김담당',
          'C_DATE': '2026-03-04',
          'C_MANAGE_CONTENTS': '과태료 40,000원 부과',
        },
      ];
      final parsed = parseJsonToReport(_listData(), detail);
      expect(parsed.status, '수용');
      expect(parsed.result, '답변완료');
      expect(parsed.fineInfo, '과태료: 40,000원');
      expect(parsed.penaltyPoints, '');
      expect(parsed.carNumber, '34나5678');
      expect(parsed.responseDate, '2026-03-04');
      expect(parsed.agency, '부천시청 교통행정과');
      expect(parsed.processingFinish, 'Y');
    });

    test('답변이 없는 진행 신고는 처리중·미확정으로 남긴다', () {
      final detail = _detail(
        '본 신고는 안전신문고 포털의 도로, 시설물 파손 및 고장 메뉴로 접수된 신고입니다\n\n'
        '가로등이 꺼져 있습니다.',
      );
      detail['C_NOW'] = 0;
      detail['answers'] = [];
      final parsed = parseJsonToReport(_listData(), detail);
      expect(parsed.status, '처리중');
      expect(parsed.result, '진행');
      expect(parsed.fineInfo, '');
      expect(parsed.penaltyPoints, '');
      expect(parsed.responseDate, '');
      expect(parsed.agency, '');
      expect(parsed.manager, '');
      expect(parsed.carNumber, '');
      expect(parsed.processingFinish, 'N');
      expect(parsed.occurrenceDate, '');
      expect(parsed.occurrenceTime, '');
    });

    test('처벌이 어려운 답변은 불수용으로 교정하고 금액을 지운다', () {
      final detail = _detail(
        '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다\n\n'
        '* 차량번호 : 56다7890',
      );
      detail['C_NOW'] = 14;
      detail['answers'] = [
        {
          'C_MANAGER_TYPE_NM': '불수용',
          'C_MANAGE_ORG_NAME': '서울경찰청',
          'C_MANAGE_MAN': '이담당',
          'C_DATE': '2026-03-06',
          'C_MANAGE_CONTENTS': '증거가 부족하여 처벌이 어려운 점 양해 바랍니다.',
        },
      ];
      final parsed = parseJsonToReport(_listData(), detail);
      expect(parsed.status, '불수용');
      expect(parsed.result, '불수용');
      expect(parsed.fineInfo, '');
      expect(parsed.penaltyPoints, '');
      expect(parsed.responseDate, '2026-03-06');
      expect(parsed.agency, '서울경찰청');
      expect(parsed.carNumber, '56다7890');
      expect(parsed.reportContent, contains('자동차·교통위반 메뉴'));
      expect(parsed.processContent, '증거가 부족하여 처벌이 어려운 점 양해 바랍니다.');
    });

    test('취하 신고는 금액을 남기지 않고 취하로 닫는다', () {
      final detail = _detail(
        '본 신고는 안전신문고 앱의 생활불편 메뉴로 접수된 신고입니다\n\n'
        '* 차량번호 : 78라1234',
      );
      detail['C_NOW'] = 20;
      detail['answers'] = [
        {
          'C_MANAGER_TYPE_NM': '수용',
          'C_MANAGE_ORG_NAME': '기관',
          'C_DATE': '2026-03-01',
          'C_MANAGE_CONTENTS': '과태료 40,000원',
        },
      ];
      final parsed = parseJsonToReport(_listData(), detail);
      expect(parsed.status, '취하');
      expect(parsed.result, '취하');
      expect(parsed.fineInfo, '');
      expect(parsed.penaltyPoints, '');
      expect(parsed.processingFinish, 'Y');
    });

    test('목록 값·본문 도우미는 서버와 같은 규칙으로 값을 만든다', () {
      expect(
        titleFieldsFromListItem({
          'C_NOW': '10',
          'STTEMNT_NO': 'SPP-2026-0000009',
          'C_A_TITLE': '(불법주정차신고) 소화전 앞 주차',
          'C_DATE': '2026-03-02 18:30:00',
          'STSFDG_SCORE': '5',
        }),
        {
          '상태': '답변완료',
          '신고번호': 'SPP-2026-0000009',
          '신고명': '소화전 앞 주차',
          '신고일': '2026-03-02',
          '만족도조사여부': '참여 완료',
        },
      );
      expect(
        titleFieldsFromListItem({'C_NOW': '12', 'C_A_TITLE': '제목'}),
        {
          '상태': '검토중',
          '신고번호': '',
          '신고명': '제목',
          '신고일': '',
          '만족도조사여부': '답변 대기',
        },
      );
      expect(mapCNowStatus(13), '13');
      expect(mapCNowStatus(null), '진행');
      expect(
        extractCarNumber('* 차량번호 : 12가 3456 * 위 사진과 같음'),
        '12가3456',
      );
      expect(
        reportContentOf('본문\n* 차량번호 : 12가3456\n발생일자 : 2026-02-28'),
        '본문',
      );
      expect(normalizeRawPayloadText('  첫 줄\r\n둘째\t줄\u00a0４０，０００원  '),
          '첫 줄\n둘째\t줄 40,000원');
      expect(extractFineAmount('과태료: 40,000원'), 40000);
      expect(extractFineAmount('범칙금: 40,000원'), 0);
    });
  });

  group('선위 통계', () {
    test('응답 result 목록만 받고 없거나 목록이 아니면 실패로 남긴다', () {
      expect(
        SunwiService.resultListOrThrow({
          'result': [
            {'C_A_NM': '교통', 'C_A_CNT': '3'},
          ],
        }),
        [
          {'C_A_NM': '교통', 'C_A_CNT': '3'},
        ],
      );
      expect(SunwiService.resultListOrThrow({'result': []}), isEmpty);
      expect(
        () => SunwiService.resultListOrThrow(<String, dynamic>{}),
        throwsFormatException,
      );
      expect(
        () => SunwiService.resultListOrThrow({'result': '없음'}),
        throwsFormatException,
      );
      expect(
        () => SunwiService.resultListOrThrow(null),
        throwsFormatException,
      );
    });

    test('CSV export는 정해진 열 순서와 이스케이프로 쓴다', () async {
      final root = Directory.systemTemp.createTempSync('sr_sunwi_csv_');
      addTearDown(() => root.deleteSync(recursive: true));
      final old = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TempPaths(root.path);
      addTearDown(() => PathProviderPlatform.instance = old);
      SharedPreferences.setMockInitialValues({});
      ExportStorageAccess.androidForTest = true;
      addTearDown(() => ExportStorageAccess.androidForTest = null);
      final published = <Map<Object?, Object?>>[];
      final written = <String, String>{};
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ExportStorageAccess.channel, (call) async {
            if (call.method == 'getAndroidSdkInt') return 33;
            final args = call.arguments as Map<Object?, Object?>;
            published.add(args);
            written[args['filename']! as String] = File(
              args['path']! as String,
            ).readAsStringSync();
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(ExportStorageAccess.channel, null),
      );

      final dataset = SunwiDataset(
        payload: SunwiPayload.fromJson({}),
        allRows: [
          {
            '대분류': '교통',
            '소분류': '신호위반, 과속',
            '시도': '서울',
            '시군구': '강서구',
            '건수': 3,
          },
          {
            '대분류': '안전',
            '소분류': '"따옴표" 줄\n바꿈',
            '시도': '부산',
            '시군구': '해운대구',
            '건수': 0,
          },
        ],
        top5Rows: [
          {
            '대분류': '교통',
            '소분류': '신호위반',
            '순위': 1,
            '시도': '서울',
            '시군구': '강서구',
            '건수': 3,
          },
        ],
      );

      await SunwiService.exportStandaloneCsv(dataset, top5: false);
      await SunwiService.exportStandaloneCsv(dataset, top5: true);
      expect(published, hasLength(2));
      expect(
        published.first['directory'],
        'Documents/${PublicFileStorage.folder}/sunwi/',
      );
      expect(published.first['replaceOwnedAutomatic'], isTrue);
      expect(written['sunwi_category_all_latest.csv'], [
        '대분류,소분류,시도,시군구,건수',
        '교통,"신호위반, 과속",서울,강서구,3',
        '안전,"""따옴표"" 줄\n바꿈",부산,해운대구,0',
        '',
      ].join('\n'));
      expect(written['sunwi_category_top5_latest.csv'], [
        '대분류,소분류,순위,시도,시군구,건수',
        '교통,신호위반,1,서울,강서구,3',
        '',
      ].join('\n'));
    });
  });

  group('사진 촬영 시각', () {
    test('EXIF 계약 벡터를 그대로 읽는다', () {
      final contract =
          jsonDecode(File('contracts/exif-vectors.json').readAsStringSync())
              as Map;
      for (final testCase in contract['cases'] as List) {
        final hex = testCase['hex'] as String;
        final bytes = Uint8List.fromList([
          for (var i = 0; i < hex.length; i += 2)
            int.parse(hex.substring(i, i + 2), radix: 16),
        ]);
        expect(
          parseExifDateTime(bytes),
          testCase['expect'],
          reason: testCase['name'] as String,
        );
      }
    });

    test('사진 URL·주정차 판정·수집 범위를 값으로 고정한다', () {
      expect(
        photoUrls(
          ' https://example.test/1.jpg \n\nftp://example.test/2.jpg\n'
          'https://example.test/2.jpg',
        ),
        ['https://example.test/1.jpg', 'https://example.test/2.jpg'],
      );
      expect(photoUrls(null), isEmpty);
      expect(isParkingReport('parking', ''), isTrue);
      expect(isParkingReport('traffic', '불법주정차신고'), isTrue);
      expect(isParkingReport('traffic', '교통위반'), isFalse);

      final capture = collectPhotoCapture(
        'https://example.test/1.jpg\nhttps://example.test/2.jpg',
        fetch: (url) async => url.endsWith('1.jpg')
            ? '2026-09-22 13:19:43'
            : '2026-09-22 09:05:00',
      );
      // first/last 는 문자열 정렬 값이다(서버와 같은 규칙).
      return capture.then((value) {
        expect(value!.first, '2026-09-22 09:05:00');
        expect(value.last, '2026-09-22 13:19:43');
        expect(value.count, 2);
      });
    });

    test('한 장이라도 네트워크 오류면 다시 받도록 null 로 남긴다', () async {
      expect(
        await collectPhotoCapture(
          'https://example.test/1.jpg\nhttps://example.test/2.jpg',
          fetch: (url) async {
            if (url.endsWith('2.jpg')) throw const SocketException('down');
            return '2026-09-22 13:19:43';
          },
        ),
        isNull,
      );
      expect(await collectPhotoCapture(null), isNull);
      expect(
        await collectPhotoCapture(
          'https://example.test/1.jpg',
          fetch: (_) async => null,
        ),
        isA<PhotoCapture>()
            .having((c) => c.first, 'first', isNull)
            .having((c) => c.last, 'last', isNull)
            .having((c) => c.count, 'count', 0),
      );
    });

    test('사진 앞부분만 GET 하고 일반 주소에는 쿠키를 붙이지 않는다', () async {
      final bytes = <int>[
        0xFF,
        0xD8,
        ...List.filled(photoCaptureMaxBytes + 64 * 1024, 0),
      ];
      final sent = <http.Request>[];
      final client = MockClient((request) async {
        sent.add(request);
        return http.Response.bytes(bytes, 200);
      });
      expect(
        await fetchCaptureTime(
          'https://example.test/photo.jpg',
          client: client,
        ),
        isNull,
      );
      expect(sent.single.method, 'GET');
      expect(
        sent.single.url.toString(),
        'https://example.test/photo.jpg',
      );
      expect(sent.single.headers, {'User-Agent': 'Mozilla/5.0'});
    });
  });
}
