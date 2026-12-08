import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/pump_until.dart';

class _Headers implements HttpHeaders {
  final values = <String, String>{};
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name] = '$value';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Response extends StreamView<List<int>> implements HttpClientResponse {
  _Response(this.statusCode)
    : super(Stream.value(statusCode == 200 ? _png : <int>[]));
  static final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==',
  );
  @override
  final int statusCode;
  @override
  int get contentLength => statusCode == 200 ? _png.length : 0;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request implements HttpClientRequest {
  _Request(this.respond);
  final int Function(Map<String, String>) respond;
  @override
  final _Headers headers = _Headers();
  @override
  Future<HttpClientResponse> close() async =>
      _Response(respond(headers.values));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client implements HttpClient {
  _Client(this.respond);
  final int Function(Map<String, String>) respond;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _Request(respond);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final scenario in [
    'public',
    '401',
    '403',
    'expired',
    'missing',
    'foreign',
    'native403',
  ]) {
    testWidgets('photo auth: $scenario', (tester) async {
      SharedPreferences.setMockInitialValues({
        'standaloneUsername': 'fixture',
        'standaloneTokenUsername': 'fixture',
        if (scenario != 'missing') 'standaloneToken': 'synthetic-expired-token',
      });
      FlutterSecureStorage.setMockInitialValues({
        if (scenario == 'native403')
          StandaloneAuthService.nativeSessionStorageKey: OfficialSession(
            token: 'native-token',
            username: 'fixture',
            epoch: '',
            expiresAt: DateTime.now()
                .add(const Duration(hours: 1))
                .millisecondsSinceEpoch,
            cookies: const {'JSESSIONID': 'native-session'},
          ).encode(),
      });
      if (scenario != 'missing') {
        await StandaloneAuthService.saveToken(
          'synthetic-token',
          username: 'fixture',
          cookies: {'JSESSIONID': 'synthetic-session'},
        );
      }
      StandaloneAuthService.passwordReaderOverride = () async =>
          scenario == 'missing' ? null : 'synthetic-password';
      StandaloneAuthService.loginOverride = (u, p) async {
        await StandaloneAuthService.saveToken(
          'renewed-token',
          username: u,
          cookies: {'JSESSIONID': 'renewed-session'},
        );
        return 'renewed-token';
      };
      final requests = <Map<String, String>>[];
      SafepeopleApiService.httpClientFactoryForTest = () => MockClient((
        req,
      ) async {
        requests.add(Map.of(req.headers));
        expect(req.method, 'GET');
        expect(req.headers.containsKey('Authorization'), false);
        expect(req.headers['Cookie'], contains('JSESSIONID=native-session'));
        return http.Response.bytes(_Response._png, 200);
      });
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((req) async {
            requests.add({
              'Authorization': req.headers['Authorization']!,
              'Cookie': req.headers['Cookie']!,
            });
            expect(req.headers['Cookie'], contains('JSESSIONID='));
            return http.Response.bytes(
              scenario == 'expired' ? [] : _Response._png,
              scenario == 'expired' ? 401 : 200,
              headers: {'set-cookie': 'JSESSIONID=photo-rotated'},
            );
          });
      // 2026-10-24 사용자 결정: 첫 요청부터 주소에 맞는 쿠키를 보낸다. 서버가 그래도 401/403 이면 세션을 새로 받아 한 번 더 읽는다.
      debugNetworkImageHttpClientProvider = () => _Client((headers) {
        requests.add(Map.of(headers));
        if (scenario == 'public') return 200;
        if (scenario == 'expired' ||
            scenario == 'missing' ||
            scenario == 'foreign') {
          return 401;
        }
        return scenario == 'native403' ? 403 : int.parse(scenario);
      });
      addTearDown(() {
        StandaloneApiService.httpClientFactoryForTest = null;
        SafepeopleApiService.httpClientFactoryForTest = null;
        StandaloneAuthService.loginOverride = null;
        StandaloneAuthService.passwordReaderOverride = null;
        debugNetworkImageHttpClientProvider = null;
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
      });
      tester.view.physicalSize = const Size(500, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final host = scenario == 'foreign'
          ? 'safetyreport.go.kr.evil.test'
          : scenario == 'native403'
          ? 'm.safetyreport.go.kr'
          : 'www.safetyreport.go.kr';
      final path = scenario == 'native403'
          ? '/fileDown/singo/synthetic.jpg'
          : '/fileDown?case=$scenario';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReportDetailSheet(
              report: Report.fromJson({
                '신고일': '2099-01-01',
                '첨부사진': 'https://$host$path',
              }),
            ),
          ),
        ),
      );
      final retries = ['401', '403', 'expired', 'native403'].contains(scenario);
      final expectedRequests = scenario == 'expired' ? 3 : retries ? 2 : 1;
      final expectRetry = ['expired', 'missing', 'foreign'].contains(scenario);
      // 사진 요청(과 401/403 재시도)이 끝나고, 그 결과 화면(재시도 단추 표시 여부)까지
      // 반영될 때를 기다린다.
      await pumpUntil(
        tester,
        () =>
            requests.length >= expectedRequests &&
            PaintingBinding.instance.imageCache.pendingImageCount == 0 &&
            (find.text('다시 시도').evaluate().isNotEmpty == expectRetry),
        reason: 'photo authorization load finished ($scenario)',
      );
      expect(requests, isNotEmpty);
      // 첫 요청의 쿠키: 외부 주소·저장 세션 없음 → 없음, 포털 → 포털 쿠키, 앱용 → 앱용 쿠키와 공식 앱 UA.
      if (scenario == 'foreign' || scenario == 'missing') {
        expect(requests.first, isEmpty);
      } else if (scenario == 'native403') {
        expect(requests.first['Cookie'], contains('JSESSIONID=native-session'));
        expect(requests.first['User-Agent'], 'TECH_REAL');
        expect(requests.first.containsKey('Authorization'), false);
      } else {
        expect(requests.first['Cookie'], 'JSESSIONID=synthetic-session');
        expect(requests.first.containsKey('Authorization'), false);
      }
      expect(
        requests.length,
        scenario == 'expired'
            ? 3
            : retries
            ? 2
            : 1,
      );
      if (retries && scenario != 'native403') {
        expect(
          requests.last['Authorization'],
          scenario == 'expired'
              ? 'BEARER renewed-token'
              : 'BEARER synthetic-token',
        );
      }
      if (scenario == 'native403') {
        expect(requests.last['Cookie'], contains('native-session'));
        expect(requests.last.containsKey('Authorization'), false);
      }
      if (['expired', 'missing', 'foreign'].contains(scenario)) {
        expect(find.text('다시 시도'), findsOneWidget);
      } else {
        expect(find.text('다시 시도'), findsNothing);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      debugNetworkImageHttpClientProvider = null;
    });
  }
}
