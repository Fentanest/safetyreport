import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/capture_judge.dart';

Map<String, dynamic> envelopeFor(String id) => {
  'resultCode': '0000',
  'result': {
    'C_NO': id,
    'C_NAME': '홍길동',
    'C_EMAIL': 'a@b.c',
    'C_PHONE': '01012345678',
    'C_PHONE2': '010-1234-5678',
    'C_ID': 'fixtureid1',
    'C_NOW': 10,
    'C_A_CONTENTS':
        '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다\n'
        '* 차량번호 : 12가3456\n* 발생일자 : 2026-09-01\n* 발생시각 : 08:00\n신고합니다',
    'RN_ADRES': '서울특별시 강서구 마곡동 1',
    'STTEMNT_NO': 'SPP-2512-$id',
    'C_A_TITLE': '(자동차·교통위반) 신호위반',
    'C_DATE': '2025-12-30 23:40:00',
    'answers': [
      {
        'C_MANAGER_TYPE_NM': '수용',
        'C_MANAGE_CONTENTS': '과태료 40,000원을 부과하였습니다.',
        'C_MANAGE_ORG_NAME': '서울특별시 강서경찰서 교통과',
        'C_MANAGE_MAN': '김담당',
        'C_DATE': '2026-01-02',
      },
    ],
  },
};

Report reportFor(String id) => Report(
  id: id,
  reportNumber: 'SPP-2512-$id',
  name: '(자동차·교통위반) 신호위반',
  date: '2025-12-30',
  responseDate: '2026-01-02',
  agency: '서울특별시 강서경찰서 교통과',
  manager: '김담당',
  status: '답변완료',
  result: '답변완료',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '12가3456',
  law: '',
  location: '',
  occurrenceDate: '',
  occurrenceTime: '',
  reportContent: '',
  processContent: '',
  attachedPhotos: '',
);

Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})> fetch(
  String id,
) async {
  final envelope = envelopeFor(id);
  return (
    result: Map<String, dynamic>.from(envelope['result'] as Map),
    envelope: envelope,
  );
}

Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
fetchFailure(String id) async => throw StateError('temporary failure');

Future<CaptureResult?> noEventCapture(
  Map<String, Object?> adapterInput,
  String id,
) async => const CaptureResult(
  eventId: null,
  eventType: null,
  eligible: false,
  payloadSha256: '',
  sourceRevision: null,
);

CommunityStore? testStore;

Future<CommunityStore> openTestStore() async {
  final dir = await Directory.systemTemp.createTemp('sr_dbopt_runner_');
  return CommunityStore.open(
    scopeRoot: '${dir.path}/scope',
    path: '${dir.path}/community.db',
    factory: databaseFactoryFfi,
  );
}

Future<void> closeTestStore(CommunityStore store) async {
  final path = store.path;
  try {
    await store.db.close();
  } catch (_) {}
  await CommunityStore.closeForTest(path);
  try {
    await Directory(File(path).parent.path).delete(recursive: true);
  } catch (_) {}
}

Future<void> resetDb() async {
  DbOptimize.resetForTest();
  await LocalDbService.closeDb();
  final dbPath = await LocalDbService.getDbPath();
  await deleteDatabase(dbPath);
  for (final ext in ['-wal', '-shm']) {
    final sidecar = File('$dbPath$ext');
    if (sidecar.existsSync()) await sidecar.delete();
  }
  LocalDbService.upgradeLog.clear();
  LocalDbService.upgradeRunning = false;
}

Future<void> seedReport(String id) =>
    LocalDbService.upsertReport(reportFor(id), 'traffic', '자동차·교통위반-신호위반');

Future<void> insertRaw(String id) async {
  final envelope = envelopeFor(id);
  final prepared = prepareRawDetail(envelope);
  final d = await LocalDbService.db;
  await d.insert('report_detail_raw', {
    'ID': id,
    'raw_zlib': compressRawDetail(prepared.canonical),
    'raw_sha256': prepared.sha256,
    'raw_size': prepared.canonical.length,
    'fetched_at': '2026-10-17T12:00:00.000Z',
    'source': 'crawl',
  }, conflictAlgorithm: ConflictAlgorithm.replace);
}

Future<Map<String, dynamic>> meta() async => (await DbOptimize.readMeta())!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDbDir;
  late Directory tempRawDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDbDir = Directory.systemTemp.createTempSync('sr_dbopt_runner_db_');
    await databaseFactory.setDatabasesPath(tempDbDir.path);
    tempRawDir = Directory.systemTemp.createTempSync('sr_dbopt_runner_raw_');
  });

  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (tempDbDir.existsSync()) tempDbDir.deleteSync(recursive: true);
    if (tempRawDir.existsSync()) tempRawDir.deleteSync(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await resetDb();
    DbOptimize.rawFileDirForTest = tempRawDir;
    testStore = await openTestStore();
    DbOptimize.openStoreForTest = () async => testStore;
    DbOptimize.captureForTest = noEventCapture;
    DbOptimize.requestInterval = Duration.zero;
    DbOptimize.waitInterval = const Duration(milliseconds: 1);
  });

  tearDown(() async {
    await resetDb();
    final pending = testStore;
    testStore = null;
    if (pending != null) await closeTestStore(pending);
  });

  group('buildSweepOrder', () {
    test('starts from the beginning without a cursor', () {
      expect(
        buildSweepOrderForTest(
          ids: ['a', 'b', 'c'],
          cursor: '',
          holds: const {},
          attempts: const {},
          holdsOnly: false,
        ),
        ['a', 'b', 'c'],
      );
    });

    test('resumes after the cursor', () {
      expect(
        buildSweepOrderForTest(
          ids: ['a', 'b', 'c'],
          cursor: 'b',
          holds: const {},
          attempts: const {},
          holdsOnly: false,
        ),
        ['c'],
      );
    });

    test('keeps ID order while including pre-cursor holds and attempts', () {
      expect(
        buildSweepOrderForTest(
          ids: ['a', 'b', 'c', 'd'],
          cursor: 'c',
          holds: {'a'},
          attempts: {'b': 1},
          holdsOnly: false,
        ),
        ['a', 'b', 'd'],
      );
    });

    test('holdsOnly sweeps just the holds in ID order', () {
      expect(
        buildSweepOrderForTest(
          ids: ['a', 'b', 'c'],
          cursor: '',
          holds: {'c', 'a'},
          attempts: const {},
          holdsOnly: true,
        ),
        ['a', 'c'],
      );
    });

    test('drops IDs that are missing from the report table', () {
      expect(
        buildSweepOrderForTest(
          ids: ['a', 'b'],
          cursor: '',
          holds: {'z'},
          attempts: {'y': 2},
          holdsOnly: false,
        ),
        ['a', 'b'],
      );
      expect(
        buildSweepOrderForTest(
          ids: ['a', 'b'],
          cursor: '',
          holds: {'z'},
          attempts: const {},
          holdsOnly: true,
        ),
        isEmpty,
      );
    });
  });

  test('stored envelope path tallies reused and changed', () async {
    const id = '92000001';
    await seedReport(id);
    await insertRaw(id);

    final result = await DbOptimize.processAll(
      sharing: personalOnlyInTest,
      fetchFn: fetchFailure,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );

    expect(result.finished, isTrue);
    expect(result.rest, isNull);
    expect(result.stats['reused'], 1);
    expect(result.stats['refetched'], 0);
    expect(result.stats['changed'], 1);
    expect((await meta())['done'], isTrue);
  });

  test('missing stored envelope is refetched and tallied', () async {
    const id = '92000002';
    await seedReport(id);

    final result = await DbOptimize.processAll(
      sharing: personalOnlyInTest,
      fetchFn: fetch,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );

    expect(result.finished, isTrue);
    expect(result.stats['reused'], 0);
    expect(result.stats['refetched'], 1);
    expect(result.stats['changed'], 1);
    expect((await meta())['done'], isTrue);
  });

  test('row skipped at save time is tallied as no_report', () async {
    const id = '92000003';
    await seedReport(id);
    await insertRaw(id);
    DbOptimize.datasetIdForTest = () async => 'test-dataset';

    var deleted = false;
    DbOptimize.openStoreForTest = () async {
      if (!deleted) {
        deleted = true;
        final d = await LocalDbService.db;
        await d.delete('reports', where: 'ID = ?', whereArgs: [id]);
      }
      return testStore;
    };

    final result = await DbOptimize.processAll(
      sharing: personalOnlyInTest,
      fetchFn: fetchFailure,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );

    expect(result.finished, isTrue);
    expect(result.stats['skipped'], {'no_report': 1});
  });

  test('row conflict carries the report to the next round', () async {
    const id = '92000004';
    await seedReport(id);
    await insertRaw(id);
    DbOptimize.datasetIdForTest = () async => 'test-dataset';

    var mutate = true;
    DbOptimize.openStoreForTest = () async {
      if (mutate &&
          StackTrace.current.toString().contains('DbOptimize.saveReparsed')) {
        mutate = false;
        final d = await LocalDbService.db;
        await d.update(
          'reports',
          {'답변일': '2026-02-02'},
          where: 'ID = ?',
          whereArgs: [id],
        );
      }
      return testStore;
    };

    final result = await DbOptimize.processAll(
      sharing: personalOnlyInTest,
      fetchFn: fetchFailure,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );

    expect(result.finished, isFalse);
    expect(result.rest, 'partial');
    expect((await meta())['holds'], [id]);
    expect((await meta())['attempts'], <String, dynamic>{});
  });

  test('unavailable store defers three times then holds', () async {
    const id = '92000005';
    await seedReport(id);
    await insertRaw(id);
    DbOptimize.datasetIdForTest = () async => 'test-dataset';
    DbOptimize.openStoreForTest = () async => null;

    final result = await DbOptimize.processAll(
      sharing: personalOnlyInTest,
      fetchFn: fetchFailure,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );

    expect(result.rest, 'partial');
    expect(result.stats['skipped'], {'retry_exceeded': 1});
    final m = await meta();
    expect(m['holds'], [id]);
    expect(m['attempts'], <String, dynamic>{});
    expect(m['round'], 1);
    expect(DbOptimize.parseNextRetryAt(m['next_retry_at']), isNotNull);
  });

  test('outage threshold rolls back attempts and rests', () async {
    const ids = ['92000006', '92000007'];
    for (final id in ids) {
      await seedReport(id);
      await insertRaw(id);
    }
    DbOptimize.datasetIdForTest = () async => 'test-dataset';
    DbOptimize.openStoreForTest = () async => null;
    DbOptimize.outageThreshold = 2;

    final result = await DbOptimize.processAll(
      sharing: personalOnlyInTest,
      fetchFn: fetchFailure,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );

    expect(result.finished, isFalse);
    expect(result.rest, 'outage');
    expect(result.stats['skipped'], <String, dynamic>{});
    final m = await meta();
    expect(m['attempts'], <String, dynamic>{});
    expect(m['holds'], ids);
    expect(m['cursor'], '');
    expect(m['round'], 1);
    expect(DbOptimize.parseNextRetryAt(m['next_retry_at']), isNotNull);
  });
}
