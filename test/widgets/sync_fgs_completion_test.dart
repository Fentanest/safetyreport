import '../support/pump_until.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/navigation/native_call_router.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/crawl_screen.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';
import '../support/capture_judge.dart';

class _Provider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  Future<void> refreshAll() async {}
}

const _number = 'SPP-2610-0000134';
const _channel = NativeCallRouter.channel;

Future<void> _stopped(String owner, String reason) async {
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        _channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('syncFgsStopped', {'owner': owner, 'reason': reason}),
        ),
        (_) {},
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (isStagingBuild) {
    test(
      'production sync completion and settings round trip',
      () {},
      skip:
          'staging blocks fetchReportDetail before the production test hook; '
          'run these screen scenarios without --flavor staging',
    );
    return;
  }
  useTestKakaoAccount();
  late Directory dir;
  late CommunityStore store;
  late _Provider provider;
  late List<SyncEvent> events;
  late StreamSubscription<SyncEvent> subscription;
  String? owner;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
    dir = await Directory.systemTemp.createTemp('sr-d134-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await stampOwner(await LocalDbService.db);
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = 'd134-fixture';
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    SyncEngine.beginOperation();
    owner = null;
    events = [];
    subscription = SyncEngine.events.listen(events.add);
    provider = _Provider();
    PackageInfo.setMockInitialValues(
      appName: 'fixture',
      packageName: 'fixture',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    NativeCallRouter.instance.install();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          if (call.method == 'startSyncFgs') {
            owner = (call.arguments as Map)['owner'] as String;
            return true;
          }
          if (call.method == 'stopSyncFgs') {
            await _stopped(
              (call.arguments as Map)['owner'] as String,
              'destroyed',
            );
            return true;
          }
          return null;
        });
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': 1,
      'result': [
        {'C_NO': 'D134', 'STTEMNT_NO': _number},
      ],
    };
    StandaloneApiService.detailForTest = (_) async {
      final detail = <String, dynamic>{
        'C_NO': 'D134',
        'STTEMNT_NO': _number,
        'C_TITLE': '합성 신고',
        'C_NOW': 0,
        'C_DATE': '2026-10-01',
        'C_CONTENT': '합성 내용',
      };
      return (result: detail, envelope: {'result': detail});
    };
  });
  tearDown(() async {
    await subscription.cancel();
    NativeCallRouter.instance.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    provider.dispose();
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<void> mount(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: MaterialApp(theme: AppTheme.light(), home: const CrawlScreen()),
      ),
    );
    await settleIo(tester);
  }

  void expectIdle(WidgetTester tester) {
    expect(find.text('실행 중'), findsNothing);
    expect(find.text('상세 조회 중...'), findsNothing);
    expect(find.byTooltip('동기화 중지'), findsNothing);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '동기화'))
          .onPressed,
      isNotNull,
    );
    expect(SyncEngine.isRunning, isFalse);
    expect(SyncEngine.runningListenable.value, isFalse);
  }

  testWidgets(
    'normal completion, late log, and next automatic/manual sync remain healthy',
    (tester) async {
      await mount(tester);
      final result = await tester.runAsync(() => SyncEngine.start(sharing: personalOnlyInTest));
      expect(result!.done, 1);
      expect(result.failed, isFalse);
      expect(result.cancelled, isFalse);
      await settleIo(tester);
      expectIdle(tester);
      expect(SyncEngine.stopRequested, isFalse);
      expect(events.where((e) => e.message.contains('계속 실행되지 못해')), isEmpty);

      SyncEngine.emitLog('완료 뒤 기록');
      await tester.pump();
      expectIdle(tester);
      // The real next drain must fetch and ACK its queue, rather than stop early.
      await tester.runAsync(() async {
        await StandalonePendingQueueStore.append([_number]);
        expect(await StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest), isTrue);
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        expect(StandalonePendingQueueStore.read(prefs), isEmpty);
        final next = await SyncEngine.start(sharing: personalOnlyInTest);
        expect(next.failed, isFalse, reason: next.errorMessage);
        expect(next.cancelled, isFalse);
      });
      await settleIo(tester);
      expectIdle(tester);
      expect(SyncEngine.stopRequested, isFalse);
      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final finishInSettings in [false, true]) {
    testWidgets(
      'actual app settings round trip, finish in settings=$finishInSettings',
      (tester) async {
        await mount(tester);
        late Completer<void> resume;
        late Future<SyncRunResult> running;
        await tester.runAsync(() async {
          // These gates belong to the real I/O zone, like the SQLite work.
          final entered = Completer<void>();
          resume = Completer<void>();
          final fetch = StandaloneApiService.detailForTest!;
          StandaloneApiService.detailForTest = (id) async {
            entered.complete();
            await resume.future;
            return fetch(id);
          };
          running = SyncEngine.start(sharing: personalOnlyInTest);
          await Future.any([
            entered.future,
            running.then<void>(
              (result) => throw StateError(
                'Sync ended before detail: ${result.errorMessage}, '
                'busy=${result.busy}, cancelled=${result.cancelled}',
              ),
            ),
          ]).timeout(const Duration(seconds: 20));
        });
        await tester.pump();
        expect(find.text('실행 중'), findsOneWidget);
        await tester.tap(find.byTooltip('설정'));
        await tester.pump(const Duration(milliseconds: 400));
        await settleIo(tester);
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(SyncEngine.isRunning, isTrue);
        if (!finishInSettings) {
          await tester.binding.handlePopRoute();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.text('실행 중'), findsOneWidget);
        }
        final result = await tester.runAsync(() async {
          resume.complete();
          return running;
        });
        expect(result!.done, 1);
        expect(result.failed, isFalse);
        if (finishInSettings) {
          await tester.binding.handlePopRoute();
          await tester.pump(const Duration(milliseconds: 400));
        }
        await settleIo(tester);
        expectIdle(tester);
        expect(SyncEngine.stopRequested, isFalse);
        expect(events.where((e) => e.message.contains('계속 실행되지 못해')), isEmpty);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('shared FGS for rating does not keep collection UI running', (
    tester,
  ) async {
    await mount(tester);
    await SyncEngine.acquireFgs('별점 확인');
    await tester.pump();
    expect(find.text('실행 중'), findsNothing);
    final result = await tester.runAsync(() => SyncEngine.start(sharing: personalOnlyInTest));
    expect(result!.failed, isFalse);
    await settleIo(tester);
    expect(SyncEngine.runningListenable.value, isTrue);
    expect(find.text('실행 중'), findsNothing);
    expect(find.text('상세 조회 중...'), findsNothing);
    await SyncEngine.releaseFgs();
    await tester.pump();
    expectIdle(tester);
    expect(SyncEngine.stopRequested, isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  for (final reason in ['timeout', 'destroyed']) {
    testWidgets(
      '$reason during a real sync retains notice but clears running UI',
      (tester) async {
        await mount(tester);
        final fetch = StandaloneApiService.detailForTest!;
        StandaloneApiService.detailForTest = (id) async {
          await _stopped(owner!, reason);
          return fetch(id);
        };
        final result = await tester.runAsync(() => SyncEngine.start(sharing: personalOnlyInTest));
        expect(result!.cancelled, isTrue);
        expect(result.failed, isTrue);
        await settleIo(tester);
        expectIdle(tester);
        expect(find.textContaining('계속 실행되지 못해'), findsOneWidget);
        expect(
          events.where((e) => e.message.contains('계속 실행되지 못해')),
          hasLength(1),
        );
        StandaloneApiService.detailForTest = fetch;
        final next = await tester.runAsync(() => SyncEngine.start(sharing: personalOnlyInTest));
        expect(next!.failed, isFalse, reason: next.errorMessage);
        expect(next.cancelled, isFalse);
        await settleIo(tester);
        expectIdle(tester);
        expect(SyncEngine.stopRequested, isFalse);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}

Future<void> settleIo(WidgetTester tester) async {
  // SQLite runs outside FakeAsync; allow screen info reloads to finish.
  await pumpUntil(
    tester,
    () =>
        find.byType(CircularProgressIndicator).evaluate().isEmpty &&
        tester
            .state<CrawlScreenState>(
              find.byType(CrawlScreen, skipOffstage: false),
            )
            .infoLoadsIdleForTest,
    reason: 'sync screen loaded',
  );
}
