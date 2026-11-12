import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// Test-only adapter from the existing path_provider dependency.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:open_filex/open_filex.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';
import 'package:video_player/video_player.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

class _Provider extends ReportProvider {
  _Provider(this.mode);
  final AppMode mode;
  @override
  AppMode get appMode => mode;
}

class _Controller extends VideoPlayerController {
  _Controller(super.url, this.fail) : super.networkUrl();
  final bool fail;
  @override
  Future<void> initialize() async {
    if (fail) throw PlatformException(code: 'synthetic', message: dataSource);
  }
}

Uri _video(int i) =>
    Uri.https('m.safetyreport.go.kr', '/fileDown/synthetic/$i.mp4');
String _token(int round, int i) =>
    base64Url.encode(utf8.encode('synthetic-$round-$i'));
Report _report() => Report(
  id: 'SYN1',
  reportNumber: '',
  name: '합성 동영상',
  date: DateTime.now().toIso8601String(),
  responseDate: '',
  agency: '',
  manager: '',
  status: '',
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
  attachedFiles: '${_video(0)}\n${_video(1)}',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<Uri> created;
  late List<Map<String, String>> headers;
  late List<String> logs;
  late DebugPrintCallback previousPrint;
  late Directory temp;
  late PathProviderPlatform previousPaths;
  late DateTime now;
  var details = 0;
  var supplementVideos = false;
  var status = 200;
  var failPlayback = false;
  Completer<void>? holdDetail;

  setUp(() {
    details = 0;
    supplementVideos = false;
    status = 200;
    failPlayback = false;
    holdDetail = null;
    now = DateTime.now();
    created = [];
    headers = [];
    logs = [];
    previousPrint = debugPrint;
    // PrivateFiles rejects symlink ancestors; /var on macOS aliases /private/var.
    temp = Directory(
      Directory.systemTemp
          .createTempSync('video-widget-')
          .resolveSymbolicLinksSync(),
    );
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(temp.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'synthetic',
      AppPrefsKeys.secureStorageV10Migrated: true,
    });
    FlutterSecureStorage.setMockInitialValues({
      AppPrefsKeys.standalonePassword: 'synthetic',
      StandaloneAuthService.nativeSessionStorageKey: OfficialSession(
        token: _token(0, 0),
        username: 'synthetic',
        epoch: '',
        expiresAt: now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
        allCookies: true,
        cookies: {'synthetic': _token(0, 1)},
      ).encode(),
    });
    StandaloneAuthService.invalidateOperations();
    SafepeopleApiService.resetForTest();
    SafepeopleApiService.nowForTest = () => now;
    SafepeopleApiService.sleepForTest = (delay) async {
      now = now.add(delay);
    };
    SafepeopleApiService.httpClientFactoryForTest = () => MockClient((
      request,
    ) async {
      expect(request.url.path, '/api/singo/mySingoDetail');
      details++;
      await holdDetail?.future;
      return http.Response(
        jsonEncode({
          'head': {'result_code': '$status'},
          'body': {
            'resCd': '0',
            'singoList': {
              'cNo': 'SYN1',
              'cFilesArr': supplementVideos ? ['0.mp4'] : ['1.mp4', '0.mp4'],
              'urlRfilesArr': supplementVideos
                  ? [_video(0).path]
                  : [_video(0).path, _video(1).path],
              'tokens': supplementVideos
                  ? _token(details, 0)
                  : '${_token(details, 0)}|${_token(details, 1)}',
            },
            'answerList': [],
            'splmntList': [
              if (supplementVideos)
                {
                  'splmntDmndNo': 1,
                  'splmntCFilesArr': ['1.mp4'],
                  'splmntUrlRfilesArr': [_video(1).path],
                  'splmntTokens': _token(details, 1),
                },
            ],
          },
        }),
        status,
      );
    });
    ReportDetailSheet.resetVideoLoadQueue();
    ReportDetailSheet.videoWithHeadersControllerFactory = (uri, value) {
      created.add(uri);
      headers.add(value);
      return _Controller(uri, failPlayback);
    };
  });

  tearDown(() {
    debugPrint = previousPrint;
    SafepeopleApiService.httpClientFactoryForTest = null;
    SafepeopleApiService.nowForTest = null;
    SafepeopleApiService.sleepForTest = null;
    ReportDetailSheet.externalClientFactoryForTest = null;
    ReportDetailSheet.externalFileOpener = OpenFilex.open;
    ReportDetailSheet.videoWithHeadersControllerFactory = (url, headers) =>
        VideoPlayerController.networkUrl(url, httpHeaders: headers);
    PathProviderPlatform.instance = previousPaths;
    temp.deleteSync(recursive: true);
  });

  Future<void> show(
    WidgetTester tester, {
    AppMode mode = AppMode.standalone,
    bool supplement = false,
  }) async {
    supplementVideos = supplement;
    SafepeopleClientIdentity.setDeviceForTest('30', 'synthetic');
    previousPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) logs.add(message);
    };
    ReportDetailSheet.resetVideoLoadQueue();
    tester.view.physicalSize = const Size(500, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final provider = _Provider(mode);
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: MaterialApp(
          home: Scaffold(
            body: ReportDetailSheet(
              report: supplement
                  ? _report().copyWith(
                      attachedFiles: '${_video(0)}',
                      supplementFiles: '${_video(1)}',
                    )
                  : _report(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 150));
    }
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    debugPrint = previousPrint;
  }

  testWidgets('보완 동영상은 보완 묶음의 토큰으로 열고 원본 아래에 보인다', (tester) async {
    await show(tester, supplement: true);
    expect(find.text('보완 때 추가한 자료'), findsOneWidget);
    expect(details, 1);
    expect(created, hasLength(2));
    final supplement = created.singleWhere((u) => u.path == _video(1).path);
    expect(supplement.queryParameters['token'], _token(1, 1));
    final original = created.singleWhere((u) => u.path == _video(0).path);
    expect(original.queryParameters['token'], _token(1, 0));
    await close(tester);
  });

  testWidgets(
    'two inline videos use one fresh detail and existing file headers',
    (tester) async {
      await show(tester);
      expect(details, 1);
      expect(created, hasLength(2));
      for (var i = 0; i < 2; i++) {
        expect(created[i].queryParameters['token'], _token(1, i));
        expect(headers[i]['User-Agent'], 'TECH_REAL');
        expect(headers[i]['Cookie'], isNotEmpty);
        expect(headers[i].containsKey('Authorization'), isFalse);
        expect(logs.join().contains(_token(1, i)), isFalse);
      }
      expect(find.byType(VideoPlayer), findsNWidgets(2));
      await close(tester);
    },
  );

  for (final error in [403, 429]) {
    testWidgets(
      'detail $error shows retry without auto loops; retry refetches',
      (tester) async {
        status = error;
        await show(tester);
        expect(details, 1);
        expect(created, isEmpty);
        expect(find.text('동영상을 불러오지 못했습니다'), findsNWidgets(2));
        await tester.pump(const Duration(seconds: 30));
        expect(details, 1);
        status = 200;
        await tester.tap(find.text('재시도').first);
        await tester.pumpAndSettle();
        expect(details, 2);
        expect(created.single.queryParameters['token'], _token(2, 0));
        await close(tester);
      },
    );
  }

  testWidgets(
    'playback error hides credential URL and retry refreshes cached tokens',
    (tester) async {
      failPlayback = true;
      await show(tester);
      expect(details, 1);
      expect(find.text('동영상을 불러오지 못했습니다'), findsNWidgets(2));
      expect(logs.join().contains(_token(1, 0)), isFalse);
      failPlayback = false;
      await tester.tap(find.text('재시도').first);
      await tester.pumpAndSettle();
      expect(details, 2);
      expect(created.last.queryParameters['token'], _token(2, 0));
      await close(tester);
    },
  );

  testWidgets('closing sheet during detail request creates no controller', (
    tester,
  ) async {
    holdDetail = Completer<void>();
    await show(tester);
    expect(details, 1);
    await close(tester);
    holdDetail!.complete();
    await tester.pumpAndSettle();
    expect(created, isEmpty);
    expect(details, 1);
  });

  testWidgets('Client mode never calls official video token API', (
    tester,
  ) async {
    await show(tester, mode: AppMode.server);
    expect(details, 0);
    expect(created, hasLength(2));
    expect(created.every((uri) => !uri.hasQuery), isTrue);
    await close(tester);
  });

  testWidgets(
    'external open downloads same token URL and keeps credentials off disk and errors',
    (tester) async {
      final downloads = <Uri>[];
      final downloadHeaders = <Map<String, String>>[];
      var failDownload = false;
      ReportDetailSheet.externalClientFactoryForTest = () => MockClient((
        request,
      ) async {
        downloads.add(request.url);
        downloadHeaders.add(request.headers);
        if (failDownload) throw http.ClientException(request.url.toString());
        return http.Response.bytes([0, 1, 2, 3], 200);
      });
      String? opened;
      ReportDetailSheet.externalFileOpener = (path) async {
        opened = path;
        return OpenResult(type: ResultType.done, message: 'done');
      };
      await show(tester);
      await tester.ensureVisible(find.text('다른 앱으로 열기').first);
      await tester.pumpAndSettle();
      const failedText = '파일을 열지 못했습니다. 다시 시도해 주세요.';
      Future<void> tapExternal(bool Function() done) async {
        await tester.tap(find.text('다른 앱으로 열기').first);
        // 세션 mock은 fake async, 파일 캐시는 실제 I/O: 두 실행 영역을 모두 진행한다.
        // 고정 횟수(300ms)만 기다리면 CI 부하에서 파일 쓰기가 끝나기 전에 단언했다 — 끝날 때까지(최대 약 5초) 진행한다.
        for (var i = 0; i < 500 && !done(); i++) {
          await tester.pump();
          await tester.runAsync(
            () async => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
        }
      }

      await tapExternal(() => opened != null);
      await tester.pumpAndSettle();
      expect(downloads, hasLength(1), reason: 'download started');
      expect(opened, isNotNull);
      expect(downloads.single, created.first);
      expect(downloadHeaders.single['Cookie'], headers.first['Cookie']);
      expect(details, 1);
      for (final entity in temp.listSync(recursive: true).whereType<File>()) {
        final bytes = entity.readAsBytesSync();
        expect(
          utf8.decode(bytes, allowMalformed: true).contains(_token(1, 0)),
          isFalse,
        );
      }
      failDownload = true;
      await tapExternal(() => find.text(failedText).evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(find.text(failedText), findsOneWidget);
      expect(logs.join().contains(_token(1, 0)), isFalse);
      failDownload = false;
      opened = null;
      await tapExternal(() => opened != null);
      await tester.pumpAndSettle();
      expect(details, 2);
      expect(downloads.last.queryParameters['token'], _token(2, 0));
      await close(tester);
    },
  );
}
