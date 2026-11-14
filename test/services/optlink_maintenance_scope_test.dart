// OPTLINK-BACKFILL-SCOPE: 개인 사진 저장은 공유 결과와 무관하게 확정된다.
//
// 주입된 SharingStatusService가 있을 때만 강제 규칙이 동작한다(미주입=기존 동작).
// 공유 갱신 실패 → 공유 pending(intent)으로만 남고, 개인 사진 행을 되돌리지 않는다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/optlink_sharing_fake.dart';

/// mayQueryServer 읽기가 실패하는 판정 — unavailable 경로용.
class _UnreadableSharing extends SharingStatusService {
  @override
  Future<bool> mayQueryServer() async => throw StateError('prefs broken');
}

String _daysAgo(int days) {
  final d = DateTime.now().subtract(Duration(days: days));
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)}';
}

Report _report(String id, {required String date, String photos = ''}) => Report(
  id: id,
  reportNumber: 'SPP-2609-$id',
  name: '불법주정차신고',
  date: date,
  responseDate: '',
  agency: '',
  manager: '',
  status: '처리중',
  result: '처리중',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '',
  law: '',
  location: '',
  occurrenceDate: '',
  occurrenceTime: '',
  reportContent: '',
  processContent: '',
  attachedPhotos: photos,
);

Future<void> _resetDb() async {
  MaintenanceService.resetForTest();
  await LocalDbService.closeDb();
  final dbPath = await LocalDbService.getDbPath();
  await deleteDatabase(dbPath);
  for (final ext in ['-wal', '-shm']) {
    final sidecar = File('$dbPath$ext');
    if (sidecar.existsSync()) await sidecar.delete();
  }
}

Future<Map<String, Object?>> _row(String id) async {
  final d = await LocalDbService.db;
  return (await d.query('reports', where: 'ID = ?', whereArgs: [id])).single;
}

Future<void> _seed() async {
  const entry = '불법주정차신고-기타 불법주정차';
  await LocalDbService.upsertReport(
    _report('1', date: _daysAgo(10), photos: 'https://x/a.jpg\nhttps://x/b.jpg'),
    'parking',
    entry,
  );
  await LocalDbService.upsertReport(
    _report('2', date: _daysAgo(20), photos: 'https://x/c.jpg'),
    'parking',
    entry,
  );
}

Future<String?> _fetch(String url) async => '2026-09-20 23:10:00';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDbDir;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDbDir = Directory.systemTemp.createTempSync('sr_optlink_maint_');
    await databaseFactory.setDatabasesPath(tempDbDir.path);
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (tempDbDir.existsSync()) tempDbDir.deleteSync(recursive: true);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await _resetDb();
  });
  tearDown(() async {
    await _resetDb();
  });

  test('공유 활성: 갱신·재시도 의도까지 실패해도 개인 사진은 남는다', () async {
    await _seed();
    MaintenanceService.refreshSharedEstimateForTest = (_) async =>
        throw StateError('journal unavailable');
    MaintenanceService.queueRetryForTest = (_, _) async =>
        throw const FileSystemException('disk full');
    // 개인 저장은 끝났으므로 채움으로 센다(공유 실패는 별도).
    expect(
      await MaintenanceService.backfillMissing(
        fetch: _fetch,
        sharing: FakeBackfillSharing(active: true, mayQuery: true),
      ),
      2,
    );
    for (final id in ['1', '2']) {
      final row = await _row(id);
      expect(row['사진_촬영수'], isNotNull, reason: '개인 저장은 되돌리지 않는다');
      expect(row['사진_첫촬영'], isNotNull);
    }
  });

  test('공유 활성: 갱신 실패·의도 기록 성공이면 사진은 남고 채움으로 센다', () async {
    await _seed();
    final queued = <String>[];
    MaintenanceService.refreshSharedEstimateForTest = (_) async =>
        throw StateError('journal unavailable');
    MaintenanceService.queueRetryForTest = (id, reason) async =>
        queued.add('$id:$reason');
    expect(
      await MaintenanceService.backfillMissing(
        fetch: _fetch,
        sharing: FakeBackfillSharing(active: true, mayQuery: true),
      ),
      2,
    );
    expect(queued, hasLength(2));
    expect((await _row('1'))['사진_촬영수'], isNotNull);
  });

  test('공유 비활성: 공유 갱신을 시도하지 않고 사진만 저장한다', () async {
    await _seed();
    final refreshed = <String>[];
    MaintenanceService.refreshSharedEstimateForTest = (id) async {
      refreshed.add(id);
      throw StateError('must not be called');
    };
    MaintenanceService.queueRetryForTest = (id, _) async {
      refreshed.add('queue:$id');
    };
    expect(
      await MaintenanceService.backfillMissing(
        fetch: _fetch,
        sharing: FakeBackfillSharing(),
      ),
      2,
    );
    expect(refreshed, isEmpty, reason: '비활성에서는 공유 경로 실행 0');
    expect((await _row('1'))['사진_촬영수'], isNotNull);
  });

  test('주입 없음: 비활성과 구분되는 결과로 공유를 건너뛰고 개인 사진은 확정한다', () async {
    await _seed();
    final refreshed = <String>[];
    MaintenanceService.refreshSharedEstimateForTest = (id) async {
      refreshed.add(id);
    };
    MaintenanceService.queueRetryForTest = (id, _) async {
      refreshed.add('queue:$id');
    };
    // 개인 저장은 끝나므로 채움으로 센다. 공유 후크는 호출하지 않는다.
    expect(await MaintenanceService.backfillMissing(fetch: _fetch), 2);
    expect(refreshed, isEmpty);
    // 비활성(0)과 구분되는 배선 누락 수.
    expect(MaintenanceService.lastSharedUninstalled, 2);
    expect((await _row('1'))['사진_촬영수'], isNotNull);
    expect((await _row('2'))['사진_촬영수'], isNotNull);
    expect(await LocalDbService.pendingPhotoRows(), isEmpty);
  });

  test('주입 없음: 작업은 완료되고 문구에 확인 안 됨이 남는다', () async {
    await _seed();
    await MaintenanceService.startPhotoBackfill(
      fetch: _fetch,
      interval: Duration.zero,
      syncing: () => false,
      wait: true,
    );
    final job = MaintenanceService.photoJob.value!;
    expect(job.state, 'completed');
    expect(job.message, contains('2건 채움'));
    expect(job.message, contains('확인 안 됨'));
    expect(job.message, isNot(contains('다음에 다시')));
    expect((await _row('1'))['사진_촬영수'], isNotNull);
  });

  test('공유 비활성: 건너뜀은 배선 누락과 구분된다', () async {
    await _seed();
    final refreshed = <String>[];
    MaintenanceService.refreshSharedEstimateForTest = (id) async {
      refreshed.add(id);
    };
    MaintenanceService.queueRetryForTest = (id, _) async {
      refreshed.add('queue:$id');
    };
    expect(
      await MaintenanceService.backfillMissing(
        fetch: _fetch,
        sharing: FakeBackfillSharing(),
      ),
      2,
    );
    expect(refreshed, isEmpty);
    expect(MaintenanceService.lastSharedUninstalled, 0);
    expect((await _row('1'))['사진_촬영수'], isNotNull);
  });

  test('판정 읽기 실패: 재시도 의도를 기록하고 사진은 확정한다', () async {
    await _seed();
    final refreshed = <String>[];
    final queued = <String>[];
    MaintenanceService.refreshSharedEstimateForTest = (id) async {
      refreshed.add(id);
    };
    MaintenanceService.queueRetryForTest = (id, reason) async {
      queued.add('$id:$reason');
    };
    expect(
      await MaintenanceService.backfillMissing(
        fetch: _fetch,
        sharing: _UnreadableSharing(),
      ),
      2,
    );
    // 갱신은 시도하지 않고 의도만 기록한다(다음 동기화가 실제로 다시 시도).
    expect(refreshed, isEmpty);
    expect(queued, [
      '2:${MaintenanceService.photoBackfillRetryReason}',
      '1:${MaintenanceService.photoBackfillRetryReason}',
    ]);
    expect((await _row('1'))['사진_촬영수'], isNotNull);
    expect(MaintenanceService.lastSharedUninstalled, 0);
  });
}
