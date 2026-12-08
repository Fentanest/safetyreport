import 'package:safetyreport/theme/sr_colors.dart' show srSnackError;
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

import '../support/pump_until.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

class _ObservedSnackBarMessenger extends ScaffoldMessenger {
  const _ObservedSnackBarMessenger({
    required this.onSnackBar,
    required super.child,
  });

  final ValueChanged<SnackBar> onSnackBar;

  @override
  ScaffoldMessengerState createState() => _ObservedSnackBarMessengerState();
}

class _ObservedSnackBarMessengerState extends ScaffoldMessengerState {
  @override
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason> showSnackBar(
    SnackBar snackBar, {
    AnimationStyle? snackBarAnimationStyle,
  }) {
    final controller = super.showSnackBar(
      snackBar,
      snackBarAnimationStyle: snackBarAnimationStyle,
    );
    (widget as _ObservedSnackBarMessenger).onSnackBar(snackBar);
    return controller;
  }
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
    ValueChanged<SnackBar>? onSnackBar,
    FutureOr<bool> Function()? ready,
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
          builder: onSnackBar == null
              ? null
              : (_, child) => _ObservedSnackBarMessenger(
                  onSnackBar: onSnackBar,
                  child: child!,
                ),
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
    // 스크롤이 멈춘 뒤 대기열에 들어간 동영상 불러오기가 끝나고,
    // 컨트롤러(또는 실패 안내)가 실제로 화면에 붙을 때까지 기다린다.
    await pumpUntil(
      tester,
      ready ??
          () =>
              created.length == 2 &&
              find.byType(VideoPlayer).evaluate().length == 2,
      reason: 'detail video load settled',
    );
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
        await show(
          tester,
          ready: () =>
              find.text('동영상을 불러오지 못했습니다').evaluate().length == 2,
        );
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
      await show(
        tester,
        ready: () => find.text('동영상을 불러오지 못했습니다').evaluate().length == 2,
      );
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
    await show(tester, ready: () => details == 1);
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
      const downloadedBytes = [0, 1, 2, 3];
      const failedText = '파일을 열지 못했습니다. 다시 시도해 주세요.';
      final downloads = <Uri>[];
      final downloadHeaders = <Map<String, String>>[];
      final opened = <String>[];
      late Completer<bool> finished;
      var failDownload = false;
      void completeExternalOpen() {
        if (!finished.isCompleted) finished.complete(true);
      }

      ReportDetailSheet.externalClientFactoryForTest = () => MockClient((
        request,
      ) async {
        downloads.add(request.url);
        downloadHeaders.add(request.headers);
        if (failDownload) throw http.ClientException(request.url.toString());
        return http.Response.bytes(downloadedBytes, 200);
      });
      ReportDetailSheet.externalFileOpener = (path) async {
        opened.add(path);
        completeExternalOpen();
        return OpenResult(type: ResultType.done, message: 'done');
      };
      await show(
        tester,
        onSnackBar: (snackBar) {
          if (snackBar.backgroundColor == srSnackError) {
            completeExternalOpen();
          }
        },
      );
      final openButton = find.text('다른 앱으로 열기').first;
      await tester.ensureVisible(openButton);
      await tester.pumpAndSettle();
      Future<void> tapExternal(String attempt) async {
        finished = Completer<bool>();
        await tester.tap(openButton);
        final completed = await tester.runAsync(() async {
          // 실제 파일 I/O를 기다리면서 위젯 영역의 세션과 UI 콜백도 진행한다.
          var waiting = true;
          final outcome = finished.future
              .timeout(const Duration(seconds: 30), onTimeout: () => false)
              .then((completed) {
                waiting = false;
                return completed;
              });
          while (waiting) {
            await tester.pump();
            if (waiting) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
          }
          return outcome;
        });
        expect(
          completed,
          isTrue,
          reason: '$attempt did not call the opener or show the error SnackBar',
        );
        await tester.pumpAndSettle();
      }

      void expectNoCredentials(String value) {
        for (final credential in [_token(0, 1), _token(1, 0), _token(2, 0)]) {
          expect(value.contains(credential), isFalse);
        }
      }

      await tapExternal('initial external open');
      expect(downloads, hasLength(1));
      expect(opened, hasLength(1));
      expect(File(opened.single).readAsBytesSync(), downloadedBytes);
      expect(downloads.single, created.first);
      expect(downloadHeaders.single, headers.first);
      expect(details, 1);
      failDownload = true;
      await tapExternal('failed external download');
      expect(downloads, hasLength(2));
      expect(opened, hasLength(1));
      expect(find.text(failedText), findsOneWidget);
      expectNoCredentials(tester.widget<Text>(find.text(failedText)).data!);
      expectNoCredentials(logs.join());

      failDownload = false;
      await tapExternal('external open retry');
      expect(downloads, hasLength(3));
      expect(opened, hasLength(2));
      expect(File(opened.last).readAsBytesSync(), downloadedBytes);
      expect(details, 2);
      expect(downloads.last.queryParameters['token'], _token(2, 0));
      expect(downloadHeaders.last, headers.first);
      for (final entity in temp.listSync(recursive: true).whereType<File>()) {
        expectNoCredentials(entity.path);
        expectNoCredentials(
          utf8.decode(entity.readAsBytesSync(), allowMalformed: true),
        );
      }
      await close(tester);
    },
  );
}
