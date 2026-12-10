// Reproduces the same-session path through the dashboard's Settings button.
// SQLite, exchange, refresh, guide and runner are real. Only host I/O is faked.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart'
    show FlutterSecureStorage;
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:kakao_flutter_sdk_auth/src/pigeon/auth_messages.g.dart' as auth;
// ignore: depend_on_referenced_packages
import 'package:kakao_flutter_sdk_common/src/pigeon/common_messages.g.dart'
    as common;
import 'package:kakao_flutter_sdk_user/kakao_flutter_sdk_user.dart' as kakao;
import 'package:package_info_plus/package_info_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/rebuild/standalone_rebuild_runner.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/community_rebuild_screen.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/local_owner_confirmation.dart';
import 'package:safetyreport/widgets/sr_app_bar_actions.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'kakao_owner.dart';

final restoreGuide = find.byType(StandaloneRebuildGuideScreen);
final restoreHome = find.byType(MainNavigationScreen);
final restoreConfirm = find.byKey(const Key('rebuildGuideConfirm'));
final restoreSettings = find.byType(SettingsScreen);

class RestoreFixtureGate extends CommunityGate {
  RestoreFixtureGate({this.shared = false}) : super(configStatus: () => 'ok');
  final bool shared;
  int backgroundPersists = 0;
  int freshRequests = 0;

  @override
  bool get canEnter => shared;
  @override
  bool get canBrowse => true;
  @override
  bool get isChecked => true;
  @override
  Future<GateState> refreshNow({bool silent = false}) async => state;
  @override
  Future<GateState> requireFresh({
    Duration maxAge = const Duration(seconds: 60),
  }) async {
    freshRequests++;
    return state;
  }

  @override
  Future<void> persistForBackground() async {
    backgroundPersists++;
  }

  @override
  void startPolling() {}
}

class RestoreFixtureProvider extends ReportProvider {
  int refreshes = 0;

  /// 제품 시작 완료 신호. `onGatePassed()` 가 호출되어 실제로 끝난 횟수다.
  /// 복원 뒤 제품이 시작을 다시 실행하면 1 보다 커지므로, 호출부의 `== 1`
  /// 단언이 재실행을 놓치지 않는다.
  int gatePassedCompletions = 0;

  @override
  Future<void> refreshAll() async {
    await super.refreshAll();
    refreshes++;
  }

  @override
  Future<void> onGatePassed() async {
    await super.onGatePassed();
    gatePassedCompletions++;
  }
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

class RestoreFixtureKakaoTransport implements kakao.KakaoHttpClient {
  int ownerReads = 0;

  @override
  Future<kakao.KakaoResponse> post(
    String path, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    Map<String, dynamic>? headers,
  }) async {
    expectSync(path, '/oauth/token');
    return kakao.KakaoResponse(
      statusCode: 200,
      data: {
        'access_token': 'synthetic-token',
        'expires_in': 3600,
        'token_type': 'bearer',
      },
      headers: {},
    );
  }

  @override
  Never noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected Kakao transport method');
}

// The owner lookup uses a separate HTTP client pinned to the login token.
// Mock its I/O without changing the SDK or the Settings route's owner issuer.
class _OwnerHttpOverrides extends HttpOverrides {
  _OwnerHttpOverrides(this.transport);
  final RestoreFixtureKakaoTransport transport;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _OwnerHttpClient(() => transport.ownerReads++);
}

class _OwnerHttpClient extends Fake implements HttpClient {
  _OwnerHttpClient(this.onOwnerRead);
  final void Function() onOwnerRead;

  @override
  Duration idleTimeout = Duration.zero;
  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    if (method != 'GET' ||
        url.host != 'kapi.kakao.com' ||
        url.path != '/v2/user/me') {
      throw const SocketException('Unexpected HTTP request in restore test');
    }
    onOwnerRead();
    return _OwnerHttpRequest();
  }

  @override
  void close({bool force = false}) {}
}

class _OwnerHttpHeaders extends Fake implements HttpHeaders {
  final _values = <String, List<String>>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = ['$value'];
  }

  @override
  void forEach(void Function(String, List<String>) action) =>
      _values.forEach(action);

  @override
  String? value(String name) => _values[name.toLowerCase()]?.single;
}

class _OwnerHttpRequest extends Fake implements HttpClientRequest {
  @override
  final headers = _OwnerHttpHeaders();
  @override
  bool followRedirects = false;
  @override
  int maxRedirects = 0;
  @override
  bool persistentConnection = false;

  @override
  Future<HttpClientResponse> close() async {
    expectSync(headers.value('authorization'), 'Bearer synthetic-token');
    return _OwnerHttpResponse();
  }
}

class _OwnerHttpResponse extends StreamView<List<int>>
    implements HttpClientResponse {
  _OwnerHttpResponse()
    : super(Stream.value(utf8.encode('{"id":$testKakaoId}')));

  @override
  final headers = _OwnerHttpHeaders()..set('content-type', 'application/json');
  @override
  int get statusCode => 200;
  @override
  String get reasonPhrase => 'OK';
  @override
  bool get isRedirect => false;
  @override
  List<RedirectInfo> get redirects => const [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void _mockKakaoNative(TestDefaultBinaryMessenger messenger) {
  void setChannel(
    String name,
    MessageCodec<Object?> codec,
    List<Object?> reply,
  ) {
    final channel = BasicMessageChannel<Object?>(name, codec);
    messenger.setMockDecodedMessageHandler(channel, (_) async => reply);
    addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
  }

  const commonPrefix =
      'dev.flutter.pigeon.kakao_flutter_sdk_common.CommonHostApi.';
  setChannel(
    '${commonPrefix}getPlatformData',
    common.CommonHostApi.pigeonChannelCodec,
    [
      common.PlatformData(
        platformId: Uint8List(0),
        origin: 'widget-test',
        kaHeader: 'widget-test',
        appVer: '1',
        packageName: 'test',
      ),
    ],
  );
  setChannel(
    '${commonPrefix}isKakaoTalkAvailable',
    common.CommonHostApi.pigeonChannelCodec,
    [true],
  );
  setChannel(
    'dev.flutter.pigeon.kakao_flutter_sdk_auth.AuthHostApi.authorizeWithKakaoTalk',
    auth.AuthHostApi.pigeonChannelCodec,
    ['kakaooffline-widget-test://oauth?code=synthetic-code'],
  );
}

Future<void> waitForRestoreWidget(
  WidgetTester tester,
  bool Function() ready,
  String stage, {
  int loops = 600,
}) async {
  for (var i = 0; i < loops; i++) {
    if (ready()) return;
    // 복원은 FakeAsync zone 안에서 SQLite FFI isolate·파일 I/O 를 순차로 수백 번
    // await 한다. 그 완료는 실 event loop 를 거쳐서만 오므로, 위젯 전체 재렌더와
    // 가짜 시계 100ms 전진(pump)을 기다리지 말고 먼저 여러 홉을 배출한다.
    // 한 홉은 runAsync(실 시간 1ms) + idle(가짜 microtask 배출)로 진행된다.
    for (var hop = 0; hop < 20; hop++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.idle();
      if (ready()) return;
    }
    await tester.pump(const Duration(milliseconds: 100));
  }
  fail('Timed out at $stage');
}

Future<void> settleRestoreWidgets(
  WidgetTester tester, {
  int frames = 25,
}) async {
  for (var i = 0; i < frames; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Report _report() => Report(
  id: 'restore-fixture',
  reportNumber: 'FIXTURE-ONLY',
  name: '합성 신고',
  date: '2026-09-01',
  responseDate: '2026-09-10',
  agency: '',
  manager: '',
  status: '수용',
  result: '수용',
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

class RestoreWidgetFixture<T extends StandaloneRebuildRunner> {
  RestoreWidgetFixture(this.tester, {required this.runner, bool shared = false})
    : gate = RestoreFixtureGate(shared: shared);
  final WidgetTester tester;
  final RestoreFixtureGate gate;
  String? backupPath;
  final T runner;
  late final String root;
  RestoreFixtureProvider? _provider;
  RestoreFixtureProvider get provider => _provider!;
  late final CommunityStore store;
  int listCalls = 0;
  int detailCalls = 0;
  int _pendingRestores = 0;

  Future<void> launch({
    int? backupVersion,
    bool foreign = false,
    bool guideAtStart = false,
  }) async {
    expect(
      const String.fromEnvironment('KAKAO_NATIVE_APP_KEY'),
      'offline-widget-test',
      reason: 'Use the synthetic SDK test define',
    );
    root = Directory.systemTemp.createTempSync('restore-after-backup-').path;
    final previousPaths = PathProviderPlatform.instance;
    final previousRunner = StandaloneRebuildRunner.instance;
    final previousBlocks = SyncEngine.rebuildBlocks;
    final previousList = StandaloneApiService.listForTest;
    final previousDetail = StandaloneApiService.detailForTest;
    final previousStore = SyncEngine.openCommunityStoreForTest;
    StandaloneRebuildRunner.instance = runner;
    PathProviderPlatform.instance = _Paths(root);
    addTearDown(() {
      SyncEngine.rebuildBlocks = previousBlocks;
      SyncEngine.openCommunityStoreForTest = previousStore;
      StandaloneApiService.listForTest = previousList;
      StandaloneApiService.detailForTest = previousDetail;
      StandaloneRebuildRunner.instance = previousRunner;
      PathProviderPlatform.instance = previousPaths;
      StandaloneAuthService.stopKeepAlive();
      runner.dispose();
      gate.dispose();
      _provider?.dispose();
      DbOptimize.resetForTest();
      Directory(root).deleteSync(recursive: true);
    });
    SyncEngine.rebuildBlocks = () async =>
        rebuildAppliesOnDevice(provider) &&
        await standaloneRebuild(store, provider).required();
    SyncEngine.openCommunityStoreForTest = () async => store;
    StandaloneApiService.listForTest = (_, _) async {
      listCalls++;
      // End the test's rebuild at its first request boundary.
      SyncEngine.stop();
      return {'totalCnt': 0, 'result': <Object>[]};
    };
    StandaloneApiService.detailForTest = (_) async {
      detailCalls++;
      throw StateError('The boundary test must stop at the first list query');
    };
    final previousAsyncPrefs = SharedPreferencesAsyncPlatform.instance;
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.withData({});
    addTearDown(
      () => SharedPreferencesAsyncPlatform.instance = previousAsyncPrefs,
    );
    FlutterSecureStorage.setMockInitialValues({
      StandaloneAuthService.sessionStorageKey: OfficialSession(
        token: 'synthetic-official-token',
        username: 'fixture-account',
        epoch: 'fixture-epoch',
        cookies: const {'JSESSIONID': 'fixture-session'},
      ).encode(),
    });
    PackageInfo.setMockInitialValues(
      appName: 'safetyreport',
      packageName: 'test',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const permissions = MethodChannel(
      'com.fentanest.mysafetyreport/permissions',
    );
    messenger.setMockMethodCallHandler(permissions, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(permissions, null));
    _mockKakaoNative(messenger);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'fixture-account',
      'official_session_epoch': 'fixture-epoch',
    });
    await tester.binding.setSurfaceSize(const Size(900, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final setupFailure = await tester.runAsync(() async {
      try {
        await databaseFactory.setDatabasesPath('$root/db');
        if (backupVersion != null) {
          await _makeBackup(version: backupVersion, foreign: foreign);
        }
        _provider = RestoreFixtureProvider();
        await provider.init();
        final live = await LocalDbService.db;
        await stampOwner(live);
        if (guideAtStart) {
          await live.insert('sync_meta', {
            'key': LocalDbService.legacyResetMetaKey,
            'value': '{"reset":"fixture"}',
          });
        }
        store = await CommunityStore.open(
          path: '$root/db/$communityStoreFileName',
          scopeRoot: '$root/scope',
          factory: databaseFactoryFfi,
        );
        return null;
      } catch (error, stack) {
        return (error, stack);
      }
    });
    if (setupFailure != null) {
      Error.throwWithStackTrace(setupFailure.$1, setupFailure.$2);
    }
    await mount();
    await waitForRestoreWidget(
      tester,
      () => (guideAtStart ? restoreGuide : restoreHome).evaluate().isNotEmpty,
      'initial home or guide',
    );
  }

  Future<void> mount({Widget? home}) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
        ],
        child: home == null
            ? const SafetyReportApp()
            : MaterialApp(
                theme: AppTheme.light(),
                home: StandaloneRebuildGate(home: home, runner: runner),
              ),
      ),
    );
  }

  Future<void> _makeBackup({
    required int version,
    required bool foreign,
  }) async {
    final live = await LocalDbService.db;
    await stampOwner(live, owner: foreign ? '910002' : testKakaoId);
    final raw = prepareRawDetail({
      'result': {'C_NO': 1, 'C_A_CONTENTS': '합성'},
      'resultCode': '0000',
    });
    await LocalDbService.upsertReport(
      _report(),
      'traffic',
      '자동차·교통위반-신호위반',
      rawDetail: version == 17
          ? null
          : RawDetailUpsert(
              zlib: compressRawDetail(raw.canonical),
              sha256: raw.sha256,
              size: raw.canonical.length,
              fetchedAt: '2026-10-17T12:00:00.000Z',
              source: 'crawl',
            ),
    );
    if (version == 17) {
      await live.execute(
        'DROP VIEW IF EXISTS ${LocalDbService.effectiveReportsView}',
      );
      await live.execute('DROP TABLE report_detail_raw');
      await live.setVersion(17);
    }
    backupPath = '$root/fixture.db';
    await LocalDbService.exportBackup(backupPath!);
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
  }

  Future<void> openSettings() async {
    await tester.tap(find.byKey(SettingsActionButton.defaultKey).hitTestable());
    await waitForRestoreWidget(
      tester,
      () => restoreSettings.evaluate().isNotEmpty,
      'dashboard Settings route',
    );
  }

  Future<void> tapSettings(String label) async {
    final target = find.descendant(
      of: restoreSettings,
      matching: find.text(label),
    );
    await waitForRestoreWidget(
      tester,
      () => target.evaluate().isNotEmpty,
      label,
    );
    await tester.ensureVisible(target);
    await tester.tap(target);
  }

  /// Opens the real owner verification dialog on the currently mounted
  /// SettingsScreen for [backupPath] and returns the pending verification future.
  Future<Future<ImportOwnerTicket?>> openRestoreVerification() async {
    final path = backupPath!;
    final settingsElement = tester.element(restoreSettings);
    final verification = DirectKakaoOwner.instance.verifyForImport(
      purpose: ImportPurpose.backupRestore,
      sourcePath: path,
      interaction: localOwnerInteraction(settingsElement),
      current: () => settingsElement.mounted,
      databaseScope: LocalDbService.ownerConfirmationScope,
    );
    final method = find.widgetWithText(TextButton, '카카오톡으로 로그인').hitTestable();
    await waitForRestoreWidget(
      tester,
      () => method.evaluate().isNotEmpty,
      'owner login method ready',
    );
    return verification;
  }

  Future<ImportOwnerTicket> _acceptRestoreVerification() async {
    final verification = await openRestoreVerification();
    final method = find.widgetWithText(TextButton, '카카오톡으로 로그인').hitTestable();
    await tester.tap(method);
    final owner = find
        .widgetWithText(FilledButton, '이 계정 연결하기')
        .hitTestable();
    await waitForRestoreWidget(
      tester,
      () => owner.evaluate().isNotEmpty,
      'owner confirmation ready',
    );
    await tester.tap(owner);
    final ticket = await completeIo(
      () => verification,
      'owner verification ticket',
    );
    expect(ticket, isNotNull, reason: 'owner verification must issue a ticket');
    return ticket!;
  }

  /// Runs real owner verification while SettingsScreen is open, then starts
  /// `LocalDbService.replaceFromBackupFiles([backupPath], ticket: ticket)` and
  /// `provider.refreshAll()`. Returns a future resolving to null on success or
  /// the thrown error on failure, without awaiting completion before returning
  /// so race probes can pause mid-exchange.
  Future<Future<Object?>> startBackupRestore() async {
    final path = backupPath!;
    final ticket = await _acceptRestoreVerification();
    _pendingRestores++;
    Future<Object?> run() async {
      try {
        await LocalDbService.replaceFromBackupFiles([path], ticket: ticket);
        if (restoreSettings.evaluate().isNotEmpty) {
          await provider.refreshAll();
        }
        return null;
      } catch (error) {
        return error;
      } finally {
        _pendingRestores--;
      }
    }

    return run();
  }

  Future<void> runBackupRestore({required bool success}) async {
    final pending = await startBackupRestore();
    final error = await completeIo(() => pending, 'backup restore completion');
    if (success) {
      if (error != null) {
        fail('Unexpected restore failure: $error');
      }
    } else {
      expect(error, isNotNull, reason: 'expected backup restore rejection');
    }
  }

  Future<void> confirmFileAction(String label) async {
    await tester.tap(find.widgetWithText(FilledButton, label));
    final method = find.widgetWithText(TextButton, '카카오톡으로 로그인').hitTestable();
    await waitForRestoreWidget(
      tester,
      () => method.evaluate().isNotEmpty,
      'owner login method ready',
    );
    await tester.tap(method);
    final owner = find
        .widgetWithText(FilledButton, '이 계정 연결하기')
        .hitTestable();
    await waitForRestoreWidget(
      tester,
      () => owner.evaluate().isNotEmpty,
      'owner confirmation ready',
    );
    await tester.tap(owner);
  }

  Future<void> closeSettings() async {
    await tester.pageBack();
    await waitForRestoreWidget(
      tester,
      () => restoreSettings.evaluate().isEmpty,
      'settings back',
    );
  }

  Future<Result> completeIo<Result>(
    Future<Result> Function() task,
    String stage,
  ) async {
    var done = false;
    final result = task().whenComplete(() => done = true)..ignore();
    await waitForRestoreWidget(tester, () => done, stage);
    return result;
  }

  Future<String> dataset() =>
      completeIo(store.localDatasetId, 'read restored dataset');

  Future<int?> reports() => completeIo(
    () async => (await LocalDbService.personalDbFacts()).reports,
    'read restored report count',
  );

  Future<bool> required() => completeIo(
    () => standaloneRebuild(store, provider).required(),
    'read rebuild requirement',
  );

  void noRequest() {
    expect(runner.isExecuting, isFalse);
    expect(listCalls, 0);
    expect(detailCalls, 0);
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    StandaloneAuthService.stopKeepAlive();
    DbOptimize.startAllowed = () => false;
    DbOptimize.requestStop();
    await waitForRestoreWidget(
      tester,
      () => !LocalDbService.hasBackgroundWork && _pendingRestores == 0,
      'background work cleanup',
    );
    await settleRestoreWidgets(tester);
    await completeIo(() async {
      await LocalDbService.closeDb();
      await CommunityStore.closeForTest(store.path);
    }, 'database connection cleanup');
  }
}

RestoreFixtureKakaoTransport installRestoreWidgetFixture() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  useTestKakaoAccount();
  final kakaoTransport = RestoreFixtureKakaoTransport();
  kakao.KakaoAuthHttpClientFactory.kauthApi = kakaoTransport;
  setUp(() {
    final previous = HttpOverrides.current;
    HttpOverrides.global = _OwnerHttpOverrides(kakaoTransport);
    addTearDown(() => HttpOverrides.global = previous);
  });
  return kakaoTransport;
}
