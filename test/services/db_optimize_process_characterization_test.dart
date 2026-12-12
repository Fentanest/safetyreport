import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/services/sync_engine.dart';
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

CommunityStore? testStore;

Future<CommunityStore> openTestStore() async {
  final dir = await Directory.systemTemp.createTemp('sr_dbopt_character_');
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
  MaintenanceService.resetForTest();
  SyncEngine.openCommunityStoreForTest = null;
  SyncEngine.retryFileForTest = null;
  SyncEngine.rebuildBlocks = null;
  SyncEngine.localAccessAllowed = null;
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

Map<String, dynamic> expectedStats({
  int reused = 0,
  int refetched = 0,
  int changed = 0,
  int forwarded = 0,
  Map<String, dynamic> skipped = const {},
}) => {
  'reused': reused,
  'refetched': refetched,
  'changed': changed,
  'events': 0,
  'forwarded': forwarded,
  'skipped': skipped,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDbDir;
  late Directory tempRawDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDbDir = Directory.systemTemp.createTempSync('sr_dbopt_char_db_');
    await databaseFactory.setDatabasesPath(tempDbDir.path);
    tempRawDir = Directory.systemTemp.createTempSync('sr_dbopt_char_raw_');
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

  test('normal run saves fetched detail and locks meta counters', () async {
    const ids = ['91000001', '91000002'];
    for (final id in ids) {
      await seedReport(id);
    }

    final result = await DbOptimize.processAll(
      sharing: personalOnlyInTest,
      fetchFn: fetch,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );

    expect(result.total, 2);
    expect(result.done, 2);
    expect(result.finished, isTrue);
    expect(result.rest, isNull);
    expect(result.stats, expectedStats(refetched: 2, changed: 2));

    expect(await DbOptimize.readMeta(), {
      'target': mobileParserVersion,
      'cursor': '91000002',
      'done': true,
      'total': 2,
      'stats': expectedStats(refetched: 2, changed: 2),
      'attempts': <String, dynamic>{},
      'holds': <dynamic>[],
      'round': 1,
    });

    final d = await LocalDbService.db;
    final rows = await d.query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ids);
    for (final row in rows) {
      expect(row['처리상태'], '수용');
      expect(row['답변일'], '2026-01-02');
      expect(row['처리내용'], '과태료 40,000원을 부과하였습니다.');
      expect(row['처리기관'], '서울특별시 강서경찰서 교통과');
      expect(row['차량번호'], '12가3456');
      expect(row['신고번호'], 'SPP-2512-${row['ID']}');
    }
    expect(
      (await d.query('report_detail_raw')).map((r) => r['source']).toList(),
      ['backfill', 'backfill'],
    );
  });

  test(
    'transient fetch failure parks a hold and resume completes it',
    () async {
      const id = '91000003';
      await seedReport(id);

      final first = await DbOptimize.processAll(
        sharing: personalOnlyInTest,
        fetchFn: fetchFailure,
        isSyncing: () => false,
        rebuildPending: () async => false,
      );
      expect(first.total, 1);
      expect(first.done, 1);
      expect(first.finished, isFalse);
      expect(first.rest, 'partial');
      expect(first.stats, expectedStats(skipped: {'retry_exceeded': 1}));

      final firstMeta = (await DbOptimize.readMeta())!;
      expect(firstMeta['target'], mobileParserVersion);
      expect(firstMeta['cursor'], '');
      expect(firstMeta['done'], isFalse);
      expect(firstMeta['total'], 1);
      expect(firstMeta['stats'], expectedStats(skipped: {'retry_exceeded': 1}));
      expect(firstMeta['attempts'], <String, dynamic>{});
      expect(firstMeta['holds'], [id]);
      expect(firstMeta['round'], 1);
      final retryAt = DbOptimize.parseNextRetryAt(firstMeta['next_retry_at']);
      expect(retryAt, isNotNull);
      expect(retryAt!.isUtc, isTrue);

      final d = await LocalDbService.db;
      final untouched = (await d.query(
        'reports',
        where: 'ID = ?',
        whereArgs: [id],
      )).single;
      expect(untouched['처리상태'], '답변완료');
      expect(untouched['처리내용'], '');
      expect(await d.query('report_detail_raw'), isEmpty);

      final second = await DbOptimize.processAll(
        sharing: personalOnlyInTest,
        fetchFn: fetch,
        isSyncing: () => false,
        rebuildPending: () async => false,
      );
      expect(second.total, 1);
      expect(second.done, 1);
      expect(second.finished, isTrue);
      expect(second.rest, isNull);
      expect(second.stats, expectedStats(refetched: 1, changed: 1));

      expect(await DbOptimize.readMeta(), {
        'target': mobileParserVersion,
        'cursor': id,
        'done': true,
        'total': 1,
        'stats': expectedStats(
          refetched: 1,
          changed: 1,
          skipped: {'retry_exceeded': 1},
        ),
        'attempts': <String, dynamic>{},
        'holds': <dynamic>[],
        'round': 2,
      });
      final saved = (await d.query(
        'reports',
        where: 'ID = ?',
        whereArgs: [id],
      )).single;
      expect(saved['처리상태'], '수용');
      expect(saved['답변일'], '2026-01-02');
      expect(saved['처리내용'], '과태료 40,000원을 부과하였습니다.');
    },
  );

  test(
    'row conflict is carried without overwrite and resumes next run',
    () async {
      const id = '91000004';
      await seedReport(id);
      await insertRaw(id);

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

      final first = await DbOptimize.processAll(
        sharing: personalOnlyInTest,
        fetchFn: fetchFailure,
        isSyncing: () => false,
        rebuildPending: () async => false,
      );
      expect(first.finished, isFalse);
      expect(first.rest, 'partial');
      expect(first.stats, expectedStats());

      final firstMeta = (await DbOptimize.readMeta())!;
      expect(firstMeta['cursor'], '');
      expect(firstMeta['done'], isFalse);
      expect(firstMeta['holds'], [id]);
      expect(firstMeta['attempts'], <String, dynamic>{});
      expect(firstMeta['round'], 1);

      final d = await LocalDbService.db;
      var row = (await d.query(
        'reports',
        where: 'ID = ?',
        whereArgs: [id],
      )).single;
      expect(row['답변일'], '2026-02-02');
      expect(row['처리상태'], '답변완료');
      expect(row['처리내용'], '');

      final second = await DbOptimize.processAll(
        sharing: personalOnlyInTest,
        fetchFn: fetchFailure,
        isSyncing: () => false,
        rebuildPending: () async => false,
      );
      expect(second.finished, isTrue);
      expect(second.stats, expectedStats(reused: 1, changed: 1));
      expect(await DbOptimize.readMeta(), {
        'target': mobileParserVersion,
        'cursor': id,
        'done': true,
        'total': 1,
        'stats': expectedStats(reused: 1, changed: 1),
        'attempts': <String, dynamic>{},
        'holds': <dynamic>[],
        'round': 2,
      });
      row = (await d.query('reports', where: 'ID = ?', whereArgs: [id])).single;
      expect(row['답변일'], '2026-01-02');
      expect(row['처리상태'], '수용');
    },
  );

  test('missing row is skipped as no_report and still finishes', () async {
    const id = '91000005';
    await seedReport(id);
    await insertRaw(id);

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
    expect(result.total, 1);
    expect(result.done, 1);
    expect(result.finished, isTrue);
    expect(result.rest, isNull);
    expect(result.stats, expectedStats(skipped: {'no_report': 1}));
    expect(await DbOptimize.readMeta(), {
      'target': mobileParserVersion,
      'cursor': id,
      'done': true,
      'total': 1,
      'stats': expectedStats(skipped: {'no_report': 1}),
      'attempts': <String, dynamic>{},
      'holds': <dynamic>[],
      'round': 1,
    });

    final d = await LocalDbService.db;
    expect(await d.query('reports'), isEmpty);
    expect((await d.query('report_detail_raw')).single['ID'], id);
  });

  test('stop after one report keeps the cursor and resumes the tail', () async {
    const ids = ['91000006', '91000007'];
    for (final id in ids) {
      await seedReport(id);
    }
    var stopped = false;

    final first = await DbOptimize.processAll(
      sharing: personalOnlyInTest,
      fetchFn: (id) async {
        stopped = true;
        return fetch(id);
      },
      isSyncing: () => false,
      rebuildPending: () async => false,
      isStopped: () => stopped,
    );
    expect(first.finished, isFalse);
    expect(first.rest, isNull);
    expect(first.done, 0);
    expect(first.stats, expectedStats(refetched: 1, changed: 1));
    expect(await DbOptimize.readMeta(), {
      'target': mobileParserVersion,
      'cursor': '',
      'done': false,
      'total': 2,
      'stats': expectedStats(refetched: 1, changed: 1),
      'attempts': <String, dynamic>{},
      'holds': <dynamic>[],
      'round': 0,
    });

    final d = await LocalDbService.db;
    final afterFirst = (await d.query(
      'reports',
      where: 'ID = ?',
      whereArgs: [ids.first],
    )).single;
    expect(afterFirst['처리상태'], '수용');
    final untouched = (await d.query(
      'reports',
      where: 'ID = ?',
      whereArgs: [ids.last],
    )).single;
    expect(untouched['처리상태'], '답변완료');

    final second = await DbOptimize.processAll(
      sharing: personalOnlyInTest,
      fetchFn: fetch,
      isSyncing: () => false,
      rebuildPending: () async => false,
      isStopped: () => false,
    );
    expect(second.finished, isTrue);
    expect(second.stats, expectedStats(reused: 1, refetched: 1, changed: 1));
    expect(await DbOptimize.readMeta(), {
      'target': mobileParserVersion,
      'cursor': ids.last,
      'done': true,
      'total': 2,
      'stats': expectedStats(reused: 1, refetched: 2, changed: 2),
      'attempts': <String, dynamic>{},
      'holds': <dynamic>[],
      'round': 1,
    });
  });

  test('saveReparsed exposes SaveTransient for an unavailable store', () async {
    const id = '91000008';
    await seedReport(id);
    final base = await LocalDbService.readReparseBase(id);

    await expectLater(
      DbOptimize.saveReparsed(
        reportFor(id),
        '자동차·교통위반-신호위반',
        'traffic',
        preRead: base,
        sharing: personalOnlyInTest,
        openStore: () async => null,
      ),
      throwsA(
        isA<SaveTransient>().having(
          (e) => e.note,
          'note',
          'community_store_unavailable',
        ),
      ),
    );
  });

  test('saveReparsed exposes ReparseConflict and ReparseSkipped', () async {
    const id = '91000009';
    await seedReport(id);
    var base = await LocalDbService.readReparseBase(id);
    final d = await LocalDbService.db;
    await d.update(
      'reports',
      {'처리내용': '다른 곳에서 저장'},
      where: 'ID = ?',
      whereArgs: [id],
    );

    await expectLater(
      DbOptimize.saveReparsed(
        reportFor(id),
        '자동차·교통위반-신호위반',
        'traffic',
        preRead: base,
        sharing: personalOnlyInTest,
      ),
      throwsA(
        isA<ReparseConflict>().having(
          (e) => e.reason,
          'reason',
          'row_changed:처리내용',
        ),
      ),
    );

    base = await LocalDbService.readReparseBase(id);
    await d.delete('reports', where: 'ID = ?', whereArgs: [id]);
    await expectLater(
      DbOptimize.saveReparsed(
        reportFor(id),
        '자동차·교통위반-신호위반',
        'traffic',
        preRead: base,
        sharing: personalOnlyInTest,
      ),
      throwsA(
        isA<ReparseSkipped>().having((e) => e.reason, 'reason', 'no_report'),
      ),
    );
  });

  test('next_retry_at payload is UTC ISO 8601', () {
    final moment = DateTime.utc(2026, 3, 4, 5, 6, 7);
    final encoded = DbOptimize.formatNextRetryAt(moment);
    expect(encoded, '2026-03-04T05:06:07.000Z');
    expect(DbOptimize.parseNextRetryAt(encoded), moment);
    expect(DbOptimize.parseNextRetryAt(''), isNull);
    expect(
      jsonEncode({'next_retry_at': encoded}),
      '{"next_retry_at":"2026-03-04T05:06:07.000Z"}',
    );
  });
}
