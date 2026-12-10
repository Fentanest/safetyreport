// 이슈 173 (D596·D597): 동기화의 「끝난 신고까지 모두 확인」 옵션과 기본 멈춤 기준.
//
// 기본(체크 안 함)은 목록 최신순으로 읽다가,
//  1) 한 페이지가 모두 「폰에 있고 폰에 저장된 상태와 같은 끝난 신고」이고
//  2) 그 페이지가 폰에 처리 중으로 남은 가장 오래된 신고의 신고일보다 더 오래된 구간이면
// 그 페이지를 마치고 멈춘다. 알림으로 도는 목록 읽기도 같은 기준이다.
// 처음 동기화(폰에 신고 0건)와 체크한 경우는 끝까지 읽는다.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart'
    show backgroundCaptureJudge;
import 'package:safetyreport/community/sharing/sharing_status.dart'
    show LocalCaptureJudge;
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/capture_judge.dart';
import '../support/kakao_owner.dart';

const _stopLine =
    '처리 중인 신고를 모두 확인해서 여기서 멈췄어요. '
    '끝난 신고까지 보려면 ‘끝난 신고까지 모두 확인’을 켜 주세요.';

String _dateFor(int index) => DateTime(
  2026,
  12,
  31,
).subtract(Duration(days: index)).toIso8601String().split('T').first;

Map<String, dynamic> _item(
  String id,
  int cNow,
  String date, {
  String? number,
}) => {
  'C_NO': id,
  'STTEMNT_NO':
      number ??
      'SPP-2612-${id.hashCode.abs().toString().padLeft(7, '0').substring(0, 7)}',
  'C_A_TITLE': '(자동차·교통위반) 합성 신고',
  'C_NOW': cNow,
  'C_DATE': date,
};

Map<String, dynamic> _detailOf(Map<String, dynamic> item) => {
  'C_NO': item['C_NO'],
  'STTEMNT_NO': item['STTEMNT_NO'],
  'C_A_TITLE': item['C_A_TITLE'],
  'C_NOW': item['C_NOW'],
  'C_DATE': item['C_DATE'],
  'C_A_CONTENTS': '합성 신고 내용',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory dir;
  late CommunityStore store;

  late List<Map<String, dynamic>> serverItems;
  late List<String> pageCalls;
  late List<String> detailCalls;
  late List<String> logs;
  late Set<String> failingDetails;
  var probe = true;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_finished_stop_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = 'sync-stop-fixture';
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    await stampOwner(await LocalDbService.db);
    // 이 시험들은 「이미 목록을 끝까지 한 번 읽은 폰」을 기본으로 본다.
    // 처음 동기화·중단 뒤 재개를 보는 시험은 시작 전에 이 표시를 지운다.
    await LocalDbService.setMeta(SyncEngine.fullListCompletedKey, '1');
    serverItems = [];
    pageCalls = [];
    detailCalls = [];
    logs = [];
    failingDetails = {};
    probe = true;
    final sub = SyncEngine.events.listen((e) => logs.add(e.message));
    addTearDown(sub.cancel);
    StandaloneApiService.listForTest = (start, end) async {
      // 첫 호출은 fetchTotalCount 의 건수 확인(1,1)이다.
      if (probe) {
        probe = false;
        return {
          'totalCnt': serverItems.length,
          'result': serverItems.isEmpty ? <dynamic>[] : [serverItems.first],
        };
      }
      pageCalls.add('$start-$end');
      return {
        'totalCnt': serverItems.length,
        'result': serverItems.sublist(start - 1, end),
      };
    };
    StandaloneApiService.detailForTest = (id) async {
      detailCalls.add(id);
      if (failingDetails.contains(id)) {
        throw const FormatException('synthetic detail failure');
      }
      final item = serverItems.firstWhere((i) => i['C_NO'] == id);
      final detail = _detailOf(item);
      return (result: detail, envelope: {'result': detail});
    };
  });

  tearDown(() async {
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<void> seedReport(
    String id, {
    required String status,
    required String date,
    required bool finished,
  }) async {
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': id,
      '상태': status,
      '신고번호':
          'SPP-2612-${id.hashCode.abs().toString().padLeft(7, '0').substring(0, 7)}',
      '신고명': '합성 신고',
      '신고일': date,
      '처리상태': status,
      '종결여부': finished ? 'Y' : 'N',
      '보완_미응답': 'N',
      '만족도조사여부': '참여 가능',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    if (finished) {
      // 상세 원본이 있으면 목록 상태가 같은 끝난 신고를 다시 받지 않는다(shouldRefetchListItem).
      await db.insert('report_detail_raw', {
        'ID': id,
        'raw_zlib': Uint8List(0),
        'raw_sha256': '',
        'raw_size': 0,
        'fetched_at': '2026-12-01T00:00:00Z',
        'source': 'test',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
  }

  /// 여러 건을 한 batch 로 넣어 260건짜리 시험이 기본 30초를 넘지 않게 한다.
  Future<void> seedFinishedBulk(
    List<Map<String, dynamic>> items, {
    Set<int> skip = const {},
  }) async {
    final db = await LocalDbService.db;
    final batch = db.batch();
    for (var i = 0; i < items.length; i++) {
      if (skip.contains(i)) continue;
      final id = items[i]['C_NO'] as String;
      batch.insert('reports', {
        'ID': id,
        '상태': '답변완료',
        '신고번호': items[i]['STTEMNT_NO'],
        '신고명': '합성 신고',
        '신고일': _dateFor(i),
        '처리상태': '답변완료',
        '종결여부': 'Y',
        '보완_미응답': 'N',
        '만족도조사여부': '참여 가능',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      batch.insert('report_detail_raw', {
        'ID': id,
        'raw_zlib': Uint8List(0),
        'raw_sha256': '',
        'raw_size': 0,
        'fetched_at': '2026-12-01T00:00:00Z',
        'source': 'test',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<SyncRunResult> sync({
    bool fullSync = false,
    bool readAllFinished = false,
    Set<String> listTargets = const {},
    Set<int>? listYears,
    LocalCaptureJudge? sharing,
  }) async {
    logs.clear();
    final result = await SyncEngine.start(
      fullSync: fullSync,
      readAllFinished: readAllFinished,
      listTargets: listTargets,
      listYears: listYears,
      sharing: sharing ?? personalOnlyInTest,
      backgroundWorker: true,
    );
    await Future<void>.delayed(Duration.zero);
    return result;
  }

  Future<void> clearFullListCompleted() =>
      LocalDbService.deleteMeta(SyncEngine.fullListCompletedKey);

  Future<bool> isFullListCompleted() async =>
      await LocalDbService.getMeta(SyncEngine.fullListCompletedKey) == '1';

  test(
    'default stops after a page that is only unchanged finished reports',
    () async {
      // 폰에 120건이 모두 저장된 끝난 신고이고, 처리 중인 신고가 없다 → 첫 페이지에서 멈춘다.
      serverItems = [
        for (var i = 0; i < 120; i++)
          _item('FIN${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems);

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(result.listComplete, isTrue);
      expect(pageCalls, ['1-50']);
      expect(logs, contains(_stopLine));
      expect(detailCalls, isEmpty);
      // 멈춘 성공 실행도 「끝까지 읽음」 표시를 유지한다(다음에도 빠르게 멈출 수 있다).
      expect(await isFullListCompleted(), isTrue);
    },
  );

  test(
    'keeps reading to refresh an older report that is still in progress',
    () async {
      // 앞 페이지는 끝난 신고뿐이지만, 폰에는 처리 중인데 서버에서는 끝난(답변완료) 신고가
      // 더 아래(100번째)에 있다. 조건 2(가장 오래된 처리 중 신고의 신고일) 때문에 그 아래까지
      // 읽고, 조건 1(폰 상태와 같은 끝난 신고)이 맞지 않아 그 신고를 갱신한다.
      serverItems = [
        for (var i = 0; i < 120; i++)
          _item('MIX${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems.sublist(0, 100));
      await seedReport(
        serverItems[100]['C_NO'] as String,
        status: '처리중',
        date: _dateFor(100),
        finished: false,
      );

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(pageCalls, ['1-50', '51-100', '101-120']);
      expect(detailCalls, contains(serverItems[100]['C_NO']));
      expect(logs, isNot(contains(_stopLine)));
    },
  );

  test(
    'does not stop on a page with a changed finished report and refreshes it',
    () async {
      // 폰에는 '수용'으로 저장된 끝난 신고가 서버 목록에서 '일부수용'으로 바뀌었다.
      // 이 페이지는 「폰 상태와 같은 끝난 신고」만 있는 페이지가 아니므로 멈추지 않고 갱신한다.
      serverItems = [
        for (var i = 0; i < 60; i++)
          _item(
            'CHG${i.toString().padLeft(4, '0')}',
            i == 0 ? 11 : 10,
            _dateFor(i),
          ),
      ];
      await seedFinishedBulk(serverItems);
      await seedReport(
        serverItems[0]['C_NO'] as String,
        status: '수용',
        date: _dateFor(0),
        finished: true,
      );

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(pageCalls, ['1-50', '51-60']);
      expect(detailCalls, [serverItems[0]['C_NO']]);
      expect(logs, contains(_stopLine));
    },
  );

  test(
    'does not stop before the oldest in-progress date even when it is gone from the server list',
    () async {
      // 서버 목록에는 없는 오래된 처리 중 신고가 폰에 하나 남아 있다.
      // 그 신고일보다 더 오래된 구간에 들어설 때까지(3페이지) 멈추지 않고, 4페이지는 읽지 않는다.
      serverItems = [
        for (var i = 0; i < 151; i++)
          _item('OLD${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems);
      await seedReport(
        'GHOST-OPEN',
        status: '처리중',
        date: _dateFor(120),
        finished: false,
      );

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(pageCalls, ['1-50', '51-100', '101-150']);
      expect(logs, contains(_stopLine));
    },
  );

  test(
    'does not stop when an in-progress report has no readable report date',
    () async {
      // 처리 중 신고 하나의 신고일이 비어 있으면 그 신고의 구간을 알 수 없다.
      // 빈 값을 '처리 중 없음'으로 읽어 일찍 멈추지 않도록 이번 실행은 끝까지 읽는다.
      serverItems = [
        for (var i = 0; i < 60; i++)
          _item('NOD${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems);
      await seedReport('NO-DATE', status: '처리중', date: '', finished: false);

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(pageCalls, ['1-50', '51-60']);
      expect(logs, isNot(contains(_stopLine)));
    },
  );

  test('uses the real portal date format with time when comparing', () async {
    // 포털 목록 C_DATE는 'yyyy-MM-dd HH:mm'(official-app-read-api.md:53)이고,
    // 목록 저장은 그 첫 토큰만 reports.신고일로 쓴다(standalone_parser.dart:165).
    // 실제와 같은 시각 포함 값을 넣어도 첫 페이지에서 멈춘다.
    serverItems = [
      for (var i = 0; i < 60; i++)
        _item(
          'TIM${i.toString().padLeft(4, '0')}',
          10,
          '${_dateFor(i)} 09:15:00',
        ),
    ];
    await seedFinishedBulk(serverItems);

    final result = await sync();

    expect(result.failed, isFalse, reason: result.errorMessage);
    expect(pageCalls, ['1-50']);
    expect(logs, contains(_stopLine));
  });

  test(
    'normalizes dot/slash dates before comparing the in-progress date',
    () async {
      // 옛 행·가져오기 자료가 점·슬래시 형식을 써도 같은 날짜로 비교한다.
      // 서버 목록은 점+시각, 폰의 처리 중 신고는 슬래시다.
      serverItems = [
        for (var i = 0; i < 151; i++)
          _item(
            'DOT${i.toString().padLeft(4, '0')}',
            10,
            '${_dateFor(i).replaceAll('-', '.')} 09:15:00',
          ),
      ];
      await seedFinishedBulk(serverItems);
      await seedReport(
        'SLASH-OPEN',
        status: '처리중',
        date: _dateFor(120).replaceAll('-', '/'),
        finished: false,
      );

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(pageCalls, ['1-50', '51-100', '101-150']);
      expect(logs, contains(_stopLine));
    },
  );

  test('first sync with nothing on the phone reads the whole list', () async {
    await clearFullListCompleted();
    serverItems = [
      for (var i = 0; i < 60; i++)
        _item('NEW${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
    ];

    final result = await sync();

    expect(result.failed, isFalse, reason: result.errorMessage);
    expect(result.listComplete, isTrue);
    expect(pageCalls, ['1-50', '51-60']);
    expect(logs, isNot(contains(_stopLine)));
    expect(await isFullListCompleted(), isTrue);
  });

  test('checked option reads the whole list even when it could stop', () async {
    serverItems = [
      for (var i = 0; i < 60; i++)
        _item('ALL${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
    ];
    await seedFinishedBulk(serverItems);

    final unchecked = await sync();
    expect(unchecked.listComplete, isTrue);
    expect(pageCalls, ['1-50']);

    pageCalls.clear();
    probe = true;
    detailCalls.clear();
    final checked = await sync(readAllFinished: true);
    expect(checked.failed, isFalse, reason: checked.errorMessage);
    expect(pageCalls, ['1-50', '51-60']);
    expect(logs, isNot(contains(_stopLine)));
  });

  test(
    'notification listing read keeps reading until the target is found',
    () async {
      // 알림이 가리킨 신고가 폰에 없으면 그 신고를 찾을 때까지 멈추지 않는다.
      serverItems = [
        for (var i = 0; i < 120; i++)
          _item('NTF${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems, skip: {70});
      const target = 'SPP-2612-0070000';
      serverItems[70] = _item(
        serverItems[70]['C_NO'] as String,
        10,
        _dateFor(70),
        number: target,
      );
      await StandalonePendingQueueStore.append([target]);

      await StandaloneAutoSyncService.drainIfPending(
        sharing: personalOnlyInTest,
        backgroundWorker: true,
      );

      // 찾은 페이지(2)를 지나 다음 페이지에서 멈춘다.
      expect(pageCalls, ['1-50', '51-100', '101-120']);
      expect(detailCalls, contains(serverItems[70]['C_NO']));
      expect(logs, contains(_stopLine));
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(StandalonePendingQueueStore.read(prefs), isNot(contains(target)));
    },
  );

  test(
    'notification listing read reads all when the target is not in the list',
    () async {
      serverItems = [
        for (var i = 0; i < 60; i++)
          _item('NTA${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems);
      const missing = 'SPP-2612-9999999';
      await StandalonePendingQueueStore.append([missing]);

      await StandaloneAutoSyncService.drainIfPending(
        sharing: personalOnlyInTest,
        backgroundWorker: true,
      );

      expect(pageCalls, ['1-50', '51-60']);
      expect(logs, isNot(contains(_stopLine)));
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(StandalonePendingQueueStore.read(prefs), contains(missing));
    },
  );

  test(
    'an interrupted first sync is completed by the next default sync',
    () async {
      // 앞선 실행이 60건만 받고 끝난 폰(끝까지 읽음 표시 없음)에서
      // 기본 동기화가 나머지 60건을 받는다.
      await clearFullListCompleted();
      serverItems = [
        for (var i = 0; i < 120; i++)
          _item('INT${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems.sublist(0, 60));

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(pageCalls, ['1-50', '51-100', '101-120']);
      expect(detailCalls, hasLength(60));
      expect(logs, isNot(contains(_stopLine)));
      expect(await isFullListCompleted(), isTrue);
    },
  );

  test(
    'a report missing below the read pages is fetched when no full list was completed',
    () async {
      await clearFullListCompleted();
      serverItems = [
        for (var i = 0; i < 120; i++)
          _item('MIS${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems, skip: {80});

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(pageCalls, ['1-50', '51-100', '101-120']);
      expect(detailCalls, contains(serverItems[80]['C_NO']));
      expect(
        await LocalDbService.getReport(serverItems[80]['C_NO'] as String),
        isNotNull,
      );
    },
  );

  test(
    'a failed detail clears the full-list mark and the next sync fetches it',
    () async {
      // 이번 실행이 상세 한 건을 못 받으면 「다음 동기화 때 다시 받아요」가 사실이어야 한다.
      await clearFullListCompleted();
      serverItems = [
        for (var i = 0; i < 60; i++)
          _item('ERR${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems.sublist(0, 50));
      final failedId = serverItems[55]['C_NO'] as String;
      failingDetails = {failedId};

      final first = await sync();

      expect(first.errors, 1);
      expect(await isFullListCompleted(), isFalse);
      expect(logs, contains('[주의] 신고 1건의 내용을 받지 못했어요. 다음 동기화 때 다시 받아요.'));

      failingDetails = {};
      pageCalls.clear();
      probe = true;
      detailCalls.clear();
      final second = await sync();

      expect(second.failed, isFalse, reason: second.errorMessage);
      expect(pageCalls, ['1-50', '51-60']);
      expect(detailCalls, contains(failedId));
      expect(await LocalDbService.getReport(failedId), isNotNull);
      expect(await isFullListCompleted(), isTrue);
    },
  );

  test(
    'an old finished report with a recapture intent keeps the sync reading',
    () async {
      // 별점 제출 등으로 남은 재캡처 의도는 오래된 끝난 신고에 붙는다.
      // 그 신고를 목록에서 만나 다시 받을 때까지 멈추지 않는다.
      serverItems = [
        for (var i = 0; i < 120; i++)
          _item('RAT${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems);
      final retryId = serverItems[90]['C_NO'] as String;
      await SyncEngine.queueRatingRecapture(retryId);

      // 재캡처 의도 제거는 공유 판정이 정해졌을 때 일어난다(D235).
      final result = await sync(sharing: backgroundCaptureJudge(store: store));

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(pageCalls, ['1-50', '51-100', '101-120']);
      expect(detailCalls, contains(retryId));
      expect(
        await CaptureRetryStore.captureRetryIds(SyncEngine.retryFileForTest!),
        isEmpty,
      );
    },
  );

  test('checked option finishes an incomplete first sync', () async {
    await clearFullListCompleted();
    serverItems = [
      for (var i = 0; i < 120; i++)
        _item('CHK${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
    ];
    await seedFinishedBulk(serverItems.sublist(0, 60));

    final result = await sync(readAllFinished: true);

    expect(result.failed, isFalse, reason: result.errorMessage);
    expect(pageCalls, ['1-50', '51-100', '101-120']);
    expect(detailCalls, hasLength(60));
    expect(await isFullListCompleted(), isTrue);
  });

  test(
    'n1: absent recapture intent is resolved after full list traversal so next default sync stops early',
    () async {
      final diagLines = <String>[];
      final previousEnabled = RuntimeDiagnostics.enabled;
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.enabled = true;
      RuntimeDiagnostics.sink = diagLines.add;
      addTearDown(() {
        RuntimeDiagnostics.enabled = previousEnabled;
        RuntimeDiagnostics.sink = previousSink;
      });

      serverItems = [
        for (var i = 0; i < 120; i++)
          _item('ABS${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems);
      await SyncEngine.queueRatingRecapture('MISSING-999');

      // 1st run: cannot stop early because MISSING-999 is not seen; reads all pages and resolves it.
      final first = await sync();
      expect(first.failed, isFalse, reason: first.errorMessage);
      expect(pageCalls, ['1-50', '51-100', '101-120']);
      expect(logs, isNot(contains(_stopLine)));
      expect(
        logs.any((l) => l.contains('재캡처') || l.contains('목록에 없는')),
        isFalse,
      );
      expect(logs.any((l) => l.contains('MISSING-999')), isFalse);
      final resolutionLines = diagLines.where((line) {
        if (!line.startsWith('${RuntimeDiagnostics.tag} ')) return false;
        final payload =
            jsonDecode(line.substring('${RuntimeDiagnostics.tag} '.length))
                as Map<String, dynamic>;
        return payload['event'] == 'channel' &&
            payload['stage'] == 'result' &&
            payload['phase'] == 'capture_retry_resolution' &&
            payload['code'] == 'absent_from_official_list';
      }).toList();
      expect(resolutionLines, hasLength(1));
      expect(resolutionLines.single.contains('MISSING-999'), isFalse);
      expect(
        RuntimeDiagnostics.knownShareStartCode('capture_retry_resolution'),
        isNull,
      );
      expect(
        RuntimeDiagnostics.knownShareStartCode('absent_from_official_list'),
        isNull,
      );
      expect(
        await CaptureRetryStore.captureRetryIds(SyncEngine.retryFileForTest!),
        isEmpty,
      );
      final eventsDir = Directory('${SyncEngine.retryFileForTest!.path}.events-v1');
      final acks = [
        for (final entry in eventsDir.listSync().whereType<File>())
          if (entry.path.endsWith('.json'))
            jsonDecode(await entry.readAsString()) as Map<String, dynamic>,
      ].where((r) => r['kind'] == 'ack').toList();
      expect(acks, hasLength(1));
      expect(acks.single['source_report_id'], 'MISSING-999');
      expect(acks.single['outcome'], 'absent_from_official_list');

      // 2nd run: now that MISSING-999 is resolved, default sync stops after page 1.
      pageCalls.clear();
      probe = true;
      detailCalls.clear();
      final second = await sync();
      expect(second.failed, isFalse, reason: second.errorMessage);
      expect(pageCalls, ['1-50']);
      expect(logs, contains(_stopLine));
    },
  );

  test(
    'n1: list page failure preserves absent recapture intent without resolving it',
    () async {
      final diagLines = <String>[];
      final previousEnabled = RuntimeDiagnostics.enabled;
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.enabled = true;
      RuntimeDiagnostics.sink = diagLines.add;
      addTearDown(() {
        RuntimeDiagnostics.enabled = previousEnabled;
        RuntimeDiagnostics.sink = previousSink;
      });

      serverItems = [
        for (var i = 0; i < 120; i++)
          _item('LPF${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems);
      await SyncEngine.queueRatingRecapture('MISSING-999');

      StandaloneApiService.listForTest = (start, end) async {
        if (probe) {
          probe = false;
          return {'totalCnt': serverItems.length, 'result': [serverItems.first]};
        }
        pageCalls.add('$start-$end');
        if (start == 51) {
          throw const FormatException('synthetic list page failure');
        }
        return {
          'totalCnt': serverItems.length,
          'result': serverItems.sublist(start - 1, end),
        };
      };

      final result = await sync();
      expect(result.failed, isTrue);
      expect(
        await CaptureRetryStore.captureRetryIds(SyncEngine.retryFileForTest!),
        contains('MISSING-999'),
      );
      expect(
        logs.any((l) => l.contains('재캡처') || l.contains('목록에 없는')),
        isFalse,
      );
      final resolutionLines = diagLines.where((line) {
        if (!line.startsWith('${RuntimeDiagnostics.tag} ')) return false;
        final payload =
            jsonDecode(line.substring('${RuntimeDiagnostics.tag} '.length))
                as Map<String, dynamic>;
        return payload['phase'] == 'capture_retry_resolution';
      }).toList();
      expect(resolutionLines, isEmpty);
    },
  );

  test(
    'n1: year-scoped notification read ignores retry intent from another year and preserves it',
    () async {
      serverItems = [
        for (var i = 0; i < 150; i++)
          _item('YRF${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems, skip: {20});
      const target = 'SPP-2606-0020000';
      serverItems[20] = _item(
        serverItems[20]['C_NO'] as String,
        10,
        _dateFor(20),
        number: target,
      );
      // 2024 report with a pending recapture intent in local DB.
      await seedReport(
        'OLD-2024-RETRY',
        status: '답변완료',
        date: '2024-05-10',
        finished: true,
      );
      await SyncEngine.queueRatingRecapture('OLD-2024-RETRY');
      await StandalonePendingQueueStore.append([target]);

      await StandaloneAutoSyncService.drainIfPending(
        sharing: personalOnlyInTest,
        backgroundWorker: true,
      );

      // Page 1 finds target (missing locally, so page 1 cannot stop); page 2 is all finished
      // and 2024 retry intent is outside {2026}, so it stops after page 2 without reading 101-150.
      expect(pageCalls, ['1-50', '51-100']);
      expect(detailCalls, contains(serverItems[20]['C_NO']));
      expect(logs, contains(_stopLine));
      // Year-scoped sync never resolves absent intents; 2024 intent stays pending.
      expect(
        await CaptureRetryStore.captureRetryIds(SyncEngine.retryFileForTest!),
        contains('OLD-2024-RETRY'),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(StandalonePendingQueueStore.read(prefs), isNot(contains(target)));
    },
  );

  test(
    'n2: year-scoped read clears full-list mark before first detail fetch (write-ahead), restores on success, and keeps cleared on failure',
    () async {
      serverItems = [
        for (var i = 0; i < 120; i++)
          _item('WAH${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      await seedFinishedBulk(serverItems, skip: {10});
      const target = 'SPP-2606-0010000';
      final targetId = serverItems[10]['C_NO'] as String;
      serverItems[10] = _item(targetId, 10, _dateFor(10), number: target);
      expect(await isFullListCompleted(), isTrue);

      bool? markDuringFirstDetail;
      final baseDetail = StandaloneApiService.detailForTest!;
      StandaloneApiService.detailForTest = (id) async {
        markDuringFirstDetail ??= await isFullListCompleted();
        return baseDetail(id);
      };

      final ok = await sync(listYears: {2026}, listTargets: {target});
      expect(ok.failed, isFalse, reason: ok.errorMessage);
      expect(detailCalls, [targetId]);
      // Write-ahead: mark was ALREADY cleared before the first detail fetch ran.
      expect(markDuringFirstDetail, isFalse);
      // Restored after completing without missed details.
      expect(await isFullListCompleted(), isTrue);

      // Now simulate a detail failure in a year-scoped read: mark must stay cleared,
      // so the next default sync reads the whole list.
      await seedFinishedBulk(serverItems, skip: {15});
      final failId = serverItems[15]['C_NO'] as String;
      const target2 = 'SPP-2606-0015000';
      serverItems[15] = _item(failId, 10, _dateFor(15), number: target2);
      // Remove target2 from local DB so it is selected as todo.
      await (await LocalDbService.db).delete(
        'reports',
        where: 'ID = ?',
        whereArgs: [failId],
      );
      failingDetails = {failId};
      pageCalls.clear();
      probe = true;
      detailCalls.clear();
      markDuringFirstDetail = null;

      final failedYearSync = await sync(
        listYears: {2026},
        listTargets: {target2},
      );
      expect(failedYearSync.errors, 1);
      expect(markDuringFirstDetail, isFalse);
      expect(await isFullListCompleted(), isFalse);

      // Next default sync sees the cleared mark and reads the full list.
      failingDetails = {};
      pageCalls.clear();
      probe = true;
      detailCalls.clear();
      final recovery = await sync();
      expect(recovery.failed, isFalse, reason: recovery.errorMessage);
      expect(pageCalls, ['1-50', '51-100', '101-120']);
      expect(detailCalls, contains(failId));
      expect(await isFullListCompleted(), isTrue);
    },
  );
}
