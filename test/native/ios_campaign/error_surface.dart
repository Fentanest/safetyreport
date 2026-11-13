import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/photo_capture_time.dart';
import 'package:safetyreport/services/attachment_cache.dart';
import 'package:video_player/video_player.dart';
import 'package:safetyreport/services/ios_video_download.dart';
import 'package:safetyreport/services/official_ios_failure.dart';
// iPhone의 공식 연결 실패(전송 오류 T·지원 대기 P)가 중간 경계에서 종류를 잃지 않고 마지막 경계에서
// 정해진 안내로 보이는지 실제 진입점에 주입해 확인한다. SR_OFFICIAL_IOS_TEST=true로 명시 실행한다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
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
class _TempPaths extends PathProviderPlatform {
  _TempPaths(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

final failures = <String, Object Function()>{
  for (final code in [
    'cancelled',
    'interrupted',
    'engine_unavailable',
    'timeout',
    'network',
    'tls',
    'protocol_error',
    'unclassified',
    'body_limit',
    'buffer_limit',
    'locked',
    'identity_storage',
    'profile_unavailable',
    'ipad_pending',
    'not_enabled',
    'invalid_request',
    'unsupported_host',
    'future_unknown_code',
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
    messenger.setMockMethodCallHandler(OfficialIosTransport.channel, (
      call,
    ) async {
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
              const StandardMethodCodec().encodeSuccessEnvelope({
                'event': 'ready',
              }),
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
  for (final code in [
    'interrupted',
    'tls',
    'timeout',
    'locked',
    'future_unknown_code',
  ]) {
    test('portal login RSA step preserves T($code) as the same kind', () async {
      startFailure = code;
      await expectLater(
        StandaloneAuthService.login(
          'synthetic',
          'synthetic',
          saveCredentials: false,
        ),
        throwsA(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'code',
            code,
          ),
        ),
      );
      expect(starts, 1, reason: 'no hidden retry of the failed request');
    });
  }
  test(
    'portal login preserves P raised after the guard (inside the try)',
    () async {
      // 가드(_newClient) 뒤, try 안쪽에서 준비가 철회되는 경우.
      onStart = () async =>
          unawaited(SafepeopleClientIdentity.revokeIosFixture());
      await expectLater(
        StandaloneAuthService.login(
          'synthetic',
          'synthetic',
          saveCredentials: false,
        ),
        throwsA(isA<OfficialIosIdentityPending>()),
      );
    },
  );

  // ── keepalive: 받는 곳이 없는 Future에서 사라지지 않고 계정 상태에 안내가 남는다 ──
  for (final entry in failures.entries.where(
    (e) => e.key == 'P' || e.key == 'T(interrupted)' || e.key == 'T(tls)',
  )) {
    test(
      entry.key == 'P'
          ? 'keepalive preserves support pending in account status'
          : 'keepalive keeps ${entry.key} as the account status notice',
      () async {
        final zoneErrors = <Object>[];
        await runZonedGuarded(() async {
          StandaloneAuthService.loginOverride = (_, _) async =>
              throw entry.value();
          StandaloneAuthService.status.value = null;
          StandaloneAuthService.startKeepAlive();
          for (
            var i = 0;
            i < 40 && StandaloneAuthService.status.value == null;
            i++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        }, (e, _) => zoneErrors.add(e));
        expect(zoneErrors, isEmpty);
        expect(
          StandaloneAuthService.status.value?.message,
          noticeOf(entry.value()),
        );
      },
    );
  }

  // ── 서비스 중간 경계: T뿐 아니라 P도 null·재시도·일반 오류로 바뀌지 않는다 ──
  for (final entry in failures.entries) {
    test(
      entry.key == 'P'
          ? 'services preserve support pending through their public boundaries'
          : 'services keep ${entry.key}: optimizer, public score, warmup, rating',
      () async {
        var calls = 0;
        final optimized = DbOptimize.fetchEnvelope(
          'synthetic',
          attempts: 3,
          interval: Duration.zero,
          fetchFn: (_) async {
            calls++;
            throw entry.value();
          },
        );
        if (isOfficialIosItemFailure(entry.value())) {
          final result = await optimized;
          expect(
            result.outcome,
            'official_item:${officialIosFailureKind(entry.value())}',
          );
          expect(result.note, noticeOf(entry.value()));
        } else {
          await expectLater(
            optimized,
            throwsA(
              predicate((e) => e.runtimeType == entry.value().runtimeType),
            ),
          );
        }
        expect(calls, 1);
        StandaloneApiService.httpClientFactoryForTest = () =>
            MockClient((_) async {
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
          id: 's',
          reportNumber: 's',
          name: '',
          date: '',
          responseDate: '',
          agency: '',
          manager: '',
          status: '답변완료',
          result: '',
          fineInfo: '',
          penaltyPoints: '',
          carNumber: '',
          law: '',
          location: '',
          occurrenceDate: '',
          occurrenceTime: '',
          reportContent: '',
          processContent: '',
        );
        var posts = 0;
        var lookedUp = 0;
        final rating = RatingService.submitStandaloneForTest(
          [report, report],
          5,
          '',
          lookup: (_) async {
            lookedUp++;
            throw entry.value();
          },
          post: (_, _, _) async => posts++,
        );
        if (isOfficialIosItemFailure(entry.value())) {
          final results = await rating;
          expect(results.length, 2);
          expect(lookedUp, 2, reason: 'each item fails once, without retries');
          expect(
            results.map((r) => r.message),
            everyElement(noticeOf(entry.value())),
          );
        } else {
          await expectLater(
            rating,
            throwsA(
              predicate((e) => e.runtimeType == entry.value().runtimeType),
            ),
          );
          expect(lookedUp, 1);
        }
        expect(posts, 0);
        await expectLater(
          SunwiService.fetchStandalone(),
          throwsA(predicate((e) => e is OfficialIosTransportException)),
        );
      },
    );
  }

  // ── 사진: 처음 준비와 401/403 뒤 인증 재조회가 같은 안내 경로를 쓴다 ──
  Report photoReport(String url) => Report(
    id: 'synthetic',
    reportNumber: 'synthetic',
    name: '',
    date: '',
    responseDate: '',
    agency: '',
    manager: '',
    status: '답변완료',
    result: '',
    fineInfo: '',
    penaltyPoints: '',
    carNumber: '',
    law: '',
    location: '',
    occurrenceDate: '',
    occurrenceTime: '',
    reportContent: '',
    processContent: '',
    attachedFiles: url,
  );
  test(
    'rating warmup item failure does not prevent the report lookup',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.standalonePhoneNumber, '01011111111');
      var calls = 0;
      const item = OfficialIosTransportException('buffer_limit');
      const stop = OfficialIosTransportException('interrupted');
      final seen = <Object?>[];
      final sub = SyncEngine.events.listen((e) => seen.add(e.officialFailure));
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((_) async {
            calls++;
            throw calls == 1 ? item : stop;
          });
      try {
        await expectLater(
          RatingService.submitStandaloneForTest([photoReport('')], 5, ''),
          throwsA(same(stop)),
        );
        await Future<void>.delayed(Duration.zero);
        expect(calls, 2);
        expect(seen, contains(same(item)));
      } finally {
        await sub.cancel();
      }
    },
  );

  for (final entry in failures.entries.where(
    (e) => e.key != 'T(unsupported_host)',
  )) {
    testWidgets(
      entry.key == 'P'
          ? 'photo auth retry shows support pending guidance'
          : 'photo auth retry shows the fixed notice for ${entry.key}',
      (tester) async {
        try {
          await StandaloneAuthService.saveToken(
            'synthetic-token',
            username: 'synthetic',
            cookies: {'JSESSIONID': 'synthetic-session'},
          );
          var retries = 0;
          StandaloneApiService.httpClientFactoryForTest = () =>
              MockClient((request) async {
                retries++;
                throw entry.value();
              });
          debugNetworkImageHttpClientProvider = () => _Client((_) => 401);
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: ReportDetailSheet(
                  report: photoReport(
                    'https://stream-ext.safetyreport.go.kr/fileDown/synthetic.jpg',
                  ),
                ),
              ),
            ),
          );
          for (var i = 0; i < 30; i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(
            retries,
            1,
            reason: 'the failure reached the auth-retry catch, no resend',
          );
          expect(starts, 0);
          expect(find.text(noticeOf(entry.value())), findsOneWidget);
        } finally {
          await tester.pumpWidget(const SizedBox());
          debugNetworkImageHttpClientProvider = null;
          PaintingBinding.instance.imageCache.clear();
          PaintingBinding.instance.imageCache.clearLiveImages();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }

  // ── 영상: 불러오기 실패 안내는 정리(cleanup) 실패가 있어도 보이고, 정리 실패는 따로 관찰된다 ──
  for (final entry in failures.entries.where(
    (e) => e.key == 'P' || e.key == 'T(tls)' || e.key == 'T(interrupted)',
  )) {
    testWidgets(
      'video load failure ${entry.key} keeps its notice when cleanup also fails',
      (tester) async {
        void Function()? restore;
        try {
          final seen = <FlutterErrorDetails>[];
          final previous = FlutterError.onError;
          FlutterError.onError = seen.add;
          restore = () => FlutterError.onError = previous;
          ReportDetailSheet.resetVideoLoadQueue();
          await StandaloneAuthService.saveToken(
            'synthetic-token',
            username: 'synthetic',
            cookies: {'JSESSIONID': 'synthetic-session'},
          );
          final temp = Directory(
            Directory.systemTemp.resolveSymbolicLinksSync(),
          ).createTempSync('ios-video-widget-');
          addTearDown(() => temp.deleteSync(recursive: true));
          PathProviderPlatform.instance = _TempPaths(temp.path);
          ReportDetailSheet.iosVideoClientFactoryForTest = () =>
              _CleanupFailClient(entry.value);
          addTearDown(
            () => ReportDetailSheet.iosVideoClientFactoryForTest = null,
          );
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: ReportDetailSheet(
                  report: photoReport(
                    'https://www.safetyreport.go.kr/fileDown/a.mp4',
                  ),
                ),
              ),
            ),
          );
          // 실제 파일 입출력이 끝나도록 실시간으로 기다리며 프레임을 돌린다.
          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 25));
            if (find.text(noticeOf(entry.value())).evaluate().isNotEmpty) break;
          }
          final notice = noticeOf(entry.value());
          expect(
            find.text(notice),
            findsWidgets,
            reason: 'the fixed notice is on screen',
          );
          expect(find.text('이 동영상 형식은 재생할 수 없어요.'), findsNothing);
          expect(
            seen.where((d) => d.exception is StateError).isNotEmpty,
            isTrue,
            reason: 'the cleanup failure is reported separately, not swallowed',
          );
        } finally {
          restore?.call();
          await tester.pumpWidget(const SizedBox());
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }
  test(
    'regional statistics retain item failures and stop on unknown failures',
    () async {
      for (final item in [true, false]) {
        var calls = 0;
        final failure = OfficialIosTransportException(
          item ? 'unsupported_host' : 'future_unknown_code',
        );
        SunwiService.officialClientFactoryForTest = () =>
            _SyntheticOfficialClient(() async {
              calls++;
              if (calls == 1) throw failure;
              return http.StreamedResponse(
                Stream.value(utf8.encode('{"result":[]}')),
                200,
              );
            });
        try {
          if (item) {
            final result = await SunwiService.fetchStandalone();
            expect(result.officialFailures.values, [same(failure)]);
            expect(result.payload.error, failure.userMessage);
            expect(result.payload.failedCount, 1);
            expect(
              calls,
              greaterThan(8),
              reason: 'the following batch still runs',
            );
          } else {
            await expectLater(
              SunwiService.fetchStandalone(),
              throwsA(same(failure)),
            );
            expect(
              calls,
              lessThanOrEqualTo(8),
              reason: 'only the already-started batch can finish',
            );
          }
        } finally {
          SunwiService.officialClientFactoryForTest = null;
        }
      }
    },
  );
  test(
    'regional timeout retains timeout when its owned client cannot close',
    () async {
      final previous = FlutterError.onError;
      final seen = <FlutterErrorDetails>[];
      FlutterError.onError = seen.add;
      SunwiService.officialClientFactoryForTest = () =>
          _SyntheticOfficialClient(
            () async => throw TimeoutException('synthetic timeout'),
            failClose: true,
          );
      try {
        await expectLater(
          SunwiService.fetchStandalone(),
          throwsA(
            isA<OfficialIosTransportException>().having(
              (e) => e.code,
              'primary',
              'timeout',
            ),
          ),
        );
        expect(seen.map((e) => e.exception), contains(isA<StateError>()));
      } finally {
        SunwiService.officialClientFactoryForTest = null;
        FlutterError.onError = previous;
      }
    },
  );

  for (final ios in [true, false]) {
    testWidgets(
      ios
          ? 'iOS video queue waits for its owner beyond the old slot timeout'
          : 'Android video queue retains the original thirty-second slot timeout',
      (tester) async {
        debugDefaultTargetPlatformOverride = ios
            ? TargetPlatform.iOS
            : TargetPlatform.android;
        ReportDetailSheet.resetVideoLoadQueue();
        final ended = Completer<void>();
        final started = <int>[];
        try {
          ReportDetailSheet.runVideoOwnerForTest(() async {
            started.add(1);
            await ended.future;
          });
          ReportDetailSheet.runVideoOwnerForTest(() async {
            started.add(2);
          });
          await tester.pump();
          expect(started, [1]);
          await tester.pump(const Duration(seconds: 31));
          expect(
            started,
            ios ? [1] : [1, 2],
            reason: 'an iOS queue slot cannot bypass a pending owner/ACK',
          );
          ended.complete();
          await tester.pump();
          expect(started, [1, 2]);
        } finally {
          if (!ended.isCompleted) ended.complete();
          await tester.pump();
          ReportDetailSheet.resetVideoLoadQueue();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }

  test('login outer cleanup preserves body timeout', () async {
    final previous = FlutterError.onError;
    final seen = <FlutterErrorDetails>[];
    final started = Completer<void>();
    int? active;
    var cancels = 0;
    FlutterError.onError = seen.add;
    Future<void> emit(Map<String, Object?> event) =>
        messenger.handlePlatformMessage(
          OfficialIosTransport.events.name,
          const StandardMethodCodec().encodeSuccessEnvelope(event),
          (_) {},
        );
    try {
      await StandaloneAuthService.saveToken(
        'synthetic-token',
        username: 'synthetic',
        cookies: {'JSESSIONID': 'synthetic'},
      );
      messenger.setMockMethodCallHandler(OfficialIosTransport.channel, (
        call,
      ) async {
        if (call.method == 'start') {
          starts++;
          active = (call.arguments as Map)['id'] as int;
          unawaited(
            emit({
              'id': active!,
              'event': 'headers',
              'status': 200,
              'length': -1,
              'headers': <String, String>{},
            }),
          );
          if (!started.isCompleted) started.complete();
        }
        if (call.method == 'cancel') {
          cancels++;
          throw PlatformException(code: 'locked');
        }
        return null;
      });
      final observed = expectLater(
        StandaloneAuthService.login(
          'synthetic',
          'synthetic',
          saveCredentials: false,
        ),
        throwsA(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'primary',
            'timeout',
          ),
        ),
      );
      await started.future;
      await observed;
      expect(starts, 1);
      expect(cancels, greaterThan(0));
      expect(
        seen.map((e) => e.exception),
        contains(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'cleanup',
            'locked',
          ),
        ),
      );
    } finally {
      if (active != null) {
        await emit({'id': active!, 'event': 'done', 'code': 'cancelled'});
      }
      FlutterError.onError = previous;
    }
  });

  {
    testWidgets('photo cleanup preserves body timeout notice', (tester) async {
      final previous = FlutterError.onError;
      final seen = <FlutterErrorDetails>[];
      int? active;
      var cancels = 0;
      FlutterError.onError = seen.add;
      Future<void> emit(Map<String, Object?> event) =>
          messenger.handlePlatformMessage(
            OfficialIosTransport.events.name,
            const StandardMethodCodec().encodeSuccessEnvelope(event),
            (_) {},
          );
      try {
        await StandaloneAuthService.saveToken(
          'synthetic-token',
          username: 'synthetic',
          cookies: {'JSESSIONID': 'synthetic'},
        );
        messenger.setMockMethodCallHandler(OfficialIosTransport.channel, (
          call,
        ) async {
          if (call.method == 'start') {
            starts++;
            active = (call.arguments as Map)['id'] as int;
            scheduleMicrotask(() {
              unawaited(
                emit({
                  'id': active!,
                  'event': 'headers',
                  'status': 200,
                  'length': -1,
                  'headers': <String, String>{},
                }),
              );
            });
          }
          if (call.method == 'cancel') {
            cancels++;
            throw PlatformException(code: 'locked');
          }
          return null;
        });
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ReportDetailSheet(
                report: photoReport(
                  'https://www.safetyreport.go.kr/fileDown/a.jpg',
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 100 && active == null; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 1));
        }
        expect(active, isNotNull);
        await tester.pump();
        await tester.pump(const Duration(seconds: 21));
        await tester.pump();
        {
          expect(
            find.text(
              const OfficialIosTransportException('timeout').userMessage,
            ),
            findsWidgets,
          );
          expect(
            find.text(
              const OfficialIosTransportException('locked').userMessage,
            ),
            findsNothing,
          );
        }
        expect(starts, 1);
        expect(cancels, greaterThan(0));
        expect(
          seen.map((e) => e.exception),
          contains(
            isA<OfficialIosTransportException>().having(
              (e) => e.code,
              'cleanup',
              'locked',
            ),
          ),
        );
      } finally {
        if (active != null) {
          await emit({'id': active!, 'event': 'done', 'code': 'cancelled'});
        }
        await tester.pump();
        await tester.pumpWidget(const SizedBox());
        FlutterError.onError = previous;
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  for (final boundary in [
    'portal GET',
    'EXIF',
    'attachment cache',
    'native attachment',
  ]) {
    test(
      boundary == 'portal GET'
          ? 'portal GET retains timeout plus cleanup failure'
          : boundary == 'EXIF'
          ? 'EXIF retains timeout plus cleanup failure'
          : boundary == 'attachment cache'
          ? 'attachment cache retains timeout plus cleanup failure'
          : 'native attachment retains timeout plus cleanup failure',
      () async {
        final seen = <FlutterErrorDetails>[];
        final previous = FlutterError.onError;
        FlutterError.onError = seen.add;
        final temp = Directory(
          Directory.systemTemp.resolveSymbolicLinksSync(),
        ).createTempSync('ios-cleanup-');
        final client = _CleanupFailClient(
          () => TimeoutException('synthetic timeout'),
        );
        try {
          await StandaloneAuthService.saveToken(
            'synthetic-token',
            username: 'synthetic',
            cookies: {'JSESSIONID': 'synthetic'},
          );
          final uri = Uri.parse(
            'https://www.safetyreport.go.kr/fileDown/a.jpg',
          );
          final Future<Object?> pending;
          if (boundary == 'portal GET') {
            StandaloneApiService.httpClientFactoryForTest = () => client;
            pending = StandaloneApiService.fetchOfficialAttachment(uri);
          } else if (boundary == 'EXIF') {
            pending = fetchCaptureTime(uri.toString(), client: client);
          } else if (boundary == 'attachment cache') {
            pending = AttachmentCache.fetch(
              root: temp,
              uri: uri,
              scope: 'synthetic',
              isCancelled: () => false,
              clientFactory: () => client,
            );
          } else {
            final scope = (await StandaloneAuthService.nativeCredentials())!;
            await StandaloneAuthService.saveNativeSession(
              scope,
              OfficialSession(
                token: 'synthetic-token',
                username: scope.username,
                epoch: scope.epoch,
                cookies: {'JSESSIONID': 'synthetic'},
                allCookies: true,
                expiresAt: DateTime.now()
                    .add(const Duration(hours: 1))
                    .millisecondsSinceEpoch,
              ),
            );
            SafepeopleApiService.httpClientFactoryForTest = () => client;
            pending = SafepeopleApiService.fetchAttachment(
              Uri.parse('https://m.safetyreport.go.kr/fileDown/a.jpg'),
            );
          }
          await expectLater(
            pending,
            throwsA(
              isA<OfficialIosTransportException>().having(
                (e) => e.code,
                'primary',
                'timeout',
              ),
            ),
          );
          expect(seen.map((e) => e.exception), contains(isA<StateError>()));
        } finally {
          FlutterError.onError = previous;
          SafepeopleApiService.httpClientFactoryForTest = null;
          StandaloneApiService.httpClientFactoryForTest = null;
          await temp.delete(recursive: true);
        }
      },
    );
  }

  for (final event in ['dispose', 'cancel', 'complete']) {
    testWidgets(
      'video $event still releases its file when controller disposal fails',
      (tester) async {
        final previousFactory = ReportDetailSheet.videoFileControllerFactory;
        final previousError = FlutterError.onError;
        final seen = <FlutterErrorDetails>[];
        final gate = event == 'cancel' ? Completer<void>() : null;
        final controller = _FailingDisposeController(gate);
        IosVideoDownload? owner;
        File? file;
        var sends = 0;
        final temp = Directory(
          Directory.systemTemp.resolveSymbolicLinksSync(),
        ).createTempSync('ios-video-lifetime-');
        PathProviderPlatform.instance = _TempPaths(temp.path);
        FlutterError.onError = seen.add;
        IosVideoDownload.createdForTest = (value) => owner = value;
        ReportDetailSheet.videoFileControllerFactory = (value) {
          file = value;
          return controller;
        };
        ReportDetailSheet.iosVideoClientFactoryForTest = () =>
            MockClient((_) async {
              sends++;
              return http.Response('synthetic video bytes', 200);
            });
        try {
          ReportDetailSheet.resetVideoLoadQueue();
          await StandaloneAuthService.saveToken(
            'synthetic-token',
            username: 'synthetic',
            cookies: {'JSESSIONID': 'synthetic-session'},
          );
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: ReportDetailSheet(
                  report: photoReport(
                    'https://www.safetyreport.go.kr/fileDown/a.mp4',
                  ),
                ),
              ),
            ),
          );
          for (var i = 0; i < 100 && file == null; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 25));
          }
          expect(file, isNotNull);
          if (event == 'dispose') {
            await tester.pumpWidget(const SizedBox());
          } else if (event == 'cancel') {
            expect(find.text('취소'), findsOneWidget);
            await tester.pump(const Duration(seconds: 1));
            await tester.pump();
            await tester.ensureVisible(find.text('취소'));
            await tester.pump();
            expect(find.text('취소').hitTestable(), findsOneWidget);
            await tester.tap(find.text('취소'));
          } else {
            for (var i = 0; i < 20 && !controller.listening; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 25)),
              );
              await tester.pump(const Duration(milliseconds: 25));
            }
            controller.value = controller.value.copyWith(isCompleted: true);
            await tester.pump();
          }
          for (
            var i = 0;
            i < 80 && await tester.runAsync(file!.exists) == true;
            i++
          ) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 25));
          }
          expect(await tester.runAsync(file!.exists), isFalse);
          expect(owner!.cancellationRequestedForTest, isTrue);
          expect(controller.disposals, 1);
          expect(sends, 1);
          expect(seen.map((e) => e.exception), contains(isA<StateError>()));
          if (event == 'cancel') {
            expect(find.text('동영상 받기를 취소했어요.'), findsWidgets);
          }
        } finally {
          await tester.pumpWidget(const SizedBox());
          if (gate != null && !gate.isCompleted) gate.complete();
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          // Assertions above test the product event. Only now release a fixture owner
          // left alive by a deliberately broken mutation, so a failed test cannot leak IO.
          if (owner != null) await tester.runAsync(owner!.cancelAndWait);
          FlutterError.onError = previousError;
          ReportDetailSheet.videoFileControllerFactory = previousFactory;
          ReportDetailSheet.iosVideoClientFactoryForTest = null;
          IosVideoDownload.createdForTest = null;
          await tester.runAsync(() => temp.delete(recursive: true));
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }
}

class _CleanupFailClient extends http.BaseClient {
  _CleanupFailClient(this.failure);
  final Object Function() failure;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      throw failure();
  @override
  void close() => throw StateError('synthetic cleanup failure');
}

class _FailingDisposeController extends VideoPlayerController {
  _FailingDisposeController(this.gate)
    : super.file(File('/synthetic-unused-video'));
  final Completer<void>? gate;
  int disposals = 0;
  bool get listening => hasListeners;
  @override
  Future<void> initialize() async {
    value = value.copyWith(
      duration: const Duration(seconds: 1),
      size: const Size(320, 180),
      isInitialized: true,
    );
    await gate?.future;
  }

  @override
  // Simulate disposal failing before it can finish the base cleanup.
  // ignore: must_call_super
  Future<void> dispose() async {
    disposals++;
    throw StateError('synthetic controller cleanup failure');
  }
}

class _SyntheticOfficialClient extends OfficialIosClient {
  _SyntheticOfficialClient(this.reply, {this.failClose = false});
  final Future<http.StreamedResponse> Function() reply;
  final bool failClose;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => reply();
  @override
  Future<void> closeAndWait({bool timeout = false}) async {
    if (failClose) throw StateError('synthetic cleanup failure');
  }
}
