import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/capture/community_capture.dart'
    show mobileParserVersion;
import 'package:safetyreport/models/duplicate_group.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/models/search_filter_layout.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/duplicate_projection_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/notification_sources.dart';
import 'package:safetyreport/services/review_prompt_service.dart';

Report storageSnapshotReport(
  String id,
  String number, {
  required String status,
  required String result,
  required String responseDate,
  required String carNumber,
  String fineInfo = '',
  String location = '',
  double? latitude,
  double? longitude,
}) => Report(
  id: id,
  reportNumber: number,
  name: '(자동차·교통위반) 신호위반',
  date: '2025-12-30',
  responseDate: responseDate,
  agency: '서울특별시 강서경찰서 교통과',
  manager: '김담당',
  status: status,
  result: result,
  fineInfo: fineInfo,
  penaltyPoints: '',
  carNumber: carNumber,
  law: '도로교통법 제5조',
  location: location,
  latitude: latitude,
  longitude: longitude,
  occurrenceDate: '2026-09-01',
  occurrenceTime: '08:00',
  reportContent: '신고합니다',
  processContent: '처리 내용',
);

Future<Map<String, dynamic>> buildStorageSnapshot() async {
  SharedPreferences.setMockInitialValues({});
  SearchFilterLayoutStore.resetCache();
  await LocalDbService.closeDb();
  await deleteDatabase(await LocalDbService.getDbPath());
  final db = await LocalDbService.db;

  await SearchFilterLayoutStore.save(SearchFilterLayout.defaults());
  await const NotificationSources(
    official: true,
    message: NotificationSource.sms,
  ).save();
  await ReviewPromptService.recordAppOpen(now: DateTime.utc(2026, 1, 1, 9));

  const first = 'storage-snapshot-a';
  const second = 'storage-snapshot-b';
  const third = 'storage-snapshot-c';

  await LocalDbService.upsertReport(
    storageSnapshotReport(
      first,
      'SS-0001',
      status: '수용',
      result: '답변완료',
      responseDate: '2026-01-03',
      carNumber: '12가3456',
      fineInfo: '과태료 40,000원',
      location: '서울특별시 강서구 마곡동 1',
      latitude: 37.5,
      longitude: 127.0,
    ),
    'traffic',
    '자동차·교통위반-신호위반',
    rawContent: '동일한 신고 본문',
  );
  await LocalDbService.upsertReport(
    storageSnapshotReport(
      second,
      'SS-0002',
      status: '일부수용',
      result: '답변완료',
      responseDate: '2026-01-01',
      carNumber: '12가3456',
      fineInfo: '범칙금 20,000원',
      location: '서울특별시 강서구 마곡동 1',
      latitude: 37.5,
      longitude: 127.0,
    ),
    'traffic',
    '자동차·교통위반-신호위반',
    rawContent: '동일한 신고 본문',
  );
  await LocalDbService.upsertReport(
    storageSnapshotReport(
      third,
      'SS-0003',
      status: '진행',
      result: '진행',
      responseDate: '',
      carNumber: '78나9012',
    ),
    'traffic',
    '자동차·교통위반-신호위반',
  );

  await LocalDbService.upsertReport(
    storageSnapshotReport(
      first,
      'SS-0001',
      status: '수용',
      result: '답변완료',
      responseDate: '2026-01-03',
      carNumber: '12가3456',
      fineInfo: '과태료 40,000원',
      location: '서울특별시 강서구 마곡동 1',
      latitude: 37.5,
      longitude: 127.0,
    ).copyWith(processContent: '처리 내용 수정'),
    'traffic',
    '자동차·교통위반-신호위반',
  );

  await DuplicateProjectionService.refreshDuplicateGroups(db);
  final groups = await DuplicateProjectionService.getDuplicateGroups(db);
  if (groups.isEmpty) {
    throw StateError('duplicate group missing');
  }
  final group = groups.first;
  await DuplicateProjectionService.updateDuplicateGroup(
    db,
    group.groupId,
    duplicateStatus: DuplicateStatuses.confirmedDuplicate,
    representativeMode: RepresentativeModes.manual,
    representativeId: first,
    note: '스냅샷 확인용',
  );

  await LocalDbService.updateEditableRecord(first, {'처리기관': '사용자 수정 기관'});
  await LocalDbService.setMeta('watchlist', 'SS-0001');
  await DbOptimize.writeMeta({
    'target': mobileParserVersion,
    'cursor': '',
    'done': true,
    'total': 3,
    'stats': {'reused': 1},
    'attempts': <String, int>{},
    'holds': <String>[],
    'round': 1,
  });

  final prefs = await SharedPreferences.getInstance();
  return {
    'prefs': dumpStoragePreferences(prefs),
    'schema': await dumpStorageSchema(db),
  };
}

Map<String, dynamic> dumpStoragePreferences(SharedPreferences prefs) {
  final keys = prefs.getKeys().toList()..sort();
  final dump = <String, dynamic>{};
  for (final key in keys) {
    final value = prefs.get(key);
    dump[key] = {'type': value.runtimeType.toString(), 'value': value};
  }
  return dump;
}

Future<List<Map<String, dynamic>>> dumpStorageSchema(Database db) async {
  final rows = await db.rawQuery(
    "SELECT type, name, sql FROM sqlite_master "
    "WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
  );
  return [
    for (final row in rows)
      {
        'type': row['type']?.toString(),
        'name': row['name']?.toString(),
        'sql': row['sql']?.toString(),
      },
  ];
}
