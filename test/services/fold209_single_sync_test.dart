// Fold 2026-11-09 (alpha 209): long-press single sync showed only '동기화 요청: 1건' and nothing else.
// - The queue always took its oldest item first and stopped at the first failure, so an older item that kept
//   failing held the user's request (and every newer notification) behind it.
// - The failure was a refused capture-retry write, and its cause was dropped from the message.
// Real single drain, SQLite saves and the capture retry store, with synthetic detail responses.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// Test-only adapter from the existing path_provider dependency.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/capture_judge.dart';

const _channel = MethodChannel('com.fentanest.mysafetyreport/permissions');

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
  'C_A_CONTENTS': '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다\n합성 신고',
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

const _old = (id: 'OLD00001', number: 'SPP-2609-2206517');
const _mine = (id: 'MINE0001', number: 'SPP-2609-2251571');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late PathProviderPlatform originalPaths;
  late HttpOverrides? originalHttp;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('sr_fold209_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPaths(dir.path);
    await LocalDbService.closeDb();
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.projectNamespaceForTest = 'fold209';
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async => null);
    originalHttp = HttpOverrides.current;
    HttpOverrides.global = _NoNetwork();
    StandaloneAutoSyncService.forgetOutcomes([_old.number, _mine.number]);
  });
  tearDown(() async {
    HttpOverrides.global = originalHttp;
    PathProviderPlatform.instance = originalPaths;
    StandaloneApiService.detailForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<void> seed(({String id, String number}) r) =>
      SyncEngine.captureAndSaveDetail(
        cNo: r.id,
        item: {},
        detail: _detail(r.id, r.number, answered: false),
        trigger: 'realtime',
        tracker: CaptureTracker(),
        communityStore: store,
        retryFile: SyncEngine.retryFileForTest!,
        projectNamespace: 'fold209',
      );

  Future<List<String>> queue() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return StandalonePendingQueueStore.read(prefs);
  }

  Future<String> statusOf(String number) async =>
      (await LocalDbService.getReportByNumber(number))!.status;

  test('고른 신고는 계속 실패하는 앞선 대기 항목보다 먼저 확인하고 결과를 알린다', () async {
    await seed(_old);
    await seed(_mine);
    // The old item (a notification from while the app was down) fails every time; the user's answer arrived.
    final fetched = <String>[];
    StandaloneApiService.detailForTest = (id) async {
      fetched.add(id);
      if (id == _old.id) throw const SocketException('synthetic failure');
      final d = _detail(_mine.id, _mine.number);
      return (result: d, envelope: {'result': d});
    };
    await StandalonePendingQueueStore.append([_old.number]);
    await StandalonePendingQueueStore.append([_mine.number]);

    final drain = StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, 
      backgroundWorker: true,
      prefer: {_mine.number},
    );
    final summary = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;

    expect(fetched.first, _mine.id, reason: 'the user request goes first');
    expect(await queue(), [_old.number], reason: 'the failing item stays');
    expect(await statusOf(_mine.number), isNot(await statusOf(_old.number)));
    expect(summary.problem, isFalse);
    expect(summary.message, '신고 1건을 확인했어요. 바뀐 내용 1건을 저장했어요.');
  });

  test('선호 없이 돌면 예전처럼 가장 오래된 항목부터 확인한다', () async {
    await seed(_old);
    await seed(_mine);
    final fetched = <String>[];
    StandaloneApiService.detailForTest = (id) async {
      fetched.add(id);
      throw const SocketException('synthetic failure');
    };
    await StandalonePendingQueueStore.append([_old.number]);
    await StandalonePendingQueueStore.append([_mine.number]);
    await StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, backgroundWorker: true);
    expect(fetched, [_old.id]);
    expect(await queue(), [_old.number, _mine.number]);
  });

  test('재시도 기록을 못 쓰면 저장하지 않고, 원인을 남기고, 휴대폰 저장 문제로 알린다', () async {
    await seed(_mine);
    // A retry journal the store refuses to read (as a refused write would): every capture intent fails.
    await File('${dir.path}/retry.json').writeAsString('{not a list');
    StandaloneApiService.detailForTest = (_) async {
      final d = _detail(_mine.id, _mine.number);
      return (result: d, envelope: {'result': d});
    };
    final before = await statusOf(_mine.number);
    final logs = <String>[];
    final sub = SyncEngine.events.listen((e) => logs.add(e.message));
    addTearDown(sub.cancel);
    await StandalonePendingQueueStore.append([_mine.number]);
    final drain = StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, 
      backgroundWorker: true,
      prefer: {_mine.number},
    );
    final summary = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;

    expect(
      await statusOf(_mine.number),
      before,
      reason: 'no save without a retry record',
    );
    expect(await queue(), [_mine.number]);
    expect(summary.problem, isTrue);
    expect(
      summary.message,
      '신고를 확인하지 못했어요: 휴대폰에 저장하지 못했어요. 대기 목록에 남겨 두고 다음에 다시 확인해요.',
    );
    expect(
      logs.where((l) => l.contains('community_capture_retry 기록 실패')),
      everyElement(contains('FormatException')),
    );
    expect(
      logs.any((l) => l.contains('community_capture_retry 기록 실패')),
      isTrue,
    );
  });

  test('recordCaptureIntent 는 원인의 종류를 남기고 경로는 지운다', () async {
    final file = File('${dir.path}/retry.json');
    await file.writeAsString('{not a list');
    await expectLater(
      recordCaptureIntent(file, 'X1'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            equals('community_capture_retry 기록 실패: X1 (FormatException)'),
            isNot(contains(dir.path)),
          ),
        ),
      ),
    );
  });

  // Review fold209-r1-6a7ae1d6: a stop is not an item failure, and a stopped run is never continued.
  test('고른 신고를 확인하는 중에 중지하면 실패가 아니라 중지로 끝나고 다시 시작하지 않는다', () async {
    await seed(_mine);
    final entered = Completer<void>(), release = Completer<void>();
    var fetches = 0;
    StandaloneApiService.detailForTest = (id) async {
      fetches++;
      if (!entered.isCompleted) entered.complete();
      await release.future;
      throw const SocketException('cut off by the stop');
    };
    await StandalonePendingQueueStore.append([_mine.number]);
    final drain = StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, 
      prefer: {_mine.number},
    );
    await entered.future.timeout(const Duration(seconds: 10));
    SyncEngine.stop();
    release.complete();
    final summary = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], drain);
    await drain;
    expect(fetches, 1);
    expect(await queue(), [_mine.number]);
    expect(summary.problem, isFalse);
    expect(summary.message, '동기화를 멈춰서 고른 신고는 확인하지 않았어요. 대기 목록에 남아 있어요.');
  });

  test('앞선 항목이 실패로 끝나면(중지 아님) 넘겨받은 신고를 이어서 확인한다', () async {
    await seed(_old);
    await seed(_mine);
    final entered = Completer<void>(), release = Completer<void>();
    final fetched = <String>[];
    StandaloneApiService.detailForTest = (id) async {
      fetched.add(id);
      if (id == _old.id) {
        if (!entered.isCompleted) entered.complete();
        await release.future;
        throw const SocketException('old failure');
      }
      final d = _detail(_mine.id, _mine.number);
      return (result: d, envelope: {'result': d});
    };
    await StandalonePendingQueueStore.append([_old.number]);
    final active = StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest);
    await entered.future.timeout(const Duration(seconds: 10));
    await StandalonePendingQueueStore.append([_mine.number]);
    final handed = StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, 
      prefer: {_mine.number},
    );
    final first = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], handed);
    expect(first.handedOver, isTrue);
    release.complete();
    await active;
    final last = await StandaloneAutoSyncService.waitForOutcomes([
      _mine.number,
    ], StandaloneAutoSyncService.idle);
    expect(fetched, [_old.id, _mine.id, _old.id]);
    expect(await queue(), [_old.number]);
    expect(last.message, '신고 1건을 확인했어요. 바뀐 내용 1건을 저장했어요.');
  });

  group('SingleSyncSummary', () {
    const a = 'SPP-1', b = 'SPP-2';
    test('넘겨받은 확인이 없으면 이어서 확인한다고 약속하지 않는다', () {
      final s = SingleSyncSummary.of([a], {});
      expect(s.problem, isTrue);
      expect(s.handedOver, isFalse);
      expect(
        s.message,
        '이번에는 고른 신고를 확인하지 못했어요. 대기 목록에 남아 있어요. 잠시 뒤 다시 눌러 주세요.',
      );
    });
    test('지금 도는 확인이 넘겨받았으면 끝난 뒤 먼저 확인한다고 알린다', () {
      final s = SingleSyncSummary.of([a], {}, waiting: {a});
      expect(s.problem, isFalse);
      expect(s.handedOver, isTrue);
      expect(
        s.message,
        '다른 확인이 진행 중이에요. 그 확인이 끝나면 고른 신고를 먼저 확인하고 결과를 알려 드릴게요.',
      );
    });
    test('차례가 오지 않은 신고는 남아 있다고만 알린다', () {
      final s = SingleSyncSummary.of(
        [a],
        {a: const SingleSyncOutcome.notReached()},
      );
      expect(s.problem, isTrue);
      expect(
        s.message,
        '이번에는 고른 신고를 확인하지 못했어요. 대기 목록에 남아 있어요. 잠시 뒤 다시 눌러 주세요.',
      );
    });
    test('중지로 끝난 신고는 남아 있다고만 알린다', () {
      final s = SingleSyncSummary.of(
        [a],
        {a: const SingleSyncOutcome.stopped()},
      );
      expect(s.problem, isFalse);
      expect(s.handedOver, isFalse);
      expect(s.message, '동기화를 멈춰서 고른 신고는 확인하지 않았어요. 대기 목록에 남아 있어요.');
    });
    test('바뀐 내용이 없으면 그렇게 알린다', () {
      final s = SingleSyncSummary.of(
        [a],
        {a: const SingleSyncOutcome.done(changed: false)},
      );
      expect(s.message, '신고 1건을 확인했어요. 바뀐 내용은 없어요.');
    });
    test('일부만 확인했으면 나머지는 넘겨받았을 때만 이어서 확인한다고 알린다', () {
      final done = {a: const SingleSyncOutcome.done(changed: true)};
      final left = SingleSyncSummary.of([a, b], done);
      expect(
        left.message,
        '신고 1건을 확인했어요. 바뀐 내용 1건을 저장했어요. 나머지 1건은 아직 확인하지 못했어요. 대기 목록에 남아 있어요.',
      );
      expect(left.handedOver, isFalse);
      final handed = SingleSyncSummary.of([a, b], done, waiting: {b});
      expect(
        handed.message,
        '신고 1건을 확인했어요. 바뀐 내용 1건을 저장했어요. 나머지 1건은 지금 하는 확인이 끝나면 이어서 확인할게요.',
      );
      expect(handed.handedOver, isTrue);
    });
    test('실패는 쉬운 말로 이유를 알린다', () {
      for (final (failure, reason) in [
        (SingleSyncFailure.login, '안전신문고에 다시 로그인해야 해요'),
        (SingleSyncFailure.connection, '안전신문고에 연결하지 못했어요'),
        (SingleSyncFailure.notFound, '안전신문고 목록에서 이 신고를 찾지 못했어요'),
        (SingleSyncFailure.other, '확인하는 중에 문제가 생겼어요'),
      ]) {
        final s = SingleSyncSummary.of(
          [a],
          {a: SingleSyncOutcome.failed(failure)},
        );
        expect(s.problem, isTrue);
        expect(s.message, contains(reason));
      }
    });
  });
}
