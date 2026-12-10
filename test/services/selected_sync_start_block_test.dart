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
import 'package:safetyreport/community/capture/community_capture.dart'
    show mobileParserVersion;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/lease_liveness.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/db_optimize_state.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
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

class _PersonalOnlySharingService extends SharingStatusService {
  @override
  Future<bool> mayQueryServer() async => false;

  @override
  Future<SharingStatus> check() async => const SharingStatus(
    mayQueryServer: false,
    server: SharingServerDecision.unknown,
  );

  @override
  Future<LocalCaptureOrigin> readLocalCaptureOrigin({
    String? currentOwnerId,
    String? currentLocalDatasetId,
  }) async => const LocalCaptureOrigin.none();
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
const _optimizeMessage =
    '휴대폰 자료를 정리하는 중이라 동기화를 잠시 미뤘어요. 고른 신고는 대기 목록에 올려 두었고, 정리가 끝나면 자동으로 이어서 확인해요.';
const _otherWorkTimedOutSameMessage =
    '지금 확인이 길어지고 있어요. 고른 신고는 대기 목록에 올려 두었고, 그 확인이 끝나면 자동으로 이어서 확인해요.';
const _otherWorkTimedOutOtherMessage =
    '다른 확인이 길어지고 있어요. 고른 신고는 대기 목록에 올려 두었고, 앱으로 돌아오면 자동으로 이어서 확인해요.';
// 이유(localAccessBlock) → (안내, WorkLog 닫힌 코드). 모두 "대기 목록에 올려 두었다"와
// "그 이유가 풀린 뒤 앱 복귀/게이트 복구로 다시 확인한다"를 담는다.
const _localAccessCases = <(LocalAccessBlock, String, String)>[
  (
    LocalAccessBlock.updateRequired,
    '앱을 새 버전으로 업데이트해 주세요. 고른 신고는 대기 목록에 올려 두었고, 업데이트한 뒤 앱을 다시 열면 자동으로 이어서 확인해요.',
    'deferred',
  ),
  (
    LocalAccessBlock.noticeRequired,
    '먼저 확인해야 하는 안내가 있어요. 고른 신고는 대기 목록에 올려 두었고, 안내를 확인한 뒤 앱으로 돌아오면 자동으로 이어서 확인해요.',
    'waiting_consent',
  ),
  (
    LocalAccessBlock.noOfficialAccount,
    '안전신문고에 다시 로그인해 주세요. 고른 신고는 대기 목록에 올려 두었고, 로그인을 마친 뒤 앱으로 돌아오면 자동으로 이어서 확인해요.',
    'waiting_auth',
  ),
  (
    LocalAccessBlock.accountChangePending,
    '계정 변경을 마칠 때까지 기다려 주세요. 고른 신고는 대기 목록에 올려 두었고, 계정 변경이 끝난 뒤 앱으로 돌아오면 자동으로 이어서 확인해요.',
    'waiting_auth',
  ),
  (
    LocalAccessBlock.ownerEmpty,
    '안전신문고에 「로그인」한 뒤 화면의 카카오 계정 확인을 마쳐 주세요. 계정이 다르면 「로그인 방법 선택」으로 다시 확인할 수 있어요. 고른 신고는 대기 목록에 올려 두었고, 확인이 끝나면 이어서 확인해요.',
    'request_failed',
  ),
  (
    LocalAccessBlock.ownerQuarantined,
    '안전신문고에 「로그인」한 뒤, 이 휴대폰 자료에 연결했던 카카오 계정으로 확인해 주세요. 계정이 다르면 「로그인 방법 선택」으로 다시 확인할 수 있어요. 계속 확인되지 않으면 화면 위 안내를 따라 주세요. 고른 신고는 대기 목록에 올려 두었고, 확인이 끝나면 이어서 확인해요.',
    'request_failed',
  ),
  (
    LocalAccessBlock.unknown,
    '지금은 확인을 시작할 수 없어요. 고른 신고는 대기 목록에 올려 두었고, 화면의 안내를 해결한 뒤 앱으로 돌아오면 자동으로 이어서 확인해요.',
    'waiting_connection',
  ),
];
const _genericStartFailureMessage =
    '개별 확인을 시작하지 못했어요. 잠시 뒤 다시 시도해 주세요. 대기 중인 신고는 그대로 남아 있어요.';
const _optimizeTimedOutMessage =
    '휴대폰 자료 정리가 오래 걸리고 있어요. 고른 신고는 대기 목록에 올려 두었고, 정리가 끝나면 자동으로 이어서 확인해요.';
const _dbClosedMessage =
    '휴대폰 자료를 백업·복원하거나 정리하는 중이라 잠시 미뤘어요. 고른 신고는 대기 목록에 올려 두었고, 작업이 끝난 뒤 앱으로 돌아오면 자동으로 이어서 확인해요.';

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
    StandaloneAutoSyncService.handoverLimitForTest = const Duration(minutes: 5);
    StandaloneAutoSyncService.handoverPollForTest = const Duration(
      milliseconds: 500,
    );
    StandaloneAutoSyncService.resetHandoverForTest();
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
    expect(first.message, _optimizeMessage);
    expect(first.message, isNot(_handedOverMessage));
    expect(first.handedOver, isTrue);
    expect(first.problem, isFalse);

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

  test('정리가 오래 걸려 기다림을 포기해도 대기 목록에 두고, 정리가 끝나면 자동으로 이어서 확인한다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    answerWithDetail();
    StandaloneAutoSyncService.handoverLimitForTest = const Duration(
      milliseconds: 150,
    );
    StandaloneAutoSyncService.handoverPollForTest = const Duration(
      milliseconds: 20,
    );
    DbOptimizeState.update(state: 'running', stage: 'running');

    final drain = StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      prefer: {_mine.number},
    );
    final first = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;
    expect(first.message, _optimizeMessage);
    expect(first.handedOver, isTrue);

    final idle = StandaloneAutoSyncService.idle;
    final timedOut = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(timedOut.message, _optimizeTimedOutMessage);
    expect(timedOut.problem, isFalse);
    expect(finishedResults(), ['deferred']);
    // The pick stays in the durable queue, and the existing optimize-exit drain is armed with it.
    expect(await queue(), [_mine.number]);
    expect(await DbOptimize.isDrainDeferred(), isTrue);
    final starter = DbOptimize.drainStarter;
    expect(starter, isNotNull);

    // Optimize finishes: drainStarter checks the picked report first, with no second tap.
    DbOptimizeState.update(state: 'idle', stage: 'idle');
    expect(await starter!(), isTrue);
    await StandaloneAutoSyncService.idle;
    expect(await queue(), isEmpty);
    expect(finishedResults(), ['deferred']);
  });

  test('다른 작업 기다림이 상한을 넘겨도 대기 목록에 남고 다음 drain이 확인한다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    answerWithDetail();
    StandaloneAutoSyncService.handoverLimitForTest = const Duration(
      milliseconds: 150,
    );
    StandaloneAutoSyncService.handoverPollForTest = const Duration(
      milliseconds: 20,
    );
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
    final idle = StandaloneAutoSyncService.idle;
    final timedOut = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(timedOut.problem, isFalse);
    expect(timedOut.message, _otherWorkTimedOutOtherMessage);
    expect(timedOut.message, isNot(first.message));
    // The picked report is still in the durable pending list, and the handover state is cleared.
    expect(await queue(), [_mine.number]);
    expect(StandaloneAutoSyncService.isRunning, isFalse);
    expect(SyncOperationAdmission.hasOwner, isFalse);

    // The next automatic drain (app resume / notification) checks it without a new pick.
    await store.releaseLease('personal_sync', owner);
    await StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest);
    await StandaloneAutoSyncService.idle;
    expect(await queue(), isEmpty);
  });

  test('같은 엔진 동기화가 상한을 넘겨도 끝 신호에 걸어 자동으로 이어서 확인한다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    answerWithDetail();
    StandaloneAutoSyncService.handoverLimitForTest = const Duration(
      milliseconds: 150,
    );
    StandaloneAutoSyncService.handoverPollForTest = const Duration(
      milliseconds: 20,
    );
    SyncEngine.setRunningForTest(true);

    final drain = StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      prefer: {_mine.number},
    );
    final first = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;
    // Same engine: the generic handover message is kept (the result can follow).
    expect(first.message, _handedOverMessage);
    expect(first.handedOver, isTrue);

    final idle = StandaloneAutoSyncService.idle;
    final timedOut = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(timedOut.problem, isFalse);
    expect(timedOut.message, _otherWorkTimedOutSameMessage);
    expect(timedOut.message, isNot(first.message));
    expect(await queue(), [_mine.number]);
    expect(StandaloneAutoSyncService.isRunning, isFalse);
    expect(SyncOperationAdmission.hasOwner, isFalse);

    // The long list sync ends: the run-state listener checks the picked report, no new tap.
    SyncEngine.setRunningForTest(false);
    final autoIdle = StandaloneAutoSyncService.idle;
    await autoIdle;
    final last = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], autoIdle);
    expect(last.problem, isFalse);
    expect(last.message, contains('신고 1건을 확인했어요'));
    expect(await queue(), isEmpty);
  });

  test('실제 runPersonal 소유자가 SyncEngine 종료 뒤 owner를 풀어도 자동으로 이어서 확인한다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    answerWithDetail();
    StandaloneAutoSyncService.handoverLimitForTest = const Duration(
      milliseconds: 150,
    );
    StandaloneAutoSyncService.handoverPollForTest = const Duration(
      milliseconds: 20,
    );
    final entered = Completer<void>(), release = Completer<void>();
    // Real SyncEngine.start(): _running=false and runStateChanges fire inside _startOwned
    // while runPersonal still owns (_owner != null). Only the later owner release clears it.
    final owner = SyncOperationAdmission.runPersonal(
      () async {
        SyncEngine.setRunningForTest(true);
        entered.complete();
        await release.future;
        SyncEngine.setRunningForTest(false);
        return 'done';
      },
      'busy',
      openStore: () async => store,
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
    final idle = StandaloneAutoSyncService.idle;
    final timedOut = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(timedOut.problem, isFalse);
    expect(timedOut.message, _otherWorkTimedOutSameMessage);
    expect(await queue(), [_mine.number]);

    // The body turns SyncEngine off first (runStateChanges while owner still held), then
    // runPersonal releases the owner (ownerChanges). The second signal must resume the pick.
    release.complete();
    await owner;
    final autoIdle = StandaloneAutoSyncService.idle;
    await autoIdle;
    final last = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], autoIdle);
    expect(last.problem, isFalse);
    expect(last.message, contains('신고 1건을 확인했어요'));
    expect(await queue(), isEmpty);
  });

  test('실제 SyncEngine.start가 상한을 넘기고 정상 종료해도 고른 신고를 자동으로 이어서 확인한다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    var details = 0;
    StandaloneApiService.detailForTest = (id) async {
      details++;
      final d = _detail(_mine.id, _mine.number);
      return (result: d, envelope: {'result': d});
    };
    final listEntered = Completer<void>(), listRelease = Completer<void>();
    StandaloneApiService.listForTest = (_, _) async {
      if (!listEntered.isCompleted) listEntered.complete();
      await listRelease.future;
      return {'totalCnt': 0, 'result': <dynamic>[]};
    };
    addTearDown(() {
      if (!listRelease.isCompleted) listRelease.complete();
      StandaloneApiService.listForTest = null;
    });
    StandaloneAutoSyncService.handoverLimitForTest = const Duration(
      milliseconds: 150,
    );
    StandaloneAutoSyncService.handoverPollForTest = const Duration(
      milliseconds: 20,
    );

    // Real SyncEngine.start(): its list request hangs, so it holds the personal_sync owner
    // for longer than the handover limit.
    final sync = SyncEngine.start(sharing: personalOnlyInTest);
    await listEntered.future.timeout(const Duration(seconds: 10));

    final drain = StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      prefer: {_mine.number},
    );
    final first = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;
    expect(first.message, _handedOverMessage);
    final idle = StandaloneAutoSyncService.idle;
    final timedOut = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(timedOut.problem, isFalse);
    expect(timedOut.message, _otherWorkTimedOutSameMessage);
    expect(await queue(), [_mine.number]);

    // Finish the list sync normally. _running=false fires while runPersonal still owns;
    // the later owner release must resume the picked report.
    listRelease.complete();
    await sync;
    final autoIdle = StandaloneAutoSyncService.idle;
    await autoIdle;
    final last = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], autoIdle);
    expect(last.problem, isFalse);
    expect(last.message, contains('신고 1건을 확인했어요'));
    expect(details, greaterThan(0));
    expect(await queue(), isEmpty);
  });


  test('같은 엔진 owner만 있어도 상한 뒤 owner가 풀리면 자동으로 이어서 확인한다', () async {
    await seed();
    await StandalonePendingQueueStore.append([_mine.number]);
    answerWithDetail();
    StandaloneAutoSyncService.handoverLimitForTest = const Duration(
      milliseconds: 150,
    );
    StandaloneAutoSyncService.handoverPollForTest = const Duration(
      milliseconds: 20,
    );
    final entered = Completer<void>(), release = Completer<void>();
    // SyncEngine.isRunning is false; only the same-engine short SQL owner holds the slot.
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
    final idle = StandaloneAutoSyncService.idle;
    final timedOut = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(timedOut.problem, isFalse);
    expect(timedOut.message, _otherWorkTimedOutSameMessage);
    expect(await queue(), [_mine.number]);

    // Owner release bumps ownerChanges (no runStateChanges here): the pick must resume.
    release.complete();
    expect(await short, 'stored');
    final autoIdle = StandaloneAutoSyncService.idle;
    await autoIdle;
    final last = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], autoIdle);
    expect(last.problem, isFalse);
    expect(last.message, contains('신고 1건을 확인했어요'));
    expect(await queue(), isEmpty);
  });

  for (final (block, message, code) in _localAccessCases) {
    test('로컬 접근이 막힌 이유(${block.name})를 안내하고 작업 로그에 남긴다', () async {
      await seed();
      await StandalonePendingQueueStore.append([_mine.number]);
      SyncEngine.localAccessAllowed = () async => false;

      final drain = StandaloneAutoSyncService.drainIfPending(
        sharing: personalOnlyInTest,
        prefer: {_mine.number},
        localAccessBlock: block,
      );
      final summary = await StandaloneAutoSyncService.waitForOutcomes([
        _mine.number,
      ], drain);
      await drain;
      expect(summary.message, message);
      expect(summary.problem, isTrue);
      expect(summary.handedOver, isFalse);
      // The picked report stays in the durable pending list for the next gate pass / resume.
      expect(await queue(), [_mine.number]);
      expect(finishedResults(), [code]);
    });
  }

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

  test('기다림 중 DB 닫힘(백업·복원)으로 종료되면 멈춤이 아니라 백업·복원 안내와 deferred를 남기고, 해제 뒤 앱 복귀(checkAutoSyncOnResume)로 자동 확인한다', () async {
    await seed();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.appMode, 'standalone');
    await prefs.setString(AppPrefsKeys.standaloneUsername, 'user1');
    await prefs.setString('official_session_epoch', 'e1');
    await const FlutterSecureStorage().write(
      key: 'official_session_v1',
      value: const OfficialSession(
        token: 't',
        username: 'user1',
        epoch: 'e1',
        cookies: {'JSESSIONID': 'j'},
      ).encode(),
    );
    await DbOptimize.writeMeta({
      'target': mobileParserVersion,
      'cursor': '',
      'done': true,
    });
    SharingScope.resetForTest();
    SharingScope.install(_PersonalOnlySharingService());
    ReportProvider.scheduleLoginCheckHook = () async {};
    CommunityUploadHooks.cancelBackgroundJobs = () async {};
    final provider = ReportProvider();
    addTearDown(() {
      ReportProvider.scheduleLoginCheckHook = null;
      CommunityUploadHooks.cancelBackgroundJobs = null;
      SharingScope.resetForTest();
      StandaloneAuthService.stopKeepAlive();
      provider.dispose();
    });
    await provider.init();
    await provider.onGatePassed();

    await StandalonePendingQueueStore.append([_mine.number]);
    var detailFetched = 0;
    StandaloneApiService.detailForTest = (id) async {
      detailFetched++;
      final d = _detail(_mine.id, _mine.number);
      return (result: d, envelope: {'result': d});
    };
    StandaloneAutoSyncService.handoverPollForTest = const Duration(
      milliseconds: 20,
    );
    SyncEngine.setRunningForTest(true);

    // Keep closeDb() parked with closeRequested == true while _waitForSlot polls.
    final bgEntered = Completer<void>();
    final bgRelease = Completer<void>();
    final bgWork = LocalDbService.runBackgroundWork(() async {
      bgEntered.complete();
      await bgRelease.future;
    });
    await bgEntered.future;
    addTearDown(() {
      if (!bgRelease.isCompleted) bgRelease.complete();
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
    final closing = LocalDbService.closeDb();
    expect(LocalDbService.closeRequested, isTrue);

    final afterCloseReq = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], idle);
    await idle;
    expect(afterCloseReq.message, _dbClosedMessage);
    expect(afterCloseReq.message, isNot(contains('동기화를 멈춰서')));
    expect(afterCloseReq.problem, isFalse);
    expect(afterCloseReq.handedOver, isFalse);
    expect(finishedResults(), ['deferred']);
    expect(await queue(), [_mine.number]);
    expect(detailFetched, 0);

    // Finish DB close and release the running sync; foreground resume
    // (ReportProvider.checkAutoSyncOnResume -> _drainAndRefresh -> drainIfPending)
    // automatically drains the retained pending queue and saves the updated report.
    bgRelease.complete();
    await bgWork;
    await closing;
    expect(LocalDbService.closeRequested, isFalse);
    SyncEngine.setRunningForTest(false);

    await provider.checkAutoSyncOnResume();
    await StandaloneAutoSyncService.idle;
    expect(detailFetched, 1);
    expect(await queue(), isEmpty);
    final savedRows = await (await LocalDbService.db).query(
      'reports',
      where: 'ID = ?',
      whereArgs: [_mine.id],
    );
    expect(savedRows.single['처리상태'], '수용');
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
