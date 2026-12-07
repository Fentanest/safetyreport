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
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/restore_token_holder.dart';
import 'package:safetyreport/services/safepeople_adapter.dart';
import 'package:safetyreport/services/server_restore_client.dart';
import 'package:safetyreport/services/server_restore_service.dart';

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

  for (final atTop in [false, true]) {
    test('a reporter key in the raw body is rejected (top=$atTop)', () async {
      final envelope = _envelope('R-1');
      if (atTop) {
        envelope['C_NAME'] = '신고자';
      } else {
        (envelope['result'] as Map)['C_NAME'] = '신고자';
      }
      final body = jsonEncode(envelope);
      final item = _item('R-1');
      (item['raw']! as Map)['body'] = body;
      (item['raw']! as Map)['sha256'] = sha256
          .convert(utf8.encode(body))
          .toString();
      (item['raw']! as Map)['size'] = utf8.encode(body).length;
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
            (e) => e.kind,
            'kind',
            ServerRestoreErrorKind.corruptPayload,
          ),
        ),
      );
      expect(await (await LocalDbService.db).query('reports'), isEmpty);
    });
  }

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

  test('overwrite counts pending v3 queue rows and discards staging on cancel', () async {
    // v3_source_queue 만 있는 공유 DB 모양(읽기 전용 미리보기 시험).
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
    final svc = service((_) async => _pageResponse([_item('R-1')]));
    final preview = await svc.prepareOverwrite(
      datasetKey: _dataset,
      idToken: token(),
      memberId: '910001',
    );
    expect(preview.unsentReportCount, 2);
    expect(Directory(dir.path).listSync().whereType<File>().where((f) => f.path.endsWith('.restore-stage.db')), hasLength(1));
    await svc.discardStaging();
    expect(
      Directory(dir.path).listSync().whereType<File>().where((f) => f.path.endsWith('.restore-stage.db')),
      isEmpty,
    );
    expect(await (await LocalDbService.db).query('reports'), isEmpty);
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
}
