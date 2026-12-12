import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/rating_batch_result.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/auto_rating_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/rating_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/capture_judge.dart';
import '../support/kakao_owner.dart';

const _fgsChannel = MethodChannel(
  'com.fentanest.mysafetyreport/permissions',
);

Report _report(String number) => Report(
  id: number,
  reportNumber: number,
  name: '테스트 신고',
  date: '2026-12-01',
  responseDate: '2026-12-02',
  agency: '테스트 기관',
  manager: '담당자',
  status: '답변완료',
  result: '답변완료',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '',
  law: '',
  location: '',
  occurrenceDate: '',
  occurrenceTime: '',
  reportContent: '',
  processContent: '',
  pollStatus: '참여 가능',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();

  late Directory dir;
  late CommunityStore store;
  late List<MethodCall> calls;
  Future<Object?> Function(MethodCall)? handler;

  String lastOwner() =>
      (calls.lastWhere((call) => call.method == 'startSyncFgs').arguments
              as Map)['owner']
          as String;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('sr_sync_b3_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.standalonePhoneNumber: '01012345678',
      AppPrefsKeys.appMode: 'standalone',
    });
    FlutterSecureStorage.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = 'sync-b3-fixture';
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    SyncEngine.beginOperation();
    AutoRatingService.resetForTest();
    StandaloneApiService.resetPacingForTest();
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    StandaloneApiService.httpClientFactoryForTest = null;
    StandaloneApiService.sleepForTest = (delay) async {};
    await stampOwner(await LocalDbService.db);
    calls = [];
    handler = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_fgsChannel, (call) async {
          calls.add(call);
          if (handler != null) return await handler!(call);
          if (call.method == 'startSyncFgs') return true;
          return null;
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_fgsChannel, null);
    for (var i = 0; i < 4; i++) {
      await SyncEngine.releaseFgs();
    }
    expect(SyncEngine.fgsActive.value, isFalse);
    SyncEngine.beginOperation();
    expect(SyncEngine.stopRequested, isFalse);
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    StandaloneApiService.httpClientFactoryForTest = null;
    StandaloneApiService.sleepForTest = (delay) async {};
    StandaloneApiService.resetPacingForTest();
    AutoRatingService.resetForTest();
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await deleteDatabase(store.path);
    dir.deleteSync(recursive: true);
  });

  test(
    'FGS 종료 신호 뒤에는 바깥 참조가 남아 있어도 동기화를 시작하지 않는다',
    () async {
      var listCalls = 0;
      StandaloneApiService.listForTest = (start, end) async {
        listCalls++;
        return {'totalCnt': 0, 'result': const <dynamic>[]};
      };
      await SyncEngine.acquireFgs('drain');
      SyncEngine.onNativeFgsStopped(lastOwner());
      expect(SyncEngine.stopRequested, isTrue);

      final result = await SyncEngine.start(sharing: personalOnlyInTest);

      expect(listCalls, 0);
      expect(result.cancelled, isTrue, reason: result.errorMessage);
      expect(result.started, isFalse);
    },
  );

  for (final failure in ['throws', 'returns false']) {
    test('FGS 시작이 실패하면($failure) 시작한 owner 로 정지 요청을 한 번 보낸다', () async {
      handler = (call) async {
        if (call.method != 'startSyncFgs') return true;
        if (failure == 'throws') {
          throw PlatformException(code: 'START_FAILED');
        }
        return false;
      };

      await SyncEngine.acquireFgs('fixture');
      final startedOwner =
          (calls.lastWhere((call) => call.method == 'startSyncFgs').arguments
                  as Map)['owner']
              as String;

      expect(SyncEngine.fgsActive.value, isFalse);
      await SyncEngine.releaseFgs();
      final stops = calls
          .where((call) => call.method == 'stopSyncFgs')
          .toList();
      expect(stops, hasLength(1));
      expect((stops.single.arguments as Map)['owner'], startedOwner);
      expect(SyncEngine.fgsActive.value, isFalse);
    });
  }

  test('첫 FGS 시작이 끝나기 전의 두 번째 참조는 시작 결과를 기다린다', () async {
    final startReply = Completer<Object?>();
    handler = (call) async =>
        call.method == 'startSyncFgs' ? startReply.future : true;

    final first = SyncEngine.acquireFgs('first');
    await Future<void>.delayed(Duration.zero);
    expect(calls.where((call) => call.method == 'startSyncFgs'), hasLength(1));

    var secondDone = false;
    final second = SyncEngine.acquireFgs('second').then((_) {
      secondDone = true;
    });
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(secondDone, isFalse);
    expect(SyncEngine.fgsActive.value, isFalse);

    startReply.complete(true);
    await first;
    await second;

    expect(SyncEngine.fgsActive.value, isTrue);
    expect(calls.where((call) => call.method == 'startSyncFgs'), hasLength(1));
  });

  test('중첩 FGS 가 네이티브에서 끝나면 수동 별점은 이유 있는 실패로 돌려준다', () async {
    final reports = [_report('SPP-STOPPED-1'), _report('SPP-STOPPED-2')];
    await SyncEngine.acquireFgs('drain');
    SyncEngine.onNativeFgsStopped(lastOwner());
    expect(SyncEngine.stopRequested, isTrue);

    var lookups = 0;
    var posts = 0;
    final results = await RatingService.submitStandaloneForTest(
      reports,
      5,
      '',
      lookup: (spp) async {
        lookups++;
        return (score: null, cause: '', confirmed: true, exists: true);
      },
      post: (spp, score, cause) async {
        posts++;
      },
    );

    expect(lookups, 0);
    expect(posts, 0);
    expect(
      results.map((item) => item.reportNumber),
      reports.map((report) => report.reportNumber),
    );
    expect(
      results.map((item) => item.status),
      everyElement(RatingBatchItemStatus.failure),
    );
    expect(
      results.map((item) => item.message),
      everyElement(RatingService.backgroundStoppedMessage),
    );
  });

  test('중첩 FGS 가 네이티브에서 끝나면 자동 별점은 첫 미시도 신고만 실패로 돌려준다', () async {
    await SyncEngine.acquireFgs('drain');
    SyncEngine.onNativeFgsStopped(lastOwner());
    expect(SyncEngine.stopRequested, isTrue);

    var lookups = 0;
    var posts = 0;
    final results = await RatingService.submitStandaloneForTest(
      [_report('SPP-AUTO-1'), _report('SPP-AUTO-2')],
      5,
      '',
      lookup: (spp) async {
        lookups++;
        return (score: null, cause: '', confirmed: true, exists: true);
      },
      post: (spp, score, cause) async {
        posts++;
      },
      stopOnFailure: true,
    );

    expect(lookups, 0);
    expect(posts, 0);
    expect(results, hasLength(1));
    expect(results.single.reportNumber, 'SPP-AUTO-1');
    expect(results.single.status, RatingBatchItemStatus.failure);
    expect(results.single.message, RatingService.backgroundStoppedMessage);
  });

  test('호출자가 멈추면 실패 항목 없이 빈 목록으로 끝난다', () async {
    var lookups = 0;
    var posts = 0;
    final results = await RatingService.submitStandaloneForTest(
      [_report('SPP-CANCELLED')],
      5,
      '',
      lookup: (spp) async {
        lookups++;
        return (score: null, cause: '', confirmed: true, exists: true);
      },
      post: (spp, score, cause) async {
        posts++;
      },
      stopOnFailure: true,
      shouldStop: () => true,
    );

    expect(results, isEmpty);
    expect(lookups, 0);
    expect(posts, 0);
  });

  test('수동 별점은 반복 중 FGS 가 끝나면 남은 대상을 이유 있는 실패로 채운다', () async {
    final reports = [
      _report('SPP-MID-1'),
      _report('SPP-MID-2'),
      _report('SPP-MID-3'),
    ];
    final lookups = <String>[];
    final posts = <String>[];
    final results = await RatingService.submitStandaloneForTest(
      reports,
      5,
      '',
      lookup: (spp) async {
        lookups.add(spp);
        final attempts = lookups.where((id) => id == spp).length;
        return (
          score: attempts >= 2 ? 5 : null,
          cause: '',
          confirmed: true,
          exists: true,
        );
      },
      post: (spp, score, cause) async {
        posts.add(spp);
        if (spp == 'SPP-MID-1') SyncEngine.onNativeFgsStopped(lastOwner());
      },
    );

    expect(results, hasLength(3));
    expect(results[0].reportNumber, 'SPP-MID-1');
    expect(results[0].status, RatingBatchItemStatus.success);
    expect(
      results.skip(1).map((item) => item.reportNumber),
      ['SPP-MID-2', 'SPP-MID-3'],
    );
    expect(
      results.skip(1).map((item) => item.status),
      everyElement(RatingBatchItemStatus.failure),
    );
    expect(
      results.skip(1).map((item) => item.message),
      everyElement(RatingService.backgroundStoppedMessage),
    );
    expect(lookups, ['SPP-MID-1', 'SPP-MID-1']);
    expect(posts, ['SPP-MID-1']);
  });

  test('자동 별점은 반복 중 FGS 가 끝나면 다음 대상 1건만 실패로 돌려준다', () async {
    final reports = [
      _report('SPP-MID-1'),
      _report('SPP-MID-2'),
      _report('SPP-MID-3'),
    ];
    final lookups = <String>[];
    final posts = <String>[];
    final results = await RatingService.submitStandaloneForTest(
      reports,
      5,
      '',
      lookup: (spp) async {
        lookups.add(spp);
        final attempts = lookups.where((id) => id == spp).length;
        return (
          score: attempts >= 2 ? 5 : null,
          cause: '',
          confirmed: true,
          exists: true,
        );
      },
      post: (spp, score, cause) async {
        posts.add(spp);
        if (spp == 'SPP-MID-1') SyncEngine.onNativeFgsStopped(lastOwner());
      },
      stopOnFailure: true,
    );

    expect(results, hasLength(2));
    expect(results[0].reportNumber, 'SPP-MID-1');
    expect(results[0].status, RatingBatchItemStatus.success);
    expect(results[1].reportNumber, 'SPP-MID-2');
    expect(results[1].status, RatingBatchItemStatus.failure);
    expect(results[1].message, RatingService.backgroundStoppedMessage);
    expect(lookups, ['SPP-MID-1', 'SPP-MID-1']);
    expect(posts, ['SPP-MID-1']);
  });

  test('유휴 상태의 오래된 중지 표시는 새 별점 제출을 막지 않는다', () async {
    await SyncEngine.acquireFgs('previous');
    SyncEngine.stop();
    expect(SyncEngine.stopRequested, isTrue);
    await SyncEngine.releaseFgs();
    expect(SyncEngine.stopRequested, isTrue);

    var lookups = 0;
    var posts = 0;
    final results = await RatingService.submitStandaloneForTest(
      [_report('SPP-IDLE')],
      5,
      '',
      lookup: (spp) async {
        lookups++;
        return (
          score: lookups >= 2 ? 4 : null,
          cause: '',
          confirmed: true,
          exists: true,
        );
      },
      post: (spp, score, cause) async {
        posts++;
      },
    );

    expect(results.single.status.name, 'success');
    expect(lookups, 2);
    expect(posts, 1);
  });
}
