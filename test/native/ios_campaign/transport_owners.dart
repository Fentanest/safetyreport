// Explicit prepared-profile owners fixture; no sockets or account credentials.
import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/pump_until.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/attachment_cache.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/sunwi_service.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/rating_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var starts = 0;
  late Directory root;
  setUp(() async {
    expect(const bool.fromEnvironment('SR_OFFICIAL_IOS_TEST'), isTrue);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'synthetic',
    });
    FlutterSecureStorage.setMockInitialValues({});
    StandaloneAuthService.invalidateOperations();
    StandaloneAuthService.passwordReaderOverride = () async => 'synthetic';
    StandaloneAuthService.transientRetryDelay = Duration.zero;
    root = Directory(
      Directory.systemTemp.resolveSymbolicLinksSync(),
    ).createTempSync('ios-owners-');
    starts = 0;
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
        throw PlatformException(code: 'cancelled');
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
    debugDefaultTargetPlatformOverride = null;
    root.deleteSync(recursive: true);
    messenger.setMockMethodCallHandler(OfficialIosTransport.channel, null);
    messenger.setMockMethodCallHandler(
      MethodChannel(OfficialIosTransport.events.name),
      null,
    );
  });
  for (final code in [
    'cancelled',
    'interrupted',
    'engine_unavailable',
    'tls',
    'unclassified',
  ]) {
    test(
      'portal relogin preserves typed $code without a second login',
      () async {
        var calls = 0;
        StandaloneAuthService.loginOverride = (_, _) async {
          calls++;
          throw OfficialIosTransportException(code);
        };
        await expectLater(
          StandaloneAuthService.relogin(),
          throwsA(
            isA<OfficialIosTransportException>().having(
              (e) => e.code,
              'code',
              code,
            ),
          ),
        );
        expect(calls, 1);
      },
    );
  }
  test('statistics cancellation cannot become a failed-region retry', () async {
    await expectLater(
      SunwiService.fetchStandalone(),
      throwsA(
        isA<OfficialIosTransportException>().having(
          (e) => e.code,
          'code',
          'cancelled',
        ),
      ),
    );
    expect(
      starts,
      8,
      reason: 'only the existing first batch, no failed-region resend',
    );
  });
  test(
    'prepared iOS profile rejects noncanonical official media before dispatch',
    () {
      for (final value in [
        'https://m.safetyreport.go.kr./fileDown/a',
        'http://www.safetyreport.go.kr/a',
        'https://www.safetyreport.go.kr:444/a',
        'https://user@www.safetyreport.go.kr/a',
        'https://safetyreport.go.kr./a',
      ]) {
        expect(
          () => SafepeopleClientIdentity.requireSupportedUri(Uri.parse(value)),
          throwsA(
            isA<OfficialIosTransportException>().having(
              (e) => e.code,
              'code',
              'invalid_request',
            ),
          ),
        );
      }
      SafepeopleClientIdentity.requireSupportedUri(
        Uri.parse('https://www.safetyreport.go.kr/a'),
      );
      expect(starts, 0);
    },
  );
  testWidgets(
    'leaving photo while headers wait cannot start a late native GET',
    (tester) async {
      try {
        final gate = Completer<String>();
        var reads = 0;
        StandaloneAuthService.passwordReaderOverride = () {
          reads++;
          return gate.future;
        };
        addTearDown(() {
          if (!gate.isCompleted) gate.complete('synthetic');
        });
        FlutterSecureStorage.setMockInitialValues({
          StandaloneAuthService.nativeSessionStorageKey: OfficialSession(
            token: 'synthetic-token',
            username: 'synthetic',
            epoch: '',
            allCookies: true,
            expiresAt: DateTime.now()
                .add(const Duration(hours: 1))
                .millisecondsSinceEpoch,
            cookies: const {
              'JSESSIONID': 'synthetic-session',
              'WMONID': 'synthetic-m',
            },
            memberPhone: '',
          ).encode(),
        });
        final report = Report(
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
          attachedFiles: 'https://m.safetyreport.go.kr/fileDown/synthetic.jpg',
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ReportDetailSheet(report: report)),
          ),
        );
        // 완료 신호: 사진 준비가 세션 비밀번호 읽기에 들어간다.
        await pumpUntil(tester, () => reads > 0, reason: 'photo headers wait');
        expect(reads, greaterThan(0));
        await tester.pumpWidget(const SizedBox());
        gate.complete('synthetic');
        // 부정 단언: 위젯을 닫은 뒤 게이트가 풀려도 늦은 네이티브 GET 이 없다.
        // 마이크로태스크가 흐른 뒤 위젯이 더 그리지 않는 정지 상태에서 확인한다.
        await pumpUntil(
          tester,
          () => !tester.binding.hasScheduledFrame,
          reason: 'photo widget frames quiet after close',
        );
        expect(starts, 0);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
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
  bool hasNetworkImage(WidgetTester tester) => tester
      .widgetList<Image>(find.byType(Image))
      .any((i) {
        var provider = i.image;
        if (provider is ResizeImage) provider = provider.imageProvider;
        return provider is NetworkImage;
      });
  testWidgets(
    'iPhone: bare official host photo starts no native request and no NetworkImage',
    (tester) async {
      try {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReportDetailSheet(
              report: photoReport('https://safetyreport.go.kr/fileDown/a.jpg'),
            ),
          ),
        ),
      );
      // 완료 신호: 사진 준비가 끝나 지원하지 않는 형식 안내가 사진 자리에 나타난다.
      await pumpUntil(
        tester,
        () => find
            .text('이 파일은 아이폰에서 아직 불러올 수 없어요.')
            .evaluate()
            .isNotEmpty,
        reason: 'unsupported photo notice',
      );
      expect(starts, 0);
      expect(hasNetworkImage(tester), isFalse);
      expect(find.text('이 파일은 아이폰에서 아직 불러올 수 없어요.'), findsOneWidget);
      expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
  testWidgets(
    'iPhone: open-in-other-app on the bare official host shows the unsupported notice',
    (tester) async {
      try {
        await tester.pumpWidget(
          ChangeNotifierProvider<ReportProvider>(
            create: (_) => ReportProvider(),
            child: MaterialApp(
              home: Scaffold(
                body: ReportDetailSheet(
                  report: photoReport(
                    'https://safetyreport.go.kr/fileDown/a.jpg',
                  ),
                ),
              ),
            ),
          ),
        );
        final button = find.text('다른 앱으로 열기');
        // 완료 신호: 사진 준비가 끝나 '다른 앱으로 열기' 버튼이 그려진다.
        await pumpUntil(
          tester,
          () => button.evaluate().isNotEmpty,
          reason: 'open-in-other-app button',
        );
        await tester.ensureVisible(button.first);
        await tester.tap(button.first);
        // 완료 신호: 눌린 뒤 같은 안내가 스낵바로 올라온다.
        await pumpUntil(
          tester,
          () => find
              .descendant(
                of: find.byType(SnackBar),
                matching: find.text('이 파일은 아이폰에서 아직 불러올 수 없어요.'),
              )
              .evaluate()
              .isNotEmpty,
          reason: 'unsupported photo snackbar',
        );
        expect(starts, 0);
        // 아이콘 아래 안내(인라인)와 별개로 눌린 뒤 스낵바에 같은 안내가 보인다.
        expect(find.byType(SnackBar), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(SnackBar),
            matching: find.text('이 파일은 아이폰에서 아직 불러올 수 없어요.'),
          ),
          findsOneWidget,
        );
        expect(find.text('파일을 열지 못했습니다. 다시 시도해 주세요.'), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
  testWidgets('iPhone: www and m photos are not rejected as unsupported', (
    tester,
  ) async {
    try {
    for (final host in ['www.safetyreport.go.kr', 'm.safetyreport.go.kr']) {
      SafepeopleClientIdentity.requireSupportedUri(
        Uri.https(host, '/fileDown/a.jpg'),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReportDetailSheet(
              report: photoReport('https://$host/fileDown/a.jpg'),
            ),
          ),
        ),
      );
      // 완료 신호: 사진 준비(헤더)가 끝나 로딩 표시가 사라진다.
      await pumpUntil(
        tester,
        () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
        reason: 'photo headers ready ($host)',
      );
      expect(find.text('이 파일은 아이폰에서 아직 불러올 수 없어요.'), findsNothing);
      expect(hasNetworkImage(tester), isFalse, reason: host);
      await tester.pumpWidget(const SizedBox());
    }
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
  test('Android: bare official host is unchanged (no iPhone rejection)', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final uri = Uri.https('safetyreport.go.kr', '/fileDown/a.jpg');
    SafepeopleClientIdentity.requireSupportedUri(uri);
    expect(await SafepeopleApiService.officialFileHeaders(uri), isNull);
  });
  test('optimizer cancellation never becomes another detail attempt', () async {
    var calls = 0;
    await expectLater(
      DbOptimize.fetchEnvelope(
        'synthetic',
        attempts: 3,
        interval: Duration.zero,
        fetchFn: (_) async {
          calls++;
          throw const OfficialIosTransportException('cancelled');
        },
      ),
      throwsA(isA<OfficialIosTransportException>()),
    );
    expect(calls, 1);
  });
  test('public score and warmup preserve transport cancellation', () async {
    var calls = 0;
    StandaloneApiService.httpClientFactoryForTest = () => MockClient((_) async {
      calls++;
      throw const OfficialIosTransportException('cancelled');
    });
    await expectLater(
      StandaloneApiService.fetchSatisfaction('synthetic', '01011111111'),
      throwsA(isA<OfficialIosTransportException>()),
    );
    expect(calls, 1);
    await expectLater(
      StandaloneApiService.warmUpSatisfaction(),
      throwsA(isA<OfficialIosTransportException>()),
    );
    expect(calls, 2);
  });
  test(
    'rating batch cancellation stops before retry and before next report',
    () async {
      final report = Report(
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
      );
      var calls = 0, posts = 0;
      await expectLater(
        RatingService.submitStandaloneForTest(
          [report, report],
          5,
          '',
          lookup: (_) async {
            calls++;
            throw const OfficialIosTransportException('cancelled');
          },
          post: (_, _, _) async {
            posts++;
          },
        ),
        throwsA(isA<OfficialIosTransportException>()),
      );
      expect(calls, 1);
      expect(posts, 0);
    },
  );
  for (final native in [false, true]) {
    test(
      'attachment ${native ? 'native' : 'Dart'} timeout retains one typed result',
      () async {
        await expectLater(
          AttachmentCache.fetch(
            root: root,
            uri: Uri.parse('https://www.safetyreport.go.kr/synthetic.jpg'),
            scope: 'synthetic',
            isCancelled: () => false,
            clientFactory: () => MockClient((_) async {
              if (native) throw const OfficialIosTransportException('timeout');
              throw TimeoutException('synthetic timer');
            }),
          ),
          throwsA(
            isA<OfficialIosTransportException>().having(
              (e) => e.code,
              'code',
              'timeout',
            ),
          ),
        );
      },
    );
  }
}
