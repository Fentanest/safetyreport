// 앱 백업 복원(replaceFromBackup) — 교체 방식과 거부 조건 (저장 계층 재설계 R1d, M-11).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/kakao_owner.dart';

Report _report(String id, String number) => Report(
  id: id,
  reportNumber: number,
  name: '신호위반',
  date: '2026-09-01',
  responseDate: '2026-09-10',
  agency: '기관',
  manager: '담당',
  status: '수용',
  result: '수용',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '12가3456',
  law: '',
  location: '서울 강서구 1',
  occurrenceDate: '2026-09-01',
  occurrenceTime: '08:00',
  reportContent: '본문',
  processContent: '처리',
);

Future<Set<String>> _ids() async => (await (await LocalDbService.db).query(
  'reports',
  columns: ['ID'],
)).map((r) => r['ID'] as String).toSet();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Directory files;
  useTestKakaoAccount();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_backup_restore_test_');
    files = Directory('${dir.path}/files')..createSync();
    await databaseFactory.setDatabasesPath(dir.path);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    await stampOwner(
      await LocalDbService.db,
    ); // 게이트가 적는 이 기기 DB 의 주인 — 백업에 함께 들어간다
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  /// 현재 DB 에 [id] 한 건을 넣고 백업 파일로 내보낸 뒤, 라이브 DB 는 [liveId] 한 건만 남긴다.
  Future<String> makeBackup(
    String id, {
    int? version,
    List<String> dropColumns = const [],
  }) async {
    await LocalDbService.upsertReport(
      _report(id, 'SPP-$id'),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    final d = await LocalDbService.db;
    await (await LocalDbService.db).execute(
      'DROP VIEW IF EXISTS ${LocalDbService.effectiveReportsView}',
    ); // 보기가 참조하는 열은 못 지운다
    for (final c in dropColumns) {
      await d.execute('ALTER TABLE reports DROP COLUMN "$c"');
    }
    if (version != null) await d.setVersion(version);
    final path =
        '${files.path}/backup_${DateTime.now().microsecondsSinceEpoch}.db';
    await LocalDbService.exportBackup(path);
    await deleteDatabase(await LocalDbService.getDbPath());
    await LocalDbService.upsertReport(
      _report('live', 'SPP-live'),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    return path;
  }

  test(
    'backup copy failure logs a fixed cause without its destination path',
    () async {
      final lines = <String>[];
      final originalPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = originalPrint);
      final target = '${files.path}/missing-parent/private-canary.db';
      await expectLater(
        LocalDbService.exportBackup(target),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        lines,
        contains('SR_DB_EXPORT failed step=personalBackup code=file_not_found'),
      );
      expect(lines.join(), isNot(contains(target)));
      expect(await _ids(), isEmpty);
    },
  );

  for (final version in [10, 11, 14]) {
    test(
      'older app backup (v$version) is refused, not migrated, and the live DB is untouched',
      () async {
        final path = await makeBackup(
          'old-$version',
          version: version,
          dropColumns: version <= 10 ? ['사진_첫촬영', '사진_끝촬영', '사진_촬영수'] : [],
        );
        expect(await _ids(), {'live'});
        await expectLater(
          restoreFreshDb(path),
          throwsA(
            isA<LegacyDatabaseException>().having(
              (e) => e.toString(),
              'message',
              contains('이전 버전 앱 DB(DB 버전 $version)'),
            ),
          ),
        );
        expect(await _ids(), {'live'});
        expect(
          await (await LocalDbService.db).getVersion(),
          LocalDbService.dbVersion,
        );
        expect(
          await LocalDbService.latestImportBackup(),
          isNull,
          reason: '교체하지 않았으니 before_import 사본도 없다',
        );
      },
    );
  }

  test(
    'P3 failed dataset publication never displaces the three genuine undo backups',
    () async {
      final incoming = await makeBackup('next');
      final main = await LocalDbService.getDbPath();
      await LocalDbService.closeDb();
      final original = <String, List<int>>{};
      for (var i = 1; i <= 3; i++) {
        final copy = await File(main).copy('$main.before_import.$i.bak');
        original[copy.path] = await copy.readAsBytes();
      }
      final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
      try {
        await store.db.execute(
          "CREATE TEMP TRIGGER fail_import_dataset BEFORE INSERT ON meta WHEN NEW.key='local_dataset_id' BEGIN SELECT RAISE(ABORT,'synthetic dataset failure'); END",
        );
        for (var i = 0; i < 3; i++) {
          await expectLater(
            restoreFreshDb(incoming),
            throwsException,
          );
          final actual = File(main).parent
              .listSync()
              .whereType<File>()
              .where(
                (f) =>
                    f.path.startsWith('$main.before_import.') &&
                    f.path.endsWith('.bak'),
              )
              .toList();
          expect(actual.map((f) => f.path).toSet(), original.keys.toSet());
          for (final e in original.entries) {
            expect(await File(e.key).readAsBytes(), e.value);
          }
        }
        await store.db.execute('DROP TRIGGER fail_import_dataset');
        await restoreFreshDb(incoming);
        expect(await _ids(), {'next'});
        final actual = File(main).parent
            .listSync()
            .whereType<File>()
            .where(
              (f) =>
                  f.path.startsWith('$main.before_import.') &&
                  f.path.endsWith('.bak'),
            )
            .toList();
        expect(actual, hasLength(3));
        expect(await File('$main.before_import.2.bak').exists(), isTrue);
        expect(await File('$main.before_import.3.bak').exists(), isTrue);
      } finally {
        await CommunityStore.closeForTest(store.path);
      }
    },
  );

  // SOL-05: 가져오기·복원 직전 사본과 되돌리기. D178 전에는 서버 DB 가져오기로
  // 단언했다(server_import_test). 같은 요구를 남은 진입인 앱 백업 복원으로 값 단언한다.
  Future<String> ownedBackup(String id) async {
    await stampOwner(await LocalDbService.db);
    return makeBackup(id);
  }

  Future<void> clearUndoCopies() async {
    final dbFile = File(await LocalDbService.getDbPath());
    for (final f in dbFile.parent.listSync().whereType<File>()) {
      if (f.uri.pathSegments.last.contains('.before_import.')) f.deleteSync();
    }
  }

  test(
    'a successful restore keeps the previous DB as a backup, newest three only (SOL-05)',
    () async {
      await clearUndoCopies();
      final backups = [for (var i = 0; i < 5; i++) await ownedBackup('r$i')];
      for (final path in backups) {
        await restoreFreshDb(path);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(await _ids(), contains('r4'));
      final latest = await LocalDbService.latestImportBackup();
      expect(latest, isNotNull);
      final copy = await openDatabase(
        latest!,
        readOnly: true,
        singleInstance: false,
      );
      final ids = (await copy.query('reports', columns: ['ID']))
          .map((r) => r['ID'] as String)
          .toSet();
      await copy.close();
      expect(ids, contains('r3'), reason: '마지막 복원 직전 DB');
      expect(ids, isNot(contains('r4')));
      final dbPath = await LocalDbService.getDbPath();
      final base = File(dbPath).uri.pathSegments.last;
      final kept = File(dbPath).parent
          .listSync()
          .whereType<File>()
          .where(
            (f) => f.uri.pathSegments.last.startsWith('$base.before_import.'),
          )
          .length;
      expect(kept, LocalDbService.importBackupKeep);
    },
  );

  test(
    'the settings revert brings back the DB from before the last restore, and can be undone (SOL-05 recheck)',
    () async {
      await clearUndoCopies();
      expect(
        await LocalDbService.revertToPreviousImport(ticket: null),
        isFalse,
        reason: '사본이 없으면 아무것도 하지 않는다',
      );
      final a = await ownedBackup('A');
      final b = await ownedBackup('B');
      await restoreFreshDb(a);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await restoreFreshDb(b);
      expect(await _ids(), allOf(contains('B'), isNot(contains('A'))));
      final before = await LocalDbService.latestImportBackup();
      expect(before, isNotNull);
      await expectLater(
        LocalDbService.revertToPreviousImport(ticket: null),
        throwsA(isA<ForeignDatabaseException>()),
        reason: '사본이 있어도 티켓 없이는 되돌리지 않는다',
      );
      expect(await _ids(), allOf(contains('B'), isNot(contains('A'))));
      final revertTicket = await freshTicketForTest(
        before!,
        purpose: ImportPurpose.revertPrevious,
      );
      expect(
        await LocalDbService.revertToPreviousImport(ticket: revertTicket),
        isTrue,
      );
      expect(await _ids(), allOf(contains('A'), isNot(contains('B'))));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final latest = await LocalDbService.latestImportBackup();
      expect(latest, isNotNull);
      final revertAgain = await freshTicketForTest(
        latest!,
        purpose: ImportPurpose.revertPrevious,
      );
      expect(
        await LocalDbService.revertToPreviousImport(ticket: revertAgain),
        isTrue,
        reason: '되돌리기 직전 DB(B)도 사본으로 남는다',
      );
      expect(await _ids(), allOf(contains('B'), isNot(contains('A'))));
    },
  );

  test('a backup from this app version is swapped in', () async {
    final path = await makeBackup('cur-1');
    await restoreFreshDb(path);
    expect(await _ids(), {'cur-1'});
  });

  test(
    'backup from a newer app is refused and the live DB is untouched',
    () async {
      final path = await makeBackup(
        'new-1',
        version: LocalDbService.dbVersion + 1,
      );
      await expectLater(
        restoreFreshDb(path),
        throwsException,
      );
      expect(await _ids(), {'live'});
    },
  );

  test('a v17 app backup is upgraded in place (detail table created empty)', () async {
    await LocalDbService.upsertReport(
      _report('old-17', 'SPP-old-17'),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    final d = await LocalDbService.db;
    await (await LocalDbService.db).execute(
      'DROP VIEW IF EXISTS ${LocalDbService.effectiveReportsView}',
    );
    await d.execute('DROP TABLE report_detail_raw');
    await d.setVersion(17);
    final path = '${files.path}/backup_v17.db';
    await LocalDbService.exportBackup(path);
    // 원본 표가 없는 v17 백업 — 교체 전에 올린다.
    await deleteDatabase(await LocalDbService.getDbPath());
    await LocalDbService.upsertReport(
      _report('live', 'SPP-live'),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    await restoreFreshDb(path);
    expect(await _ids(), {'old-17'});
    expect(
      await (await LocalDbService.db).getVersion(),
      LocalDbService.dbVersion,
    );
    expect(
      await (await LocalDbService.db).query('report_detail_raw'),
      isEmpty,
      reason: '올려 받은 예전 백업의 원본 표는 비어 있다',
    );
  });

  test('export and restore keep detail rows with identical bytes', () async {
    final envelope = <String, dynamic>{
      'result': {
        'C_NO': 7,
        'C_NAME': '홍길동',
        'C_A_CONTENTS': '합성 본문',
      },
      'resultCode': '0000',
    };
    final prepared = prepareRawDetail(envelope);
    await LocalDbService.upsertReport(
      _report('raw-1', 'SPP-raw-1'),
      'traffic',
      '자동차·교통위반-신호위반',
      rawDetail: RawDetailUpsert(
        zlib: compressRawDetail(prepared.canonical),
        sha256: prepared.sha256,
        size: prepared.canonical.length,
        fetchedAt: '2026-10-17T12:00:00.000Z',
        source: 'crawl',
      ),
    );
    final path = '${files.path}/backup_raw.db';
    await LocalDbService.exportBackup(path);
    await deleteDatabase(await LocalDbService.getDbPath());
    await restoreFreshDb(path);
    final d = await LocalDbService.db;
    final row =
        (await d.query(
          'report_detail_raw',
          where: 'ID = ?',
          whereArgs: ['raw-1'],
        )).single;
    final want = compressRawDetail(prepared.canonical);
    expect(row['raw_zlib'], want, reason: '백업·복원에서 BLOB 바이트 그대로');
    expect(row['raw_sha256'], prepared.sha256);
    expect(row['raw_size'], prepared.canonical.length);
    expect(row['fetched_at'], '2026-10-17T12:00:00.000Z');
    expect(row['source'], 'crawl');
  });

  test('복수 법규 원본과 사용자 수정값을 백업 복원한다', () async {
    const raw = '도로교통법 제32조\n도로교통법 제33조';
    const edited = '장애인복지법 제39조제3항\n장애인복지법 제90조제3항';
    await LocalDbService.upsertReport(
      _report('law', 'SPP-law').copyWith(law: raw),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    await LocalDbService.updateEditableRecord('law', {'위반법규': edited});
    final path = '${files.path}/multilaw.db';
    await LocalDbService.exportBackup(path);
    await deleteDatabase(await LocalDbService.getDbPath());
    await restoreFreshDb(path);
    final d = await LocalDbService.db;
    expect((await d.query('reports', columns: ['위반법규'])).single['위반법규'], raw);
    expect(
      (await d.query(
        'report_override',
        where: 'column_name = ?',
        whereArgs: ['위반법규'],
      )).single['value'],
      edited,
    );
    expect(
      (await d.query(
        LocalDbService.effectiveReportsView,
        columns: ['위반법규'],
      )).single['위반법규'],
      edited,
    );
  });

  test('a creation-scope record file is refused by restore and enrolled nowhere', () async {
    // CS13: 외부 record를 import 패키지로 반입하면 거절하고, 등록·소비하지 않는다.
    final recordPath = '${files.path}/some-target.creation-record.json';
    await File(recordPath).writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: '00000000-0000-4000-8000-000000000001',
        logicalStore: '/elsewhere/community.db',
        stage: '/elsewhere/community.db.publish-stage',
        dbUuid: 'db-external',
        creator: 'external',
        operation: 'external-op',
      ),
      flush: true,
    );
    final before = await File(recordPath).readAsString();
    await LocalDbService.upsertReport(
      _report('live', 'SPP-live'),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    await expectLater(restoreFreshDb(recordPath), throwsException);
    expect(await _ids(), {'live'}, reason: '라이브 DB를 건드리지 않는다');
    expect(
      await File(recordPath).readAsString(),
      before,
      reason: '외부 record를 소비·변경하지 않는다',
    );
  });

  test('a server DB is refused by the app backup restore', () async {
    final path = '${files.path}/server.db';
    final s = await openDatabase(path);
    await s.execute('CREATE TABLE mysafety (ID TEXT PRIMARY KEY)');
    await s.execute('CREATE TABLE mysafetymerge_traffic (ID TEXT PRIMARY KEY)');
    await s.close();
    await LocalDbService.upsertReport(
      _report('live', 'SPP-live'),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    await expectLater(restoreFreshDb(path), throwsException);
    expect(await _ids(), {'live'});
  });

  test('no staging directories are left behind', () async {
    // 시스템 임시 폴더는 병렬로 도는 다른 테스트 파일의 복원도 잠깐 쓴다. 이 테스트 전부터 있던 것은 빼고,
    // 새로 생긴 것 중 잠시 뒤에도 남아 있는 것(= 실제로 정리되지 않은 것)만 실패로 본다.
    Set<String> staging() => Directory.systemTemp
        .listSync()
        .where(
          (e) =>
              e.path.contains('mysafetyreport_restore_staged_') ||
              // 스테이징은 이제 준비 사본 폴더 안에서 이름만 바꾼다.
              e.path.contains('mysafetyreport_import_'),
        )
        .map((e) => e.path)
        .toSet();
    final before = staging();
    final path = await makeBackup('cur-2');
    await restoreFreshDb(path);
    final refused = await makeBackup('old-2', version: 11, dropColumns: []);
    await expectLater(
      restoreFreshDb(refused),
      throwsA(isA<LegacyDatabaseException>()),
    );
    var leftovers = staging().difference(before);
    for (var i = 0; i < 50 && leftovers.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      leftovers = leftovers.intersection(staging());
    }
    expect(leftovers, isEmpty);
  });
}
