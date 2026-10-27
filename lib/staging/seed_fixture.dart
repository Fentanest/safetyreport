import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import '../services/app_storage_scope.dart';
import '../services/app_prefs_keys.dart';
import '../services/local_db_service.dart';
import '../services/raw_detail.dart';
import '../services/standalone_parser.dart';

const stagingFixtureMarker = 'STAGING_SYNTHETIC_REPORTS_ONLY_V1';
Future<void> seedStagingFixture() async {
  if (!isStagingBuild) throw StateError('staging_flavor_required');
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(AppPrefsKeys.appMode, 'standalone');
  await prefs.setBool(AppPrefsKeys.standaloneDemoMode, false);
  await prefs.setString(AppPrefsKeys.standaloneUsername, 'staging-fixture');
  final db = await LocalDbService.db;
  final existing = await db.rawQuery('SELECT COUNT(*) n FROM reports');
  final marker = await db.query(
    'sync_meta',
    where: 'key=?',
    whereArgs: [stagingFixtureMarker],
  );
  if ((existing.single['n'] as num).toInt() > 0 && marker.isEmpty) {
    throw StateError('staging_fixture_marker_missing');
  }
  if (marker.isNotEmpty && marker.single['value'] == 'complete') return;
  await db.insert('sync_meta', {
    'key': stagingFixtureMarker,
    'value': 'seeding',
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  for (var i = 1; i <= 10; i++) {
    final id = '99000000${i.toString().padLeft(2, '0')}';
    final number = 'SPP-2610-${i.toString().padLeft(7, '0')}';
    final detail = <String, dynamic>{
      'C_NO': id,
      'STTEMNT_NO': number,
      'C_NOW': 10,
      'C_DATE': '2026-10-01 10:00:00',
      'C_A_TITLE': '합성 시험자료 · 신호위반',
      'C_A_CONTENTS':
          '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다\n* 차량번호 : 12가3456\n* 발생일자 : 2026-10-01\n* 발생시각 : 09:00\n합성 시험자료입니다.',
      'RN_ADRES': '서울특별시 강서구 마곡동 1',
      'answers': [
        {
          'C_MANAGER_TYPE_NM': '수용',
          'C_MANAGE_CONTENTS': '합성 시험자료: 과태료 40,000원을 부과하였습니다.',
          'C_MANAGE_ORG_NAME': '서울특별시 강서경찰서 교통과',
          'C_MANAGE_MAN': '합성 담당',
          'C_DATE': '2026-10-02',
        },
      ],
    };
    await LocalDbService.upsertReport(
      parseJsonToReport({'C_NO': id, 'STTEMNT_NO': number}, detail),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    final raw = prepareRawDetail({'resultCode': '0000', 'result': detail});
    await db.insert('report_detail_raw', {
      'ID': id,
      'raw_zlib': compressRawDetail(raw.canonical),
      'raw_sha256': raw.sha256,
      'raw_size': raw.canonical.length,
      'fetched_at': '2026-10-27T00:00:00.000Z',
      'source': 'crawl',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  await db.insert('sync_meta', {
    'key': stagingFixtureMarker,
    'value': 'complete',
  }, conflictAlgorithm: ConflictAlgorithm.replace);
}
