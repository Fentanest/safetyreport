import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// OPTLINK-BACKFILL-SCOPE: 개인 사진 저장은 공유 결과와 무관하게 확정된다.
//
// 공유 쪽은 사진 채움 진입의 필수 인자(PhotoShareGate)로만 정해진다.
// 공유 갱신 실패 → 공유 pending(intent)으로만 남고, 개인 사진 행을 되돌리지 않는다.
// 서비스가 설치되지 않은 isolate(PhotoShareWithoutService)는 연동 안 함과 다르다:
// 폰의 선택 기록을 읽어 연동 안 한 폰은 흔적 0, 연동한 폰은 재시도 의도만 남긴다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/optlink_sharing_fake.dart';
import '../support/default_community_store.dart';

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
    _report(
      '1',
      date: _daysAgo(10),
      photos: 'https://x/a.jpg\nhttps://x/b.jpg',
    ),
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
    await prepareDefaultCommunityStore();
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
    MaintenanceService.mayQueryWithoutServiceForTest = null;
    await _resetDb();
  });

  ({List<String> refreshed, List<String> queued}) watchShare({
    bool queueFails = false,
  }) {
    final refreshed = <String>[];
    final queued = <String>[];
    MaintenanceService.refreshSharedEstimateForTest = (id) async {
      refreshed.add(id);
    };
    MaintenanceService.queueRetryForTest = (id, reason) async {
      if (queueFails) throw const FileSystemException('disk full');
      queued.add('$id:$reason');
    };
    return (refreshed: refreshed, queued: queued);
  }

  test('공유 활성: 갱신·재시도 의도까지 실패해도 개인 사진은 남는다', () async {
    await _seed();
    MaintenanceService.refreshSharedEstimateForTest = (_) async =>
        throw StateError('journal unavailable');
    MaintenanceService.queueRetryForTest = (_, _) async =>
        throw const FileSystemException('disk full');
    final result = await MaintenanceService.backfillMissing(
      fetch: _fetch,
      share: PhotoShareWithService(
        FakeBackfillSharing(active: true, mayQuery: true),
      ),
    );
    // 개인 저장은 끝났으므로 채움으로 센다(공유 실패는 별도).
    expect(result.filled, 2);
    expect(result.shareFailed, 2);
    expect(result.personalFailed, 0);
    for (final id in ['1', '2']) {
      final row = await _row(id);
      expect(row['사진_촬영수'], isNotNull, reason: '개인 저장은 되돌리지 않는다');
      expect(row['사진_첫촬영'], isNotNull);
    }
    expect(MaintenanceService.backfillLogLines(result), [
      '사진 촬영 시각을 다시 확인해 2건을 채웠어요.',
      "공유 2건은 올리지 못했어요. '전체 재동기화'를 누르면 다시 올려요.",
    ]);
  });

  test('공유 활성: 갱신 실패·의도 기록 성공이면 사진은 남고 채움으로 센다', () async {
    await _seed();
    final queued = <String>[];
    MaintenanceService.refreshSharedEstimateForTest = (_) async =>
        throw StateError('journal unavailable');
    MaintenanceService.queueRetryForTest = (id, reason) async =>
        queued.add('$id:$reason');
    final result = await MaintenanceService.backfillMissing(
      fetch: _fetch,
      share: PhotoShareWithService(
        FakeBackfillSharing(active: true, mayQuery: true),
      ),
    );
    expect(result.filled, 2);
    expect(result.shareFailed, 0);
    expect(queued, hasLength(2));
    expect((await _row('1'))['사진_촬영수'], isNotNull);
  });

  test('공유 비활성: 공유 갱신을 시도하지 않고 사진만 저장한다', () async {
    await _seed();
    final w = watchShare();
    final result = await MaintenanceService.backfillMissing(
      fetch: _fetch,
      share: PhotoShareWithService(FakeBackfillSharing()),
    );
    expect(result.filled, 2);
    expect(w.refreshed, isEmpty, reason: '비활성에서는 공유 경로 실행 0');
    expect(w.queued, isEmpty, reason: '연동 안 한 폰은 재시도 의도도 남기지 않는다');
    expect((await _row('1'))['사진_촬영수'], isNotNull);
    expect(MaintenanceService.backfillLogLines(result), [
      '사진 촬영 시각을 다시 확인해 2건을 채웠어요.',
    ]);
  });

  test('서비스 없는 isolate · 연동 안 한 폰: 공유 흔적 0, 사진은 확정', () async {
    await _seed();
    final w = watchShare();
    MaintenanceService.mayQueryWithoutServiceForTest = () async => false;
    final result = await MaintenanceService.backfillMissing(
      fetch: _fetch,
      share: PhotoShareGate.of(null),
    );
    expect(result.filled, 2);
    expect(result.sharePendingWithoutService, 0);
    expect(w.refreshed, isEmpty);
    expect(w.queued, isEmpty);
    expect((await _row('2'))['사진_촬영수'], isNotNull);
    expect(await LocalDbService.pendingPhotoRows(), isEmpty);
  });

  test('서비스 없는 isolate · 연동한 폰: 관측 발급 0, 재시도 의도만 남긴다', () async {
    await _seed();
    final w = watchShare();
    MaintenanceService.mayQueryWithoutServiceForTest = () async => true;
    final result = await MaintenanceService.backfillMissing(
      fetch: _fetch,
      share: PhotoShareGate.of(null),
    );
    expect(result.filled, 2);
    expect(result.sharePendingWithoutService, 2);
    expect(result.shareFailed, 0);
    expect(w.refreshed, isEmpty, reason: '서비스 없이 관측을 발급하지 않는다');
    expect(w.queued, [
      '2:${MaintenanceService.photoBackfillRetryReason}',
      '1:${MaintenanceService.photoBackfillRetryReason}',
    ]);
  });

  test('서비스 없는 isolate · 선택 기록 읽기 실패: 연동 여부를 추정하지 않고 중립 의도만 남긴다', () async {
    await _seed();
    final w = watchShare();
    MaintenanceService.mayQueryWithoutServiceForTest = () async =>
        throw StateError('prefs broken');
    final result = await MaintenanceService.backfillMissing(
      fetch: _fetch,
      share: PhotoShareGate.of(null),
    );
    // 연동한 폰으로 세지 않는다(추정 금지) — 판정 못 함으로 따로 센다.
    expect(result.sharePendingWithoutService, 0);
    expect(result.shareUndetermined, 2);
    expect(w.refreshed, isEmpty, reason: '관측 발급 0');
    // 연동과 무관한 중립 재시도 의도만 남는다(다음 동기화가 그때의 판정으로 정한다).
    expect(w.queued, [
      '2:${MaintenanceService.photoBackfillRetryReason}',
      '1:${MaintenanceService.photoBackfillRetryReason}',
    ]);
  });

  test('서비스 없는 isolate: 기본 선택 판정(로컬 기록)으로 연동 안 한 폰을 가린다', () async {
    // 시험 주입 없이 제품 기본 판정(mayQuerySharingBackground)을 탄다.
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await _seed();
    final w = watchShare();
    final result = await MaintenanceService.backfillMissing(
      fetch: _fetch,
      share: PhotoShareGate.of(null),
    );
    expect(result.filled, 2);
    expect(result.sharePendingWithoutService, 0);
    expect(w.queued, isEmpty, reason: '선택 기록이 없는 폰은 흔적 0');
  });

  test('PhotoShareGate.of: 설치된 서비스가 있으면 그 서비스로 판정한다', () {
    final service = FakeBackfillSharing();
    final gate = PhotoShareGate.of(service);
    expect(gate, isA<PhotoShareWithService>());
    expect((gate as PhotoShareWithService).sharing, same(service));
    expect(PhotoShareGate.of(null), isA<PhotoShareWithoutService>());
  });

  test('작업 문구: 공유 실패는 사용자가 할 일을 앞에 두고, 연동 안 한 폰에는 공유 말이 없다', () async {
    await _seed();
    watchShare(queueFails: true);
    MaintenanceService.refreshSharedEstimateForTest = (_) async =>
        throw StateError('journal unavailable');
    await MaintenanceService.startPhotoBackfill(
      fetch: _fetch,
      interval: Duration.zero,
      syncing: () => false,
      wait: true,
      share: PhotoShareWithService(
        FakeBackfillSharing(active: true, mayQuery: true),
      ),
    );
    final job = MaintenanceService.photoJob.value!;
    expect(job.state, 'completed');
    expect(job.message, "2건 채움, 공유 2건은 올리지 못했어요. '전체 재동기화'를 누르면 다시 올려요");

    await _resetDb();
    await _seed();
    watchShare();
    MaintenanceService.mayQueryWithoutServiceForTest = () async => false;
    await MaintenanceService.startPhotoBackfill(
      fetch: _fetch,
      interval: Duration.zero,
      syncing: () => false,
      wait: true,
      share: PhotoShareGate.of(null),
    );
    expect(MaintenanceService.photoJob.value!.message, '2건 채움');
  });

  test('판정 읽기 실패: 재시도 의도를 기록하고 사진은 확정한다', () async {
    await _seed();
    final w = watchShare();
    final result = await MaintenanceService.backfillMissing(
      fetch: _fetch,
      share: PhotoShareWithService(_UnreadableSharing()),
    );
    expect(result.filled, 2);
    // 갱신은 시도하지 않고 의도만 기록한다(다음 동기화가 실제로 다시 시도).
    expect(w.refreshed, isEmpty);
    expect(w.queued, [
      '2:${MaintenanceService.photoBackfillRetryReason}',
      '1:${MaintenanceService.photoBackfillRetryReason}',
    ]);
    expect(result.shareFailed, 0);
    expect((await _row('1'))['사진_촬영수'], isNotNull);
  });

  test('판정 읽기 실패 + 의도 기록 실패: 공유 실패로 센다(대기로 보이지 않는다)', () async {
    await _seed();
    final w = watchShare(queueFails: true);
    final result = await MaintenanceService.backfillMissing(
      fetch: _fetch,
      share: PhotoShareWithService(_UnreadableSharing()),
    );
    expect(result.filled, 2, reason: '개인 저장은 확정');
    expect(result.shareFailed, 2);
    expect(w.refreshed, isEmpty);
    expect((await _row('1'))['사진_촬영수'], isNotNull);
  });
}
