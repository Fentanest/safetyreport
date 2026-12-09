// Issue 180: a long-pressed single sync ended with
// 「이번에는 고른 신고를 확인하지 못했어요…잠시 뒤 다시 눌러 주세요.」 and no reason was kept anywhere.
// This reproduces the device order: the user's picked sync is asked for while another worker
// (another engine's sync/upload, a list sync in this engine, DB optimize, or the local-access gate)
// owns or blocks the slot, and pins the reason shown and the closed code written to the work log.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// Test-only adapter from the existing path_provider dependency.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/lease_liveness.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/db_optimize_state.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/capture_judge.dart';

const _channel = MethodChannel('com.fentanest.mysafetyreport/permissions');
const _execution = '44444444-4444-4444-8444-444444444444:1';

class _TempPaths extends PathProviderPlatform {
  _TempPaths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _NoNetwork extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('Network forbidden by fixture');
}

Map<String, dynamic> _detail(
  String id,
  String number, {
  bool answered = true,
}) => {
  'C_NO': id,
  'STTEMNT_NO': number,
  'C_NOW': answered ? 10 : 3,
  'C_A_TITLE': '(자동차·교통위반) 신호위반',
  'C_DATE': '2026-09-22 08:00:00',
  'C_A_CONTENTS': '합성 신고',
  'STSFDG_SCORE': 0,
  'answers': answered
      ? [
          {
            'C_MANAGER_TYPE_NM': '수용',
            'C_MANAGE_CONTENTS': '합성 답변',
            'C_MANAGE_ORG_NAME': '시험기관',
            'C_DATE': '2026-11-08',
          },
        ]
      : [],
};

const _mine = (id: 'MINE0001', number: 'SPP-2609-2251571');
const _redMessage =
    '이번에는 고른 신고를 확인하지 못했어요. 대기 목록에 남아 있어요. 잠시 뒤 다시 눌러 주세요.';
const _handedOverMessage =
    '다른 확인이 진행 중이에요. 그 확인이 끝나면 고른 신고를 먼저 확인하고 결과를 알려 드릴게요.';
const _localAccessMessage =
    '지금은 확인을 시작할 수 없어요. 앱 화면의 안내를 확인한 뒤 다시 눌러 주세요. 대기 목록에 남아 있어요.';
const _genericStartFailureMessage =
    '개별 확인을 시작하지 못했어요. 잠시 뒤 다시 시도해 주세요. 대기 중인 신고는 그대로 남아 있어요.';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late PathProviderPlatform originalPaths;
  late HttpOverrides? originalHttp;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final workCalls = <MethodCall>[];

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.secureStorageV11Initialized: true,
    });
    FlutterSecureStorage.setMockInitialValues({});
    WorkLog.enabledForTest = true;
    workCalls.clear();
    messenger.setMockMethodCallHandler(WorkLog.channel, (call) async {
      workCalls.add(call);
      if (call.method != 'workLogBegin') return null;
      return {
        'execution_id': _execution,
        'wire_run_id': '33333333-3333-4333-8333-333333333333',
        'correlation_run_id': null,
        'stream_epoch': '55555555-5555-4555-8555-555555555555',
        'start_seq': 1,
      };
    });
    dir = await Directory.systemTemp.createTemp('sr_start_block_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPaths(dir.path);
    await LocalDbService.closeDb();
    await databaseFactory.setDatabasesPath(dir.path);
    DbOptimizeState.resetForTest();
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.projectNamespaceForTest = 'startblock';
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async => null);
    originalHttp = HttpOverrides.current;
    HttpOverrides.global = _NoNetwork();
    StandaloneAutoSyncService.forgetOutcomes([_mine.number]);
  });
  tearDown(() async {
    HttpOverrides.global = originalHttp;
    PathProviderPlatform.instance = originalPaths;
    StandaloneApiService.detailForTest = null;
    SyncEngine.localAccessAllowed = null;
    SyncEngine.setRunningForTest(false);
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    WorkLog.enabledForTest = null;
    DbOptimize.resetForTest();
    messenger.setMockMethodCallHandler(WorkLog.channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<void> seed() => SyncEngine.captureAndSaveDetail(
    cNo: _mine.id,
    item: {},
    detail: _detail(_mine.id, _mine.number, answered: false),
    trigger: 'realtime',
    tracker: CaptureTracker(),
    communityStore: store,
    retryFile: SyncEngine.retryFileForTest!,
    projectNamespace: 'startblock',
  );

  Future<List<String>> queue() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return StandalonePendingQueueStore.read(prefs);
  }

  void answerWithDetail() {
    StandaloneApiService.detailForTest = (id) async {
      final d = _detail(_mine.id, _mine.number);
      return (result: d, envelope: {'result': d});
    };
  }

  List<String> finishedResults() => [
    for (final call in workCalls)
      if (call.method == 'workLogFinish')
        (call.arguments as Map)['result_code'] as String,
  ];

  test('다른 엔진이 personal_sync 자리를 쥐었다가 놓으면 이어서 확인하고 결과를 알린다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    answerWithDetail();
    // Another engine's live sync owns the slot for its whole run.
    final owner = LeaseLiveness.system.mint();
    expect(
      await store.acquireLease(
        'personal_sync',
        owner,
        SyncOperationAdmission.leaseDuration,
      ),
      isTrue,
    );
    addTearDown(() => store.releaseLease('personal_sync', owner));

    final drain = StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      prefer: {_mine.number},
    );
    final first = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;
    expect(first.message, _handedOverMessage);
    expect(first.handedOver, isTrue);
    expect(first.problem, isFalse);

    // The other engine finishes; the handed-over pick runs and reports its real result.
    final idle = StandaloneAutoSyncService.idle;
    await store.releaseLease('personal_sync', owner);
    final last = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(last.problem, isFalse);
    expect(last.message, contains('신고 1건을 확인했어요'));
    expect(last.handedOver, isFalse);
    expect(await queue(), isEmpty);
    expect(finishedResults(), ['deferred']);
  });

  test('같은 엔진의 목록 동기화가 끝나면 고른 확인을 이어서 하고 결과를 알린다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    answerWithDetail();
    SyncEngine.setRunningForTest(true);

    final drain = StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      prefer: {_mine.number},
    );
    final first = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;
    expect(first.message, _handedOverMessage);
    expect(first.handedOver, isTrue);

    final idle = StandaloneAutoSyncService.idle;
    SyncEngine.setRunningForTest(false);
    final last = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(last.problem, isFalse);
    expect(last.message, contains('신고 1건을 확인했어요'));
    expect(finishedResults(), ['deferred']);
  });

  test('같은 엔진의 업로드가 personal_sync 자리를 쥐었다가 놓으면 이어서 확인한다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    answerWithDetail();
    // The upload controller's short independent write owns the slot in this isolate (the device's
    // 22:45:58 uploadRun 33). runPersonal's 250ms handoff elapses while it is still writing.
    final entered = Completer<void>(), release = Completer<void>();
    final short = SyncOperationAdmission.runShortIndependentWrite(
      ({required onTxEnter, required onTxExit}) async {
        entered.complete();
        await release.future;
        return 'stored';
      },
      'busy',
      store: store,
    );
    await entered.future;
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });

    final drain = StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      prefer: {_mine.number},
    );
    final first = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;
    expect(first.message, _handedOverMessage);
    expect(first.handedOver, isTrue);

    final idle = StandaloneAutoSyncService.idle;
    release.complete();
    final last = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(last.problem, isFalse);
    expect(last.message, contains('신고 1건을 확인했어요'));
    expect(await short, 'stored');
    expect(finishedResults(), ['deferred']);
  });

  test('DB 최적화가 끝나면 고른 확인을 이어서 하고 결과를 알린다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    answerWithDetail();
    DbOptimizeState.update(state: 'running', stage: 'running');

    final drain = StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      prefer: {_mine.number},
    );
    final first = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;
    expect(first.message, _handedOverMessage);
    expect(first.handedOver, isTrue);

    final idle = StandaloneAutoSyncService.idle;
    DbOptimizeState.update(state: 'idle', stage: 'idle');
    final last = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(last.problem, isFalse);
    expect(last.message, contains('신고 1건을 확인했어요'));
    expect(finishedResults(), ['deferred']);
  });

  test('로컬 접근이 막혀 있으면 실제 이유를 알리고 작업 로그에 남긴다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    SyncEngine.localAccessAllowed = () async => false;

    final drain = StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      prefer: {_mine.number},
    );
    final summary = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;
    expect(summary.message, _localAccessMessage);
    expect(summary.problem, isTrue);
    expect(summary.handedOver, isFalse);
    expect(await queue(), [_mine.number]);
    expect(finishedResults(), ['waiting_connection']);
  });

  test('시작 중 알 수 없는 오류가 나도 이유를 알리고 작업 로그에 남긴다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    SyncEngine.localAccessAllowed = () async =>
        throw StateError('synthetic start failure');

    final drain = StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      prefer: {_mine.number},
    );
    final summary = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;
    expect(summary.message, _genericStartFailureMessage);
    expect(summary.problem, isTrue);
    expect(summary.handedOver, isFalse);
    expect(await queue(), [_mine.number]);
    // The work log keeps only the closed code, never the exception text.
    expect(finishedResults(), ['request_failed']);
    expect(
      workCalls
          .where((call) => call.method == 'workLogFinish')
          .map((call) => jsonEncode(call.arguments)),
      everyElement(isNot(contains('synthetic start failure'))),
    );
  });

  test('수리를 빼면 이 갈래들이 다시 결과 없는 빨간 안내로 끝난다', () {
    // This is the old summary shape for a start that never recorded an outcome. If the handover /
    // reason recording above is removed, the same notReached outcome falls back to this message.
    final summary = SingleSyncSummary.of([
      _mine.number,
    ], {_mine.number: const SingleSyncOutcome.notReached()});
    expect(summary.message, _redMessage);
    expect(summary.problem, isTrue);
    expect(summary.handedOver, isFalse);
  });
}
