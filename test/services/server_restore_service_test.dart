import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash;
import 'package:safetyreport/services/control_bootstrap_inspection.dart'
    show hasCommunityStoreSharedHistory;
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/restore_token_holder.dart';
import 'package:safetyreport/services/safepeople_adapter.dart';
import 'package:safetyreport/services/server_restore_client.dart';
import 'package:safetyreport/services/server_restore_service.dart';

import '../community/v3/normal_source_fixture.dart';

const _dataset =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

Map<String, dynamic>? _contractBaseCache;

Map<String, dynamic> _contractBase() => _contractBaseCache ??= () {
  final contract =
      jsonDecode(File('contracts/safepeople-read-vectors.json').readAsStringSync())
          as Map;
  return jsonDecode(jsonEncode(contract['base'])) as Map<String, dynamic>;
}();

Map<String, dynamic> _envelope(String id, {int cNow = 20}) {
  final base = jsonDecode(jsonEncode(_contractBase())) as Map<String, dynamic>;
  base['report_id'] = id;
  (base['detail'] as Map)['singoList']['cNo'] = id;
  (base['vehicle'] as Map)['C_NO'] = id;
  (base['detail'] as Map)['singoList']['cNow'] = '$cNow';
  (base['vehicle'] as Map)['C_NOW'] = '$cNow';
  return normalizeNativeDetail(
    reportId: id,
    detail: base['detail'] as Map<String, dynamic>,
    vehicle: base['vehicle'] as Map<String, dynamic>,
    supplement: base['supplement'] as Map<String, dynamic>?,
    previous: base['previous'] as Map<String, dynamic>?,
  );
}

Map<String, Object?> _item(
  String id, {
  int cNow = 20,
  Map<String, Object?>? supplement,
  String? shaOverride,
}) {
  final body = jsonEncode(_envelope(id, cNow: cNow));
  final bytes = utf8.encode(body);
  final supp = supplement ??
      <String, Object?>{
        'rating': 4,
        'rating_cause': '처리 완료',
        'survey_state': '참여 완료',
        'photo_first_at': '2026-03-01T01:10:00Z',
        'photo_last_at': '2026-03-01T01:12:00Z',
        'photo_count': 2,
        'list': <String, Object?>{
          'title': '신고 $id',
          'report_date': '2026-03-01',
          'status': '답변완료',
          'entry_value': '교통위반신고',
          'ssnpc_cd': 'TV',
          'ssnpc_type': '01',
        },
      };
  return {
    'source_report_id': id,
    'report_number': 'SPP-$id',
    'captured_at': '2026-03-01T01:00:00.000Z',
    'raw': {
      'body': body,
      'sha256': shaOverride ?? sha256.convert(bytes).toString(),
      'size': bytes.length,
      'fetched_at': '2026-03-01T01:00:05.000Z',
      'source': 'safetyreport',
    },
    'supplement': supp,
    'supplement_sha256': v3Hash(supp),
  };
}

http.Response _pageResponse(
  List<Map<String, Object?>> items, {
  String? next,
  int? total,
}) => http.Response(
  jsonEncode({
    'protocol': 1,
    'total': total ?? items.length,
    'items': items,
    'next_cursor': next,
    'restore_token': 'restore-token-next',
    'restore_token_expires_at': '2026-12-07T03:15:00.000Z',
    'server_time': '2026-12-07T03:00:00.000Z',
  }),
  200,
  headers: {'content-type': 'application/json'},
);

Future<Map<String, String>> _communityMeta(String path) async {
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
  );
  try {
    final rows = await db.query('meta');
    return {
      for (final row in rows) row['key']! as String: row['value']! as String,
    };
  } finally {
    await db.close();
  }
}

Future<Map<String, int>> _communityNonMetaCounts(String path) async {
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
  );
  try {
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
    );
    final counts = <String, int>{};
    for (final row in tables) {
      final name = row['name']! as String;
      if (name == 'meta' || name == 'android_metadata') continue;
      final count = await db.rawQuery('SELECT COUNT(*) AS n FROM "$name"');
      counts[name] = count.single['n']! as int;
    }
    return counts;
  } finally {
    await db.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late String communityPath;

  ServerRestoreService service(
    MockClientHandler handler, {
    String Function()? now,
    Future<void> Function(Duration)? wait,
    int maxRetryAfterAttempts = 3,
  }) => ServerRestoreService(
    client: ServerRestoreClient(
      origin: Uri.parse('https://example.test'),
      client: MockClient(handler),
    ),
    communityDbPath: () async => communityPath,
    now: now ?? () => '2026-12-07T00:00:00.000Z',
    wait: wait,
    maxRetryAfterAttempts: maxRetryAfterAttempts,
  );

  RestoreTokenHolder token() => RestoreTokenHolder()..put('id-token-1');

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_server_restore_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    communityPath = p.join(dir.path, 'community.db');
    await LocalDbService.db;
  });

  tearDown(() async {
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(communityPath);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('fresh restore fills every column and never creates community.db', () async {
    final requests = <Map<String, dynamic>>[];
    final svc = service((request) async {
      requests.add(jsonDecode(request.body) as Map<String, dynamic>);
      return _pageResponse([
        _item('R-1'),
        _item('R-2', cNow: 30),
      ]);
    });
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 2);
    expect(File(communityPath).existsSync(), isFalse);
    final db = await LocalDbService.db;
    final rows = await db.query('reports', orderBy: 'ID');
    expect(rows, hasLength(2));
    final first = rows.first;
    expect(first['ID'], 'R-1');
    expect(first['별점'], 4);
    expect(first['별점사유'], '처리 완료');
    expect(first['만족도조사여부'], '참여 완료');
    expect(first['사진_첫촬영'], '2026-03-01T01:10:00Z');
    expect(first['사진_끝촬영'], '2026-03-01T01:12:00Z');
    expect(first['사진_촬영수'], 2);
    expect(first['행정구역'], '');
    expect(first['신고명'], '신고 R-1');
    final rawDetail = await db.query('report_detail_raw', where: 'ID=?', whereArgs: ['R-1']);
    expect(rawDetail, hasLength(1));
    final expectedRaw = _item('R-1')['raw']! as Map<String, Object?>;
    expect(rawDetail.single['raw_sha256'], expectedRaw['sha256']! as String);
    expect(rawDetail.single['raw_size'], expectedRaw['size']! as int);
    final raw = await db.query('report_raw', where: 'ID=?', whereArgs: ['R-1']);
    expect(raw, hasLength(1));
    expect(raw.single['raw_content'], contains('합성 첫 줄'));
    final summary = await db.query('sync_meta', where: 'key=?', whereArgs: [ServerRestoreService.summaryMetaKey]);
    expect(summary, hasLength(1));
    expect((jsonDecode(summary.single['value']! as String) as Map)['status'], 'done');
    expect(requests, hasLength(1));
    expect(requests.single['cursor'], isNull);
  });

  test('fresh restore keeps an existing neutral community.db byte-for-byte',
      () async {
    await CommunityStore.open(
      path: communityPath,
      scopeRoot: p.join(dir.path, 'creation-scope'),
    );
    await CommunityStore.closeForTest(communityPath);
    expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
    final beforeHash =
        sha256.convert(File(communityPath).readAsBytesSync()).toString();
    final beforeMeta = await _communityMeta(communityPath);
    final beforeCounts = await _communityNonMetaCounts(communityPath);
    expect(beforeMeta['dataset_history'], '[]');
    expect(beforeMeta['next_revision'], '1');
    expect(beforeMeta.containsKey('local_dataset_id'), isTrue);
    expect(beforeMeta.containsKey('creation_receipt'), isTrue);
    expect(beforeMeta.containsKey('db_incarnation'), isTrue);
    expect(beforeCounts.values.every((n) => n == 0), isTrue);

    final svc = service(
      (_) async => _pageResponse([_item('R-1'), _item('R-2')]),
    );
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 2);
    final personal = await LocalDbService.db;
    expect(await personal.query('reports'), hasLength(2));
    // 복원 경로는 중립 community.db 를 읽기 전용으로만 보고 그대로 둔다.
    expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
    expect(
      sha256.convert(File(communityPath).readAsBytesSync()).toString(),
      beforeHash,
    );
    expect(await _communityMeta(communityPath), beforeMeta);
    expect(await _communityNonMetaCounts(communityPath), beforeCounts);
  });

  test('fresh restore with no community.db keeps it absent', () async {
    expect(File(communityPath).existsSync(), isFalse);
    final svc = service((_) async => _pageResponse([_item('R-1')]));
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 1);
    expect(File(communityPath).existsSync(), isFalse);
    expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
  });

  test('fresh restore succeeds while the neutral store stays open (WAL)',
      () async {
    // 실기기: CommunityAssembly.startForeground() 가 CommunityStore 를 WAL 로
    // 열어 둔 상태에서 복원이 돈다. 닫힌 파일만 보는 시험으로는 이 공존을 못 본다.
    await CommunityStore.open(
      path: communityPath,
      scopeRoot: p.join(dir.path, 'creation-scope'),
    );
    expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
    final beforeMeta = await _communityMeta(communityPath);
    final beforeCounts = await _communityNonMetaCounts(communityPath);
    expect(beforeMeta['next_revision'], '1');
    expect(beforeMeta['dataset_history'], '[]');
    expect(beforeCounts.values.every((n) => n == 0), isTrue);

    final svc = service((_) async => _pageResponse([_item('R-1')]));
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 1);
    expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
    expect(await _communityMeta(communityPath), beforeMeta);
    expect(await _communityNonMetaCounts(communityPath), beforeCounts);
    await CommunityStore.closeForTest(communityPath);
  });

  test('fill missing adds only reports the phone lacks and keeps local state', () async {
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'R-1',
      '신고번호': 'SPP-R-1',
      '신고명': '휴대폰에 있던 신고',
      '상태': '답변완료',
      '종결여부': 'Y',
      '감시목록': 'Y',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 1,
    });
    await db.insert('report_override', {
      'ID': 'R-1',
      'column_name': '처리내용',
      'value': '직접 고친 값',
      'updated_at': 1,
    });
    await db.insert('duplicate_decision', {
      'group_id': 'g',
      'status': 'not_duplicate',
      'representative_mode': 'manual',
      'representative_id': null,
      'apply_globally': 0,
      'note': '메모',
      'updated_at': 1,
    });
    final svc = service(
      (_) async => _pageResponse([_item('R-1'), _item('R-2')]),
    );
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fillMissing,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 1);
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-1', 'R-2']);
    final kept = rows.first;
    expect(kept['신고명'], '휴대폰에 있던 신고');
    expect(kept['감시목록'], 'Y');
    // 추가된 신고는 원문 표(report_raw)와 상세 원본도 함께 와야 한다(P0-3).
    final added = rows.last;
    expect(added['ID'], 'R-2');
    final addedRaw = await (await LocalDbService.db).query(
      'report_raw',
      where: 'ID=?',
      whereArgs: ['R-2'],
    );
    expect(addedRaw, hasLength(1));
    expect(addedRaw.single['raw_content'], contains('합성 첫 줄'));
    final addedDetail = await (await LocalDbService.db).query(
      'report_detail_raw',
      where: 'ID=?',
      whereArgs: ['R-2'],
    );
    expect(addedDetail, hasLength(1));
    expect(await (await LocalDbService.db).query('report_override'), hasLength(1));
    expect(await (await LocalDbService.db).query('duplicate_decision'), hasLength(1));
    expect(File(communityPath).existsSync(), isFalse);
    final summary = await (await LocalDbService.db).query(
      'sync_meta',
      where: 'key=?',
      whereArgs: [ServerRestoreService.summaryMetaKey],
    );
    final decoded = jsonDecode(summary.single['value']! as String) as Map;
    expect(decoded['mode'], 'fill_missing');
    expect(decoded['reports_added'], 1);
    // 커서·스테이징은 남기지 않는다.
    expect(Directory(dir.path).listSync().whereType<File>().where((f) => f.path.contains('.restore-stage.')), isEmpty);
  });

  test('overwrite preview counts the five losses and leaves a revert backup', () async {
    final db = await LocalDbService.db;
    for (final id in ['R-1', 'LOCAL-ONLY']) {
      await db.insert('reports', {
        'ID': id,
        '신고번호': 'SPP-$id',
        '신고명': '로컬 $id',
        '상태': '답변완료',
        '종결여부': 'Y',
        '감시목록': id == 'R-1' ? 'Y' : 'N',
        'category': 'traffic',
        'raw_content': '',
        'synced_at': 1,
      });
    }
    await db.insert('report_override', {
      'ID': 'R-1',
      'column_name': '처리내용',
      'value': 'x',
      'updated_at': 1,
    });
    await db.insert('duplicate_decision', {
      'group_id': 'g',
      'status': 'not_duplicate',
      'representative_mode': 'manual',
      'representative_id': null,
      'apply_globally': 0,
      'note': null,
      'updated_at': 1,
    });
    final svc = service(
      (_) async => _pageResponse([_item('R-1'), _item('R-2')]),
    );
    final preview = await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(preview.watchlistCount, 1);
    expect(preview.overrideCount, 1);
    expect(preview.duplicateDecisionCount, 1);
    expect(preview.localOnlyReportCount, 1);
    expect(preview.unsentReportCount, 0);
    expect(preview.serverReportCount, 2);
    await svc.commitOverwrite();
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-1', 'R-2']);
    final backups = dir
        .listSync()
        .whereType<File>()
        .where((f) => p.basename(f.path).startsWith('standalone_reports.db.before_import.'))
        .toList();
    expect(backups, hasLength(1));
    expect(await LocalDbService.latestImportBackup(), backups.single.path);
    expect(File(communityPath).existsSync(), isFalse);
  });

  test('overwrite preview reports exact serverReportCount for N reports and 0 reports', () async {
    final db = await LocalDbService.db;
    for (final id in ['LOCAL-1', 'LOCAL-2']) {
      await db.insert('reports', {
        'ID': id,
        '신고번호': 'SPP-$id',
        '신고명': '로컬 $id',
        '상태': '답변완료',
        '종결여부': 'Y',
        '감시목록': 'N',
        'category': 'traffic',
        'raw_content': '',
        'synced_at': 1,
      });
    }

    final multiSvc = service(
      (_) async => _pageResponse([_item('R-1'), _item('R-2'), _item('R-3')]),
    );
    final multiPreview = await multiSvc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(multiPreview.serverReportCount, 3);
    expect(multiPreview.localOnlyReportCount, 2);
    await multiSvc.discardStaging();

    final emptySvc = service((_) async => _pageResponse(const [], total: 0));
    final emptyPreview = await emptySvc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(emptyPreview.serverReportCount, 0);
    expect(emptyPreview.localOnlyReportCount, 2);
    await emptySvc.discardStaging();
  });

  test('overwrite with an existing shared store adds no upload queue rows', () async {
    // 새 공유 파일은 테스트 root 가 필요하다. 만든 뒤 닫으면 복원의 기본 open 은
    // 이미 있는 파일을 다시 열 뿐이라 rootUnavailable 이 나지 않는다.
    final scopeRoot = '${dir.path}/creation-scope';
    final store = await CommunityStore.open(
      path: communityPath,
      scopeRoot: scopeRoot,
    );
    addTearDown(() => CommunityStore.closeForTest(communityPath));
    // v3 표는 첫 사용 때 만들어지므로, 행 추가 0 단언을 위해 미리 만든다.
    await store.db.execute(
      'CREATE TABLE IF NOT EXISTS v3_source_queue('
      'position INTEGER PRIMARY KEY AUTOINCREMENT, scope TEXT NOT NULL, '
      'item_id TEXT NOT NULL UNIQUE, source_id TEXT NOT NULL, identity TEXT NOT NULL, '
      "source_state TEXT NOT NULL, input_json TEXT, supersedes_id TEXT, "
      "delivery TEXT NOT NULL DEFAULT 'pending', retry_count INTEGER NOT NULL DEFAULT 0, "
      'next_retry_ms INTEGER)',
    );
    await store.db.execute(
      'CREATE TABLE IF NOT EXISTS v3_client_state(key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    // 이 휴대폰이 전에 공유를 쓴 적 있는 상태를 만든다(회전 기록 = 공유 이력).
    // 공유 이력이 없는 중립 파일은 개인 전용 경로로 본다.
    await store.rotateDataset('manual');
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'R-1',
      '신고번호': 'SPP-R-1',
      '신고명': '로컬',
      '상태': '답변완료',
      '종결여부': 'Y',
      '감시목록': 'N',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 1,
    });
    final before = await store.localDatasetId();
    await CommunityStore.closeForTest(communityPath);
    final svc = service((_) async => _pageResponse([_item('R-2')]));
    await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    await svc.commitOverwrite();
    final rotated = await CommunityStore.open(
      path: communityPath,
      scopeRoot: scopeRoot,
    );
    expect(await rotated.localDatasetId(), isNot(before));
    for (final table in [
      'source_journal',
      'outbox',
      'v3_source_queue',
      'v3_client_state',
    ]) {
      final count = await rotated.db.rawQuery('SELECT COUNT(*) AS n FROM $table');
      expect((count.single['n'] as int?) ?? 0, 0, reason: table);
    }
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-2']);
    expect(File(communityPath).existsSync(), isTrue);
  });

  test('overwrite on an unshared phone keeps its neutral community.db untouched',
      () async {
    // 로그인 전 `main()` 이 만든 중립(빈) community.db 만 있는 휴대폰.
    await CommunityStore.open(
      path: communityPath,
      scopeRoot: p.join(dir.path, 'creation-scope'),
    );
    await CommunityStore.closeForTest(communityPath);
    expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
    final beforeHash =
        sha256.convert(File(communityPath).readAsBytesSync()).toString();
    final beforeMeta = await _communityMeta(communityPath);
    final beforeCounts = await _communityNonMetaCounts(communityPath);
    expect(jsonDecode(beforeMeta['dataset_history']!) as List, isEmpty);
    expect(beforeCounts['context'] ?? 0, 0);

    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'LOCAL-1',
      '신고번호': 'SPP-LOCAL-1',
      '신고명': '휴대폰에 있던 신고',
      '상태': '답변완료',
      '종결여부': 'Y',
      '감시목록': 'N',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 1,
    });

    final svc = service((_) async => _pageResponse([_item('R-1')]));
    await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    await svc.commitOverwrite();

    // 개인 DB 는 서버 백업으로 바뀌고, 직전 DB 사본이 되돌리기 칸에 남는다.
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-1']);
    final backups = dir
        .listSync()
        .whereType<File>()
        .where(
          (f) => p.basename(f.path).startsWith('standalone_reports.db.before_import.'),
        )
        .toList();
    expect(backups, hasLength(1));
    expect(await LocalDbService.latestImportBackup(), backups.single.path);
    final undo = await LocalDbService.openPersonalDatabaseAt(
      backups.single.path,
      readOnly: true,
    );
    try {
      expect(
        (await undo.query('reports')).map((r) => r['ID']),
        ['LOCAL-1'],
      );
    } finally {
      await undo.close();
    }

    // 공유 이력이 없는 중립 community.db 는 열지도 회전하지도 않는다.
    expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
    expect(
      sha256.convert(File(communityPath).readAsBytesSync()).toString(),
      beforeHash,
    );
    expect(await _communityMeta(communityPath), beforeMeta);
    expect(await _communityNonMetaCounts(communityPath), beforeCounts);
    final afterMeta = await _communityMeta(communityPath);
    expect(afterMeta['local_dataset_id'], beforeMeta['local_dataset_id']);
    expect(
      (jsonDecode(afterMeta['dataset_history']!) as List)
          .where((e) => (e as Map)['reason'] == 'server_restore'),
      isEmpty,
    );
  });

  test('overwrite on a phone with shared history rotates the shared dataset',
      () async {
    // 공유 이력이 있는 community.db(회전 기록)는 공유 경로로 열어 회전을 남긴다.
    final scopeRoot = '${dir.path}/creation-scope';
    final store = await CommunityStore.open(
      path: communityPath,
      scopeRoot: scopeRoot,
    );
    await store.rotateDataset('manual', newDatasetId: 'c' * 32);
    await CommunityStore.closeForTest(communityPath);
    expect(await hasCommunityStoreSharedHistory(communityPath), isTrue);
    final before = (await _communityMeta(communityPath))['local_dataset_id'];

    final svc = service((_) async => _pageResponse([_item('R-1')]));
    await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    await svc.commitOverwrite();

    final after = await _communityMeta(communityPath);
    expect(after['local_dataset_id'], isNot(before));
    final history = (jsonDecode(after['dataset_history']!) as List).cast<Map>();
    expect(history.map((e) => e['reason']), contains('server_restore'));
  });

  test('a tampered body stops before the live personal DB changes', () async {
    final svc = service(
      (_) async => _pageResponse([_item('R-1', shaOverride: '0' * 64)]),
    );
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.corruptPayload,
        ),
      ),
    );
    expect(await (await LocalDbService.db).query('reports'), isEmpty);
    expect(File(communityPath).existsSync(), isFalse);
  });

  Map<String, Object?> itemWithBody(String id, String body) {
    final item = _item(id);
    final bytes = utf8.encode(body);
    (item['raw']! as Map)
      ..['body'] = body
      ..['sha256'] = sha256.convert(bytes).toString()
      ..['size'] = bytes.length;
    return item;
  }

  // F6: 계약(raw-detail-vectors.json case 3)과 같은 범위다. result 바로 아래
  // 신고자 5키만 거절하고, 최상위 C_NAME 과 result 안 깊은 곳의 C_EMAIL 은 정상이다.
  test('a reporter key at the top level is kept, not rejected', () async {
    final envelope = _envelope('R-1');
    envelope['C_NAME'] = '최상위 이름(보존)';
    final svc = service(
      (_) async => _pageResponse([itemWithBody('R-1', jsonEncode(envelope))]),
    );
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 1);
    expect(await (await LocalDbService.db).query('reports'), hasLength(1));
  });

  test('the contract case 3 body with nested reporter keys restores', () async {
    final contract =
        jsonDecode(File('contracts/raw-detail-vectors.json').readAsStringSync())
            as Map;
    final cases = (contract['cases'] as List).cast<Map>();
    final vector = cases.firstWhere(
      (c) => c['name'] == 'reporter_keys_only_in_result',
    );
    // 저장된 계약 형식(canonical): 최상위 C_NAME 과 result/nested/C_EMAIL 은 남고
    // result 직속 C_NAME 은 이미 제거돼 있다.
    final body = vector['canonical'] as String;
    final decoded = jsonDecode(body) as Map;
    expect(decoded.containsKey('C_NAME'), isTrue);
    final result = decoded['result'] as Map;
    expect((result['nested'] as Map).containsKey('C_EMAIL'), isTrue);
    expect(result.containsKey('C_NAME'), isFalse);

    final svc = service(
      (_) async => _pageResponse([itemWithBody('R-1', body)]),
    );
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 1);
    expect((await (await LocalDbService.db).query('reports')).single['ID'], 'R-1');
  });

  test('a reporter key directly under result is rejected', () async {
    final envelope = _envelope('R-1');
    (envelope['result'] as Map)['C_NAME'] = '신고자';
    final svc = service(
      (_) async => _pageResponse([itemWithBody('R-1', jsonEncode(envelope))]),
    );
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.corruptPayload,
        ),
      ),
    );
    expect(await (await LocalDbService.db).query('reports'), isEmpty);
  });

  test('a mid-page 503 leaves the live DB untouched and resumes at the saved cursor', () async {
    var calls = 0;
    final cursors = <Object?>[];
    final svc = service((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      cursors.add(body['cursor']);
      calls++;
      if (calls == 1) {
        return _pageResponse([_item('R-1')], next: 'cursor-1');
      }
      if (calls == 2) {
        return http.Response(jsonEncode({'error': 'service_unavailable'}), 503);
      }
      return _pageResponse([_item('R-2')]);
    });
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.serviceUnavailable,
        ),
      ),
    );
    expect(await (await LocalDbService.db).query('reports'), isEmpty);
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 2);
    expect(cursors, [null, 'cursor-1', 'cursor-1']);
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-1', 'R-2']);
  });

  test('a write during staging refuses the commit and preserves the live DB', () async {
    var injected = false;
    final svc = service((_) async {
      if (!injected) {
        injected = true;
        await (await LocalDbService.db).insert('reports', {
          'ID': 'CONCURRENT',
          '신고번호': 'SPP-C',
          '신고명': '동시 쓰기',
          '상태': '처리중',
          '종결여부': 'N',
          '감시목록': 'N',
          'category': 'traffic',
          'raw_content': '',
          'synced_at': 1,
        });
      }
      return _pageResponse([_item('R-1')]);
    });
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.concurrentWrite,
        ),
      ),
    );
    final rows = await (await LocalDbService.db).query('reports');
    expect(rows.map((r) => r['ID']), ['CONCURRENT']);
    expect(File(communityPath).existsSync(), isFalse);
  });

  test('fill missing refuses a concurrent write during staging', () async {
    var injected = false;
    final svc = service((_) async {
      if (!injected) {
        injected = true;
        await (await LocalDbService.db).insert('reports', {
          'ID': 'CONCURRENT',
          '신고번호': 'SPP-C',
          '신고명': '동시 쓰기',
          '상태': '처리중',
          '종결여부': 'N',
          '감시목록': 'N',
          'category': 'traffic',
          'raw_content': '',
          'synced_at': 1,
        });
      }
      return _pageResponse([_item('R-1')]);
    });
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fillMissing,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.concurrentWrite,
        ),
      ),
    );
    final rows = await (await LocalDbService.db).query('reports');
    expect(rows.map((r) => r['ID']), ['CONCURRENT']);
  });

  test('overwrite counts zero without an active sharing context and discards staging on cancel', () async {
    // 활성 공유 범위(context·meta)가 없는 공유 DB 모양. 보낼 신고를 셀 근거가 없으므로
    // 0 이다(옛 구현은 ack_status IS NULL 만 보고 부풀렸다).
    final community = await databaseFactory.openDatabase(
      communityPath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, version) async {
          await db.execute(
            'CREATE TABLE v3_source_queue(source_id TEXT NOT NULL, delivery TEXT NOT NULL)',
          );
        },
      ),
    );
    await community.insert('v3_source_queue', {
      'source_id': 'PENDING-1',
      'delivery': 'pending',
    });
    await community.insert('v3_source_queue', {
      'source_id': 'PENDING-2',
      'delivery': 'pending',
    });
    await community.insert('v3_source_queue', {
      'source_id': 'DONE-1',
      'delivery': 'done',
    });
    await community.close();
    final svc = ServerRestoreService(
      client: ServerRestoreClient(
        origin: Uri.parse('https://example.test'),
        client: MockClient((_) async => _pageResponse([_item('R-1')])),
      ),
      communityDbPath: () async => communityPath,
      // 비공유 상태에서는 주인·이름공간을 읽지 못해도 0 이 맞다(R2-2).
      sharingOwnerId: () async => null,
      sharingNamespace: () => 'unconfigured',
      now: () => '2026-12-07T00:00:00.000Z',
    );
    final preview = await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(preview.unsentReportCount, 0);
    expect(Directory(dir.path).listSync().whereType<File>().where((f) => f.path.endsWith('.restore-stage.db')), hasLength(1));
    await svc.discardStaging();
    expect(
      Directory(dir.path).listSync().whereType<File>().where((f) => f.path.endsWith('.restore-stage.db')),
      isEmpty,
    );
    expect(await (await LocalDbService.db).query('reports'), isEmpty);
  });

  // F5: 「아직 서버에 보내지 않은 신고」는 업로드 패널과 같은 v3 기준이다.
  // v3로 전송을 마친 신고(delivered·completed)는 0, 아직 대기 중인 신고만 센다.
  test('unsent count follows the v3 panel scope and never counts delivered rows', () async {
    final f = NormalSourceFixture();
    await f.open();
    try {
      await f.seed(5);
      for (var index = 1; index <= 5; index++) {
        await f.observe(index, 'body-$index');
      }
      final drain = await f.collect();
      expect(drain.inputs, hasLength(5));
      await f.send(drain);
      // 옛 개정·다른 데이터셋·unconfigured 행이 섞여도 세지 않는다.
      await f.store.db.insert('source_journal', {
        'event_id': 'noise-unconfigured',
        'project_namespace': 'unconfigured',
        'local_dataset_id': f.scope.localDatasetId,
        'dataset_key': f.context['dataset_key'],
        'source_report_id': 'NOISE-1',
        'source_revision': 999,
        'event_type': 'raw_backfill',
        'captured_at': f.now.toIso8601String(),
        'capture_trigger': 'raw_backfill',
        'schema_version': 1,
        'parser_version': 1,
        'payload_json': '{}',
        'payload_sha256': 'a' * 64,
        'eligible': 0,
        'contributor_fingerprint': f.context['contributor_fingerprint'],
        'consent_grant_id': f.context['consent_grant_id'],
        'personal_save_state': 'saved',
      });
      await f.store.db.insert('source_journal', {
        'event_id': 'noise-other-dataset',
        'project_namespace': f.scope.projectNamespace,
        'local_dataset_id': f.scope.localDatasetId,
        'dataset_key': 'b' * 64,
        'source_report_id': 'NOISE-2',
        'source_revision': 1000,
        'event_type': 'completed_observation',
        'captured_at': f.now.toIso8601String(),
        'capture_trigger': 'realtime',
        'schema_version': 1,
        'parser_version': 1,
        'payload_json': '{}',
        'payload_sha256': 'b' * 64,
        'eligible': 1,
        'contributor_fingerprint': f.context['contributor_fingerprint'],
        'consent_grant_id': f.context['consent_grant_id'],
        'personal_save_state': 'saved',
      });

      final svc = ServerRestoreService(
        client: ServerRestoreClient(
          origin: Uri.parse('https://example.test'),
          client: MockClient((_) async => _pageResponse([_item('R-1')])),
        ),
        communityDbPath: () async => '${f.dir.path}/community.db',
        sharingOwnerId: () async => f.scope.ownerId,
        sharingNamespace: () => f.scope.projectNamespace,
        now: () => '2026-12-07T00:00:00.000Z',
      );
      final preview = await svc.prepareOverwrite(
        datasetKey: _dataset,
        idToken: token(),
        memberId: NormalSourceFixture.owner,
      );
      expect(preview.unsentReportCount, 0);
    } finally {
      await f.close();
    }
  });

  test('unsent count reports only the reports still waiting in the v3 queue', () async {
    final f = NormalSourceFixture();
    await f.open();
    try {
      await f.seed(5);
      for (var index = 1; index <= 3; index++) {
        await f.observe(index, 'sent-$index');
      }
      final first = await f.collect();
      expect(first.inputs, hasLength(3));
      await f.send(first);
      for (var index = 4; index <= 5; index++) {
        await f.observe(index, 'waiting-$index');
      }
      final waiting = await f.collect();
      expect(waiting.inputs, hasLength(2));

      final svc = ServerRestoreService(
        client: ServerRestoreClient(
          origin: Uri.parse('https://example.test'),
          client: MockClient((_) async => _pageResponse([_item('R-1')])),
        ),
        communityDbPath: () async => '${f.dir.path}/community.db',
        sharingOwnerId: () async => f.scope.ownerId,
        sharingNamespace: () => f.scope.projectNamespace,
        now: () => '2026-12-07T00:00:00.000Z',
      );
      final preview = await svc.prepareOverwrite(
        datasetKey: _dataset,
        idToken: token(),
        memberId: NormalSourceFixture.owner,
      );
      expect(preview.unsentReportCount, 2);
    } finally {
      await f.close();
    }
  });

  // R2-2: 활성 공유 범위인데 세션 주인을 읽지 못하면 0건으로 보이지 않고
  // 덮어쓰기를 멈춘다. 실제로 사라질 미전송 신고 2건이 0건으로 안내되면 안 된다.
  test('an active sharing scope without a readable owner fails closed (R2-2)',
      () async {
    final f = NormalSourceFixture();
    await f.open();
    try {
      await f.seed(5);
      for (var index = 1; index <= 3; index++) {
        await f.observe(index, 'sent-$index');
      }
      final first = await f.collect();
      await f.send(first);
      for (var index = 4; index <= 5; index++) {
        await f.observe(index, 'waiting-$index');
      }
      await f.collect();

      final svc = ServerRestoreService(
        client: ServerRestoreClient(
          origin: Uri.parse('https://example.test'),
          client: MockClient((_) async => _pageResponse([_item('R-1')])),
        ),
        communityDbPath: () async => '${f.dir.path}/community.db',
        sharingOwnerId: () async => null,
        sharingNamespace: () => f.scope.projectNamespace,
        now: () => '2026-12-07T00:00:00.000Z',
      );
      await expectLater(
        svc.prepareOverwrite(
          datasetKey: _dataset,
          idToken: token(),
          memberId: NormalSourceFixture.owner,
        ),
        throwsA(
          isA<ServerRestoreFailure>().having(
            (e) => e.kind,
            'kind',
            ServerRestoreErrorKind.unsentCountUnavailable,
          ),
        ),
      );
      // R2-2: 미리보기가 실패하면 다 받아 둔 스테이징 원문 사본을 남기지 않는다.
      expect(await File(await svc.stagingPath()).exists(), isFalse);
    } finally {
      await f.close();
    }
  });

  test('overwrite refuses a write between preview and commit', () async {
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'R-1',
      '신고번호': 'SPP-R-1',
      '신고명': '로컬',
      '상태': '답변완료',
      '종결여부': 'Y',
      '감시목록': 'N',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 1,
    });
    final svc = service((_) async => _pageResponse([_item('R-2')]));
    await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    await (await LocalDbService.db).insert('reports', {
      'ID': 'AFTER-PREVIEW',
      '신고번호': 'SPP-A',
      '신고명': '미리보기 뒤',
      '상태': '처리중',
      '종결여부': 'N',
      '감시목록': 'N',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 1,
    });
    await expectLater(
      svc.commitOverwrite(),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.concurrentWrite,
        ),
      ),
    );
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['AFTER-PREVIEW', 'R-1']);
  });

  test('purge_in_progress never writes the done summary or changes the live DB', () async {
    final svc = service(
      (_) async => http.Response(
        jsonEncode({'error': 'purge_in_progress'}),
        503,
      ),
    );
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.purgeInProgress,
        ),
      ),
    );
    expect(await (await LocalDbService.db).query('reports'), isEmpty);
    final summary = await (await LocalDbService.db).query(
      'sync_meta',
      where: 'key=?',
      whereArgs: [ServerRestoreService.summaryMetaKey],
    );
    expect(summary, isEmpty);
  });

  test('a 401 mid-page re-authenticates and resumes from the same cursor', () async {
    var calls = 0;
    var reauths = 0;
    final cursors = <Object?>[];
    final svc = service((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      cursors.add(body['cursor']);
      calls++;
      if (calls == 1) return _pageResponse([_item('R-1')], next: 'cursor-1');
      if (calls == 2) {
        return http.Response(jsonEncode({'error': 'auth_required'}), 401);
      }
      return _pageResponse([_item('R-2')]);
    });
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
      reauth: () async {
        reauths++;
        return 'id-token-2';
      },
    );
    expect(outcome.restored, 2);
    expect(reauths, 1);
    expect(cursors, [null, 'cursor-1', 'cursor-1']);
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-1', 'R-2']);
  });

  test('429 rate_limited waits Retry-After and resumes the same cursor', () async {
    var calls = 0;
    final cursors = <Object?>[];
    final waits = <Duration>[];
    final svc = service((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      cursors.add(body['cursor']);
      calls++;
      if (calls == 1) return _pageResponse([_item('R-1')], next: 'cursor-1');
      if (calls == 2) {
        return http.Response(
          jsonEncode({'error': 'rate_limited'}),
          429,
          headers: {'retry-after': '60'},
        );
      }
      return _pageResponse([_item('R-2')]);
    }, wait: (delay) async => waits.add(delay));
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 2);
    expect(waits, [const Duration(seconds: 60)]);
    expect(cursors, [null, 'cursor-1', 'cursor-1']);
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-1', 'R-2']);
  });

  test('503 service_unavailable with Retry-After waits once, then resumes', () async {
    var failed = false;
    final waits = <Duration>[];
    final cursors = <Object?>[];
    final svc = service((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      cursors.add(body['cursor']);
      if (body['cursor'] == null) {
        return _pageResponse([_item('R-1')], next: 'cursor-1', total: 2);
      }
      if (!failed) {
        failed = true;
        return http.Response(
          jsonEncode({'error': 'service_unavailable'}),
          503,
          headers: {'retry-after': '5'},
        );
      }
      return _pageResponse([_item('R-2')], total: 2);
    }, wait: (delay) async => waits.add(delay));
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 2);
    expect(waits, [const Duration(seconds: 5)]);
    expect(cursors, [null, 'cursor-1', 'cursor-1']);
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-1', 'R-2']);
  });

  test('four consecutive Retry-After failures stop and leave the live DB untouched',
      () async {
    var calls = 0;
    final waits = <Duration>[];
    final svc = service((_) async {
      calls++;
      return http.Response(
        jsonEncode({'error': 'service_unavailable'}),
        503,
        headers: {'retry-after': '2'},
      );
    }, wait: (delay) async => waits.add(delay));
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.serviceUnavailable,
        ),
      ),
    );
    expect(calls, 4);
    expect(waits, hasLength(3));
    expect(await (await LocalDbService.db).query('reports'), isEmpty);
    final summary = await (await LocalDbService.db).query(
      'sync_meta',
      where: 'key=?',
      whereArgs: [ServerRestoreService.summaryMetaKey],
    );
    expect(summary, isEmpty);
  });

  test(
    '10,000 reports across 100 pages survive a 429 wait and a 401 reauth',
    () async {
      const pages = 100;
      const pageSize = 100;
      const total = pages * pageSize;
      var rateLimited = false;
      var reauthenticated = false;
      final cursors = <Object?>[];
      final waits = <Duration>[];
      final svc = service((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final cursor = body['cursor'] as String?;
        cursors.add(cursor);
        final page = cursor == null || cursor == 'cursor-0'
            ? 0
            : int.parse(cursor.split('-')[1]);
        if (!rateLimited && page == 1) {
          rateLimited = true;
          return http.Response(
            jsonEncode({'error': 'rate_limited'}),
            429,
            headers: {'retry-after': '1'},
          );
        }
        if (!reauthenticated && page == 2) {
          reauthenticated = true;
          return http.Response(jsonEncode({'error': 'auth_required'}), 401);
        }
        final items = [
          for (var i = 0; i < pageSize; i++)
            _item('R-${page * pageSize + i}'),
        ];
        return _pageResponse(
          items,
          next: page == pages - 1 ? null : 'cursor-${page + 1}',
          total: total,
        );
      }, wait: (delay) async => waits.add(delay));
      var reauths = 0;
      final outcome = await svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
        reauth: () async {
          reauths++;
          return 'id-token-2';
        },
      );
      expect(outcome.restored, total);
      expect(outcome.total, total);
      expect(reauths, 1);
      expect(waits, [const Duration(seconds: 1)]);
      // 429 와 401 은 각각 같은 커서로 한 번 더 갔고, 잃은 페이지는 없다.
      expect(cursors.where((c) => c == 'cursor-1'), hasLength(2));
      expect(cursors.where((c) => c == 'cursor-2'), hasLength(2));
      final db = await LocalDbService.db;
      final rows = await db.query('reports', columns: ['ID']);
      expect(rows, hasLength(total));
      expect(rows.map((r) => r['ID']).toSet(), hasLength(total));
      final summary = await db.query(
        'sync_meta',
        where: 'key=?',
        whereArgs: [ServerRestoreService.summaryMetaKey],
      );
      expect(summary, hasLength(1));
      final decoded = jsonDecode(summary.single['value']! as String) as Map;
      expect(decoded['status'], 'done');
      expect(decoded['reports'], total);
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  // F8-1: 「새 설치」 경로는 빈 개인 DB 에서만 돈다. 서비스가 직접 확인한다.
  test('fresh restore refuses a non-empty personal DB and changes nothing', () async {
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'LOCAL-1',
      '신고번호': 'SPP-LOCAL-1',
      '신고명': '휴대폰에 있던 신고',
      '상태': '답변완료',
      '종결여부': 'Y',
      '감시목록': 'N',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 1,
    });
    final svc = service((_) async => _pageResponse([_item('R-1')]));
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.concurrentWrite,
        ),
      ),
    );
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['LOCAL-1']);
    expect(
      Directory(dir.path)
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('.restore-stage.')),
      isEmpty,
    );
  });

  // F8-2: 항목이 주장한 ID 와 원문 ID 가 다르면 다른 신고를 덮지 않고 거절한다.
  test('an item whose raw body names another report is rejected', () async {
    final item = _item('R-BODY');
    item['source_report_id'] = 'R-CLAIMED';
    final svc = service((_) async => _pageResponse([item]));
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.code,
          'code',
          'restore_payload_corrupt',
        ),
      ),
    );
    expect(await (await LocalDbService.db).query('reports'), isEmpty);
  });

  // F8-3: 진척 없는 401 재인증은 한 번만. 서버 인증 설정이 틀려도 카카오 로그인을
  // 끝없이 반복하지 않는다.
  test('repeated 401 stops after one re-authentication', () async {
    var calls = 0;
    var reauths = 0;
    final svc = service((_) async {
      calls++;
      return http.Response(jsonEncode({'error': 'auth_required'}), 401);
    });
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
        reauth: () async {
          reauths++;
          return 'id-token-2';
        },
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.authRequired,
        ),
      ),
    );
    expect(reauths, 1);
    expect(calls, 2);
  });

  // F3: 만료·무효 커서(400 invalid_cursor)에서 영구히 멈추지 않고 스테이징을 버린 뒤
  // 처음부터 다시 받는다. 재시작 첫 요청이 401 이면 재인증 1회로 이어 간다.
  test('an invalid cursor restarts from the first page and can re-authenticate once',
      () async {
    var run = 0;
    var reauthenticated = false;
    var expired = false;
    final cursors = <Object?>[];
    final svc = service((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final cursor = body['cursor'] as String?;
      cursors.add(cursor);
      if (run == 0) {
        if (cursor == null) {
          return _pageResponse([_item('R-1')], next: 'cursor-1', total: 2);
        }
        // Retry-After 없는 503: 이번 실행을 멈추고 커서를 저장한 채 끝난다.
        return http.Response(
          jsonEncode({'error': 'service_unavailable'}),
          503,
        );
      }
      if (cursor == 'cursor-1' && !expired) {
        expired = true;
        return http.Response(jsonEncode({'error': 'invalid_cursor'}), 400);
      }
      if (!reauthenticated) {
        reauthenticated = true;
        return http.Response(jsonEncode({'error': 'auth_required'}), 401);
      }
      if (cursor == null) {
        return _pageResponse([_item('R-1')], next: 'cursor-1', total: 2);
      }
      return _pageResponse([_item('R-2')], total: 2);
    });
    await expectLater(
      svc.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.serviceUnavailable,
        ),
      ),
    );
    run = 1;
    var reauths = 0;
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
      reauth: () async {
        reauths++;
        return 'id-token-2';
      },
    );
    expect(outcome.restored, 2);
    expect(reauths, 1);
    // 이어받기 커서 → invalid_cursor → 처음(null) → 401 → 재인증 → 처음 → 다음 페이지.
    expect(cursors, [
      null,
      'cursor-1',
      'cursor-1',
      null,
      null,
      'cursor-1',
    ]);
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-1', 'R-2']);
    final summary = await (await LocalDbService.db).query(
      'sync_meta',
      where: 'key=?',
      whereArgs: [ServerRestoreService.summaryMetaKey],
    );
    expect(summary, hasLength(1));
  });

  // F8-8: 마지막 페이지(cursor == null)를 커밋한 뒤 마무리 전에 멈춘 스테이징은
  // 이어받지 않는다. 재사용하면 받은 수가 두 번 더해진다.
  test('a staging without a resume cursor restarts instead of doubling received',
      () async {
    final stagePath = '${await LocalDbService.getDbPath()}.restore-stage.db';
    final staged = await LocalDbService.openPersonalDatabaseAt(stagePath);
    await staged.insert('sync_meta', {
      'key': ServerRestoreService.stageMetaKey,
      'value': jsonEncode({
        'version': 1,
        'dataset_key': _dataset,
        'cursor': null,
        'received': 2,
        'updated_at': '2026-12-07T00:00:00.000Z',
      }),
    });
    await staged.close();
    final progress = <(int, int?)>[];
    final svc = service((_) async {
      return _pageResponse([_item('R-1'), _item('R-2')], total: 2);
    });
    final outcome = await svc.restore(
      mode: ServerRestoreMode.fresh,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
      onProgress: (received, total) => progress.add((received, total)),
    );
    expect(outcome.restored, 2);
    expect(progress.first, (2, 2));
    expect(
      await (await LocalDbService.db).query('reports'),
      hasLength(2),
    );
  });

  // F4: 덮어쓰기 교체가 실패하면 정식 되돌리기 칸(3칸)을 건드리지 않고, 임시
  // `import-undo-pending` 파일도 남기지 않는다.
  test('a failed overwrite exchange leaves the undo slots untouched', () async {
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'KEEP-1',
      '신고번호': 'SPP-KEEP-1',
      '신고명': '지킬 신고',
      '상태': '답변완료',
      '종결여부': 'Y',
      '감시목록': 'N',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 1,
    });
    final dbPath = await LocalDbService.getDbPath();
    final existing = File('$dbPath.before_import.1.bak')
      ..writeAsBytesSync(await File(dbPath).readAsBytes());
    final existingHash = sha256.convert(existing.readAsBytesSync()).toString();
    await expectLater(
      LocalDbService.commitServerRestoreOverwrite(
        prepared: '$dbPath.missing-prepared.db',
        personalOnly: true,
      ),
      throwsA(anything),
    );
    final slots = Directory(dir.path)
        .listSync()
        .whereType<File>()
        .where((f) => p.basename(f.path).contains('.before_import.'))
        .toList();
    expect(slots, hasLength(1));
    expect(slots.single.path, existing.path);
    expect(
      sha256.convert(slots.single.readAsBytesSync()).toString(),
      existingHash,
    );
    expect(
      Directory(dir.path)
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).contains('import-undo-pending')),
      isEmpty,
    );
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['KEEP-1']);
  });

  // R2-3: 덮어쓰기 교환도 파일 복원과 같이 끊긴 주인 변경 저널을 복구한다.
  // `recoverOwnerChange: false` 로 되돌리면 임시 저널이 그대로 남아 실패한다.
  test('overwrite exchange recovers an interrupted owner-change journal',
      () async {
    await LocalDbService.db;
    final dbPath = await LocalDbService.getDbPath();
    final temporary = File('$dbPath.owner-change.json.tmp');
    await temporary.parent.create(recursive: true);
    await temporary.writeAsString('{"interrupted":true}');
    expect(temporary.existsSync(), isTrue);

    final svc = service((_) async => _pageResponse([_item('R-1')]));
    await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    await svc.commitOverwrite();

    expect(
      temporary.existsSync(),
      isFalse,
      reason: 'a finished owner-change journal recovery removes its temp file',
    );
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-1']);
  });

  // F4: 성공한 덮어쓰기의 되돌리기 사본은 체크포인트 뒤에 뜬 「덮어쓰기 직전」
  // 개인 DB 다. 그 사본을 열면 옛 신고가 하나도 빠지지 않는다(방금 쓴 WAL 행 포함).
  test('the undo copy after a successful overwrite is the exact previous DB',
      () async {
    final db = await LocalDbService.db;
    // 방금 쓴 행이 아직 본체로 체크포인트되지 않은 상태를 만든다.
    await db.rawQuery('PRAGMA journal_mode=WAL');
    await db.rawQuery('PRAGMA wal_autocheckpoint=0');
    for (final id in ['OLD-1', 'OLD-2']) {
      await db.insert('reports', {
        'ID': id,
        '신고번호': 'SPP-$id',
        '신고명': '옛 $id',
        '상태': '답변완료',
        '종결여부': 'Y',
        '감시목록': 'N',
        'category': 'traffic',
        'raw_content': '',
        'synced_at': 1,
      });
    }
    final svc = service((_) async => _pageResponse([_item('R-1')]));
    await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    await svc.commitOverwrite();
    final backups = Directory(dir.path)
        .listSync()
        .whereType<File>()
        .where((f) => p.basename(f.path).startsWith('standalone_reports.db.before_import.'))
        .toList();
    expect(backups, hasLength(1));
    expect(await LocalDbService.latestImportBackup(), backups.single.path);
    final live = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(live.map((r) => r['ID']), ['R-1']);
    // 사본을 직접 열어 「덮어쓰기 직전」 자료가 그대로인지 확인한다(되돌리기 지점).
    final undo = await LocalDbService.openPersonalDatabaseAt(
      backups.single.path,
      readOnly: true,
    );
    try {
      final rows = await undo.query('reports', orderBy: 'ID');
      expect(rows.map((r) => r['ID']), ['OLD-1', 'OLD-2']);
      final integrity = await undo.rawQuery('PRAGMA integrity_check');
      expect(integrity.first.values.first, 'ok');
    } finally {
      await undo.close();
    }
    // 교환 저널은 성공하면 남지 않는다.
    expect(
      Directory(dir.path)
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.exchange.json')),
      isEmpty,
    );
  });

  // F7: 덮어쓰기 성공은 되돌리기 개정을 올리고 DB 교체 훅을 부른다. 실패는 올리지 않는다.
  test('a successful overwrite bumps the revert revision and notifies', () async {
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'OLD-1',
      '신고번호': 'SPP-OLD-1',
      '신고명': '옛 신고',
      '상태': '답변완료',
      '종결여부': 'Y',
      '감시목록': 'N',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 1,
    });
    final previous = LocalDbService.onDatabaseReplaced;
    var notified = 0;
    var revisionSawReleased = false;
    LocalDbService.onDatabaseReplaced = () {
      // F7: 리스너가 도는 시점에 복원 잠금·파일 교환 잠금이 모두 풀려 있어야
      // 다시 DB 를 열 수 있다(`_refuseDuringBackgroundWork` 에 막히지 않는다).
      expect(LocalDbService.serverRestoreInProgress, isFalse);
      expect(LocalDbService.fileOperationInProgress, isFalse);
      notified++;
    };
    void onRevision() {
      expect(LocalDbService.serverRestoreInProgress, isFalse);
      expect(LocalDbService.fileOperationInProgress, isFalse);
      revisionSawReleased = true;
    }

    LocalDbService.backupRestoreRevision.addListener(onRevision);
    addTearDown(() {
      LocalDbService.onDatabaseReplaced = previous;
      LocalDbService.backupRestoreRevision.removeListener(onRevision);
    });
    final revision = LocalDbService.backupRestoreRevision.value;
    final svc = service((_) async => _pageResponse([_item('R-1')]));
    await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    await svc.commitOverwrite();
    expect(LocalDbService.backupRestoreRevision.value, revision + 1);
    expect(revisionSawReleased, isTrue);
    expect(notified, greaterThanOrEqualTo(1));
  });

  test('a failed overwrite does not bump the revert revision', () async {
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'OLD-1',
      '신고번호': 'SPP-OLD-1',
      '신고명': '옛 신고',
      '상태': '답변완료',
      '종결여부': 'Y',
      '감시목록': 'N',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 1,
    });
    final revision = LocalDbService.backupRestoreRevision.value;
    final previous = LocalDbService.onDatabaseReplaced;
    var notified = 0;
    LocalDbService.onDatabaseReplaced = () {
      expect(LocalDbService.serverRestoreInProgress, isFalse);
      expect(LocalDbService.fileOperationInProgress, isFalse);
      notified++;
    };
    addTearDown(() => LocalDbService.onDatabaseReplaced = previous);
    final svc = service((_) async => _pageResponse([_item('R-1')]));
    await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    // 미리보기와 확인 사이에 휴대폰 자료가 바뀐 상황.
    await db.insert('reports', {
      'ID': 'NEW-1',
      '신고번호': 'SPP-NEW-1',
      '신고명': '새 신고',
      '상태': '처리중',
      '종결여부': 'N',
      '감시목록': 'N',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 2,
    });
    await expectLater(
      svc.commitOverwrite(),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.concurrentWrite,
        ),
      ),
    );
    expect(LocalDbService.backupRestoreRevision.value, revision);
    expect(notified, greaterThanOrEqualTo(1), reason: '실패도 잠금이 풀린 뒤 알린다');
  });

  // Neon 추가 검수: restore(overwrite) 가 자기 runServerRestore 안에서
  // commitOverwrite() 를 중첩 호출해 늘 DbBusyException 으로 실패하던 결함.
  test('restore(overwrite) commits in one restore lock and notifies after release',
      () async {
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'OLD-1',
      '신고번호': 'SPP-OLD-1',
      '신고명': '옛 신고',
      '상태': '답변완료',
      '종결여부': 'Y',
      '감시목록': 'N',
      'category': 'traffic',
      'raw_content': '',
      'synced_at': 1,
    });
    final previous = LocalDbService.onDatabaseReplaced;
    var notified = 0;
    LocalDbService.onDatabaseReplaced = () {
      expect(LocalDbService.serverRestoreInProgress, isFalse);
      expect(LocalDbService.fileOperationInProgress, isFalse);
      notified++;
    };
    addTearDown(() => LocalDbService.onDatabaseReplaced = previous);
    final revision = LocalDbService.backupRestoreRevision.value;
    final svc = service(
      (_) async => _pageResponse([_item('R-1'), _item('R-2')]),
    );
    final outcome = await svc.restore(
      mode: ServerRestoreMode.overwrite,
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(outcome.restored, 2);
    final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
    expect(rows.map((r) => r['ID']), ['R-1', 'R-2']);
    expect(LocalDbService.backupRestoreRevision.value, revision + 1);
    expect(notified, greaterThanOrEqualTo(1));
    final backups = Directory(dir.path)
        .listSync()
        .whereType<File>()
        .where(
          (f) => p.basename(f.path).startsWith(
            'standalone_reports.db.before_import.',
          ),
        )
        .toList();
    expect(backups, hasLength(1), reason: '되돌리기 사본도 남는다');
    final undo = await LocalDbService.openPersonalDatabaseAt(
      backups.single.path,
      readOnly: true,
    );
    try {
      final old = await undo.query('reports', columns: ['ID']);
      expect(old.map((r) => r['ID']), ['OLD-1']);
    } finally {
      await undo.close();
    }
  });
}
