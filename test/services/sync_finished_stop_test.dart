// 이슈 173 (D596·D597): 동기화의 「끝난 신고까지 모두 확인」 옵션과 기본 멈춤 기준.
//
// 기본(체크 안 함)은 목록 최신순으로 읽다가,
//  1) 한 페이지가 모두 「폰에 있고 폰에 저장된 상태와 같은 끝난 신고」이고
//  2) 그 페이지가 폰에 처리 중으로 남은 가장 오래된 신고의 신고일보다 더 오래된 구간이면
// 그 페이지를 마치고 멈춘다. 알림으로 도는 목록 읽기도 같은 기준이다.
// 처음 동기화(폰에 신고 0건)와 체크한 경우는 끝까지 읽는다.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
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

Map<String, dynamic> _item(String id, int cNow, String date) => {
  'C_NO': id,
  'STTEMNT_NO':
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
    serverItems = [];
    pageCalls = [];
    detailCalls = [];
    logs = [];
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

  Future<void> seedFinished(String id, String date) =>
      seedReport(id, status: '답변완료', date: date, finished: true);

  Future<SyncRunResult> sync({
    bool fullSync = false,
    bool readAllFinished = false,
  }) async {
    logs.clear();
    final result = await SyncEngine.start(
      fullSync: fullSync,
      readAllFinished: readAllFinished,
      sharing: personalOnlyInTest,
      backgroundWorker: true,
    );
    await Future<void>.delayed(Duration.zero);
    return result;
  }

  test(
    'default stops after a page that is only unchanged finished reports',
    () async {
      // 폰에 120건이 모두 저장된 끝난 신고이고, 처리 중인 신고가 없다 → 첫 페이지에서 멈춘다.
      serverItems = [
        for (var i = 0; i < 120; i++)
          _item('FIN${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      for (var i = 0; i < serverItems.length; i++) {
        await seedFinished(serverItems[i]['C_NO'] as String, _dateFor(i));
      }

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(result.listComplete, isTrue);
      expect(pageCalls, ['1-50']);
      expect(logs, contains(_stopLine));
      expect(detailCalls, isEmpty);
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
      for (var i = 0; i < 100; i++) {
        await seedFinished(serverItems[i]['C_NO'] as String, _dateFor(i));
      }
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
      await seedReport(
        serverItems[0]['C_NO'] as String,
        status: '수용',
        date: _dateFor(0),
        finished: true,
      );
      for (var i = 1; i < serverItems.length; i++) {
        await seedFinished(serverItems[i]['C_NO'] as String, _dateFor(i));
      }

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
      // 그 신고일보다 더 오래된 구간에 들어설 때까지(5페이지) 멈추지 않고, 6페이지는 읽지 않는다.
      serverItems = [
        for (var i = 0; i < 260; i++)
          _item('OLD${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
      ];
      for (var i = 0; i < serverItems.length; i++) {
        await seedFinished(serverItems[i]['C_NO'] as String, _dateFor(i));
      }
      await seedReport(
        'GHOST-OPEN',
        status: '처리중',
        date: _dateFor(220),
        finished: false,
      );

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(pageCalls, ['1-50', '51-100', '101-150', '151-200', '201-250']);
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
      for (var i = 0; i < serverItems.length; i++) {
        await seedFinished(serverItems[i]['C_NO'] as String, _dateFor(i));
      }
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
    for (var i = 0; i < serverItems.length; i++) {
      await seedFinished(serverItems[i]['C_NO'] as String, _dateFor(i));
    }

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
        for (var i = 0; i < 260; i++)
          _item(
            'DOT${i.toString().padLeft(4, '0')}',
            10,
            '${_dateFor(i).replaceAll('-', '.')} 09:15:00',
          ),
      ];
      for (var i = 0; i < serverItems.length; i++) {
        await seedFinished(serverItems[i]['C_NO'] as String, _dateFor(i));
      }
      await seedReport(
        'SLASH-OPEN',
        status: '처리중',
        date: _dateFor(220).replaceAll('-', '/'),
        finished: false,
      );

      final result = await sync();

      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(pageCalls, ['1-50', '51-100', '101-150', '151-200', '201-250']);
      expect(logs, contains(_stopLine));
    },
  );

  test('first sync with nothing on the phone reads the whole list', () async {
    serverItems = [
      for (var i = 0; i < 60; i++)
        _item('NEW${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
    ];

    final result = await sync();

    expect(result.failed, isFalse, reason: result.errorMessage);
    expect(result.listComplete, isTrue);
    expect(pageCalls, ['1-50', '51-60']);
    expect(logs, isNot(contains(_stopLine)));
  });

  test('checked option reads the whole list even when it could stop', () async {
    serverItems = [
      for (var i = 0; i < 60; i++)
        _item('ALL${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
    ];
    for (var i = 0; i < serverItems.length; i++) {
      await seedFinished(serverItems[i]['C_NO'] as String, _dateFor(i));
    }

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

  test('notification listing read uses the same stop rule', () async {
    // 알림이 가리킨 신고가 폰에 없어 목록을 읽는 경로(drainIfPending → SyncEngine.start).
    // 끝까지 읽는 선택지는 없고, 기본 멈춤 기준을 그대로 쓴다.
    serverItems = [
      for (var i = 0; i < 60; i++)
        _item('NOTI${i.toString().padLeft(4, '0')}', 10, _dateFor(i)),
    ];
    for (var i = 0; i < serverItems.length; i++) {
      await seedFinished(serverItems[i]['C_NO'] as String, _dateFor(i));
    }
    const missing = 'SPP-2612-9999999';
    await StandalonePendingQueueStore.append([missing]);

    await StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      backgroundWorker: true,
    );

    expect(pageCalls, ['1-50']);
    expect(logs, contains(_stopLine));
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(StandalonePendingQueueStore.read(prefs), contains(missing));
  });
}
