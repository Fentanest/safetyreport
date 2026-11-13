// iPhone의 공식 연결 실패(전송 오류 T·지원 대기 P)가 중간 경계에서 종류를 잃지 않고 마지막 경계에서
// 정해진 안내로 보이는지 실제 진입점에 주입해 확인한다. SR_OFFICIAL_IOS_TEST=true로 명시 실행한다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/rating_service.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sunwi_service.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';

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



/// T는 현재 알려진 모든 코드 + 앞으로 추가될 미지 코드, P는 지원 대기.
final failures = <String, Object Function()>{
  for (final code in [
    'cancelled', 'interrupted', 'engine_unavailable', 'timeout', 'network',
    'tls', 'protocol_error', 'unclassified', 'body_limit', 'buffer_limit',
    'locked', 'identity_storage', 'profile_unavailable', 'ipad_pending',
    'not_enabled', 'invalid_request', 'unsupported_host', 'future_unknown_code',
  ])
    'T($code)': () => OfficialIosTransportException(code),
  'P': () => OfficialIosIdentityPending(),
};
String noticeOf(Object e) => (e as UserFacingError).userMessage;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var starts = 0;
  String? startFailure;
  Future<void> Function()? onStart;
  setUp(() async {
    expect(const bool.fromEnvironment('SR_OFFICIAL_IOS_TEST'), isTrue);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'synthetic',
      AppPrefsKeys.secureStorageV10Migrated: true,
    });
    FlutterSecureStorage.setMockInitialValues({});
    StandaloneAuthService.invalidateOperations();
    StandaloneAuthService.passwordReaderOverride = () async => 'synthetic';
    StandaloneAuthService.transientRetryDelay = Duration.zero;
    starts = 0;
    startFailure = null;
    onStart = null;
    messenger.setMockMethodCallHandler(OfficialIosTransport.channel, (call) async {
      if (call.method == 'prepare') {
        return {
          'portalUA': 'synthetic-WK',
          'cfNetwork': 'fixture',
          'darwin': 'fixture',
          'systemVersion': 'fixture',
          'deviceModel': 'iPhone',
          'deviceID': 'A1234567-1234-1234-1234-123456789ABC',
        };
      }
      if (call.method == 'start') {
        starts++;
        await onStart?.call();
        throw PlatformException(code: startFailure ?? 'cancelled');
      }
      return null;
    });
    messenger.setMockMethodCallHandler(
      MethodChannel(OfficialIosTransport.events.name),
      (call) async {
        if (call.method == 'listen') {
          scheduleMicrotask(
            () => messenger.handlePlatformMessage(
              OfficialIosTransport.events.name,
              const StandardMethodCodec().encodeSuccessEnvelope({'event': 'ready'}),
              (_) {},
            ),
          );
        }
        return null;
      },
    );
    await SafepeopleClientIdentity.prepareIosFixture();
  });
  tearDown(() async {
    await OfficialIosTransport.resetForTest();
    await SafepeopleClientIdentity.revokeIosFixture();
    StandaloneAuthService.loginOverride = null;
    StandaloneAuthService.passwordReaderOverride = null;
    StandaloneApiService.httpClientFactoryForTest = null;
    StandaloneAuthService.stopKeepAlive();
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(OfficialIosTransport.channel, null);
    messenger.setMockMethodCallHandler(
      MethodChannel(OfficialIosTransport.events.name),
      null,
    );
  });

  // ── 포털 로그인: 안쪽에서 다시 던진 오류가 바깥 catch에서 일반 인증 오류로 바뀌지 않는다 ──
  for (final code in ['interrupted', 'tls', 'timeout', 'locked', 'future_unknown_code']) {
    test('portal login RSA step preserves T($code) as the same kind', () async {
      startFailure = code;
      await expectLater(
        StandaloneAuthService.login('synthetic', 'synthetic', saveCredentials: false),
        throwsA(
          isA<OfficialIosTransportException>().having((e) => e.code, 'code', code),
        ),
      );
      expect(starts, 1, reason: 'no hidden retry of the failed request');
    });
  }
  test('portal login preserves P raised after the guard (inside the try)', () async {
    // 가드(_newClient) 뒤, try 안쪽에서 준비가 철회되는 경우.
    onStart = () async => unawaited(SafepeopleClientIdentity.revokeIosFixture());
    await expectLater(
      StandaloneAuthService.login('synthetic', 'synthetic', saveCredentials: false),
      throwsA(isA<OfficialIosIdentityPending>()),
    );
  });

  // ── keepalive: 받는 곳이 없는 Future에서 사라지지 않고 계정 상태에 안내가 남는다 ──
  for (final entry in failures.entries.where(
    (e) => e.key == 'P' || e.key == 'T(interrupted)' || e.key == 'T(tls)',
  )) {
    test('keepalive keeps ${entry.key} as the account status notice', () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        StandaloneAuthService.loginOverride = (_, _) async => throw entry.value();
        StandaloneAuthService.status.value = null;
        StandaloneAuthService.startKeepAlive();
        for (var i = 0; i < 40 && StandaloneAuthService.status.value == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }, (e, _) => zoneErrors.add(e));
      expect(zoneErrors, isEmpty);
      expect(StandaloneAuthService.status.value?.message, noticeOf(entry.value()));
    });
  }

  // ── 서비스 중간 경계: T뿐 아니라 P도 null·재시도·일반 오류로 바뀌지 않는다 ──
  for (final entry in failures.entries) {
    test('services keep ${entry.key}: optimizer, public score, warmup, rating', () async {
      var calls = 0;
      await expectLater(
        DbOptimize.fetchEnvelope('synthetic', attempts: 3, interval: Duration.zero,
            fetchFn: (_) async {
          calls++;
          throw entry.value();
        }),
        throwsA(predicate((e) => e.runtimeType == entry.value().runtimeType)),
      );
      expect(calls, 1);
      StandaloneApiService.httpClientFactoryForTest = () => MockClient((_) async {
        calls++;
        throw entry.value();
      });
      await expectLater(
        StandaloneApiService.fetchSatisfaction('synthetic', '01011111111'),
        throwsA(predicate((e) => e.runtimeType == entry.value().runtimeType)),
      );
      await expectLater(
        StandaloneApiService.warmUpSatisfaction(),
        throwsA(predicate((e) => e.runtimeType == entry.value().runtimeType)),
      );
      final report = Report(
        id: 's', reportNumber: 's', name: '', date: '', responseDate: '', agency: '',
        manager: '', status: '답변완료', result: '', fineInfo: '', penaltyPoints: '',
        carNumber: '', law: '', location: '', occurrenceDate: '', occurrenceTime: '',
        reportContent: '', processContent: '',
      );
      var posts = 0;
      await expectLater(
        RatingService.submitStandaloneForTest([report, report], 5, '',
            lookup: (_) async => throw entry.value(), post: (_, _, _) async => posts++),
        throwsA(predicate((e) => e.runtimeType == entry.value().runtimeType)),
      );
      expect(posts, 0);
      await expectLater(
        SunwiService.fetchStandalone(),
        throwsA(predicate((e) => e is OfficialIosTransportException)),
      );
    });
  }

  // ── 사진: 처음 준비와 401/403 뒤 인증 재조회가 같은 안내 경로를 쓴다 ──
  Report photoReport(String url) => Report(
    id: 'synthetic', reportNumber: 'synthetic', name: '', date: '', responseDate: '',
    agency: '', manager: '', status: '답변완료', result: '', fineInfo: '', penaltyPoints: '',
    carNumber: '', law: '', location: '', occurrenceDate: '', occurrenceTime: '',
    reportContent: '', processContent: '', attachedFiles: url,
  );
  for (final entry in failures.entries.where((e) => e.key != 'T(unsupported_host)')) {
    testWidgets('photo auth retry shows the fixed notice for ${entry.key}', (tester) async {
      try {
        await StandaloneAuthService.saveToken('synthetic-token',
            username: 'synthetic', cookies: {'JSESSIONID': 'synthetic-session'});
        var retries = 0;
        StandaloneApiService.httpClientFactoryForTest = () => MockClient((request) async {
          retries++;
          throw entry.value();
        });
        debugNetworkImageHttpClientProvider = () => _Client((_) => 401);
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: ReportDetailSheet(
              report: photoReport('https://stream-ext.safetyreport.go.kr/fileDown/synthetic.jpg'),
            ),
          ),
        ));
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(retries, 1, reason: 'the failure reached the auth-retry catch, no resend');
        expect(starts, 0);
        expect(find.text(noticeOf(entry.value())), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox());
        debugNetworkImageHttpClientProvider = null;
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}
