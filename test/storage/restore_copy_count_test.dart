// 앱 백업 복원 한 번에 입력 쪽 사본을 몇 번 만들고, 임시 폴더에 입력 크기
// 사본이 동시에 몇 개 있는지, 무엇을 지우는지를 값으로 본다(RESTORE-COPY-COUNT).
// 시간은 호스트 부하에 흔들리므로 단언하지 않는다. 기록은 저장 모듈의 시험
// 주입점(DatabaseFiles.faultForTest)으로 한다: 검증 복사는 'published'(복사
// 대상), 논리 사본은 끝의 'file_sync'(대상 backup.db), 이름 바꾸기는 'rename',
// 지우기는 'remove'로 지나간다.
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';

const _stagedName = 'standalone_reports_restore.db';

/// 복원 한 번 동안 저장 모듈을 지나간 일.
class _Trace {
  final events = <(String, String)>[];

  /// 입력 쪽 임시 폴더(가져오기 준비·스테이징). 경로는 이벤트에서 모은다.
  final tempDirs = <String>{};

  /// 이벤트 시점마다 임시 폴더에 있던 "입력 크기" DB 파일 수의 최대.
  int maxLargeTempFiles = 0;

  /// 스테이징으로 옮기는/복사하는 시점에 원본 사본(input.db)이 남아 있었는가.
  bool inputCopyAliveAtStaging = false;

  void Function(String point, String path)? inject;

  void record(String point, String path, int largeBytes) {
    events.add((point, path));
    for (var dir = Directory(p.dirname(path));
        dir.path != dir.parent.path;
        dir = dir.parent) {
      final name = p.basename(dir.path);
      if (name.startsWith('mysafetyreport_import_') ||
          name.startsWith('mysafetyreport_restore_staged_')) {
        tempDirs.add(dir.path);
        break;
      }
    }
    var large = 0;
    for (final dir in tempDirs) {
      final d = Directory(dir);
      if (!d.existsSync()) continue;
      for (final f in d.listSync(recursive: true).whereType<File>()) {
        if (f.lengthSync() >= largeBytes) large++;
      }
    }
    if (large > maxLargeTempFiles) maxLargeTempFiles = large;
    if (point == 'rename' && p.basename(path) == _stagedName) {
      inputCopyAliveAtStaging = File(
        p.join(p.dirname(path), 'input.db'),
      ).existsSync() ||
          tempDirs.any((d) => File(p.join(d, 'input.db')).existsSync());
    }
    inject?.call(point, path);
  }

  int count(String point, String basename) => events
      .where((e) => e.$1 == point && p.basename(e.$2) == basename)
      .length;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Directory picked;
  useTestKakaoAccount();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_restore_copy_count_');
    picked = Directory('${dir.path}/picked')..createSync();
    await databaseFactory.setDatabasesPath('${dir.path}/db');
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
    final livePath = await LocalDbService.getDbPath();
    await deleteDatabase(livePath);
    final dbDir = Directory(p.dirname(livePath));
    if (dbDir.existsSync()) {
      for (final f in dbDir.listSync().whereType<File>()) {
        if (p.basename(f.path).contains('.before_import.')) f.deleteSync();
      }
    }
    final db = await LocalDbService.db;
    await stampOwner(db);
    final body = List.filled(2000, '가').join();
    final batch = db.batch();
    for (var i = 0; i < 200; i++) {
      batch.insert('reports', {
        'ID': 'r$i',
        '신고번호': 'SPP-$i',
        'category': 'traffic',
        '신고내용': body,
      });
    }
    await batch.commit(noResult: true);
  });
  tearDown(() => DatabaseFiles.faultForTest = null);

  /// 지금 DB를 사용자가 고른 것처럼 다른 폴더의 백업 파일로 내보낸다.
  Future<String> userBackup(String name) async {
    final path = '${picked.path}/$name.db';
    await LocalDbService.exportBackup(path);
    return path;
  }

  String digest(String path) =>
      sha256.convert(File(path).readAsBytesSync()).toString();

  Future<_Trace> traced(String source) async {
    final trace = _Trace();
    final large = File(source).lengthSync() ~/ 2;
    DatabaseFiles.faultForTest = (point, path) =>
        trace.record(point, path, large);
    return trace;
  }

  void expectSourceUntouched(_Trace trace, String source, String before) {
    expect(File(source).existsSync(), isTrue, reason: '고른 원본은 남는다');
    expect(digest(source), before, reason: '고른 원본 바이트는 그대로다');
    for (final (point, path) in trace.events) {
      if (const {'remove', 'rename', 'published', 'copy_chunk'}.contains(
        point,
      )) {
        expect(
          p.isWithin(picked.path, path) || p.equals(path, source),
          isFalse,
          reason: '$point $path: 원본 폴더의 파일을 바꾸거나 지우지 않는다',
        );
      }
    }
  }

  void expectNoTempLeft(_Trace trace) {
    expect(trace.tempDirs, isNotEmpty);
    for (final d in trace.tempDirs) {
      expect(Directory(d).existsSync(), isFalse, reason: '임시 사본이 남지 않는다: $d');
    }
  }

  test('one restore makes one private input copy and one checked snapshot, '
      'moves that snapshot into staging and keeps at most two input-sized '
      'temporary files at once', () async {
    final source = await userBackup('chosen');
    final before = digest(source);
    // 지금 DB를 백업과 다르게 만든다(적용되면 200건으로 돌아온다).
    await (await LocalDbService.db).delete('reports', where: "ID >= 'r5'");
    final ticket = await freshTicketForTest(
      source,
      purpose: ImportPurpose.backupRestore,
    );
    final trace = await traced(source);
    await LocalDbService.replaceFromBackup(
      source,
      ticket: ticket,
      scopeRoot: '${dir.path}/scope',
    );
    DatabaseFiles.faultForTest = null;

    // 검증 복사(원본 본체 → 사설 input.db): 수리 전 2(종류 판정 + 준비).
    expect(trace.count('published', 'input.db'), 1);
    // 논리 사본(input.db → backup.db, 값·타입 대조 + 무결성 검사): 수리 전 2.
    expect(trace.count('file_sync', 'backup.db'), 1);
    // 스테이징: 수리 전 검증 복사 1. 이제 같은 폴더 안 이름 바꾸기 1.
    expect(trace.count('published', _stagedName), 0);
    expect(trace.count('rename', _stagedName), 1);
    expect(trace.inputCopyAliveAtStaging, isFalse, reason: 'input.db는 논리 사본 뒤 바로 지운다');
    // 같은 순간 임시 폴더의 입력 크기 파일: 수리 전 3(input.db·backup.db·스테이징).
    expect(trace.maxLargeTempFiles, 2);
    expectSourceUntouched(trace, source, before);
    expectNoTempLeft(trace);
    // 적용된 것은 검증한 그 백업이다(모든 행).
    final rows = await (await LocalDbService.db).query('reports');
    expect(rows, hasLength(200));
  });

  test('a backup with a legacy table is refused on the prepared copy, '
      'without exchange, leftovers or touching the chosen file', () async {
    final source = await userBackup('mixed');
    final legacy = await openDatabase(source, singleInstance: false);
    await legacy.execute('CREATE TABLE mysafety_report(ID TEXT)');
    await legacy.close();
    final before = digest(source);
    final live = await LocalDbService.getDbPath();
    await LocalDbService.closeDb();
    final liveBefore = digest(live);
    final ticket = await freshTicketForTest(
      source,
      purpose: ImportPurpose.backupRestore,
    );
    final trace = await traced(source);
    await expectLater(
      LocalDbService.replaceFromBackup(
        source,
        ticket: ticket,
        scopeRoot: '${dir.path}/scope',
      ),
      throwsA(isA<BackupInputException>()),
    );
    DatabaseFiles.faultForTest = null;
    expect(trace.count('rename', _stagedName), 0, reason: '거절은 스테이징 전');
    expect(digest(live), liveBefore);
    expect(File('$live.exchange.json').existsSync(), isFalse);
    expectSourceUntouched(trace, source, before);
    expectNoTempLeft(trace);
  });

  test('a failure while staging leaves the current DB, journal and the '
      'chosen file as they were and removes the temporary copies', () async {
    final source = await userBackup('stage_fail');
    final before = digest(source);
    final live = await LocalDbService.getDbPath();
    await LocalDbService.closeDb();
    final liveBefore = digest(live);
    final ticket = await freshTicketForTest(
      source,
      purpose: ImportPurpose.backupRestore,
    );
    final trace = await traced(source);
    trace.inject = (point, path) {
      if (point == 'rename' && p.basename(path) == _stagedName) {
        throw const FileSystemException('injected staging failure');
      }
    };
    await expectLater(
      LocalDbService.replaceFromBackup(
        source,
        ticket: ticket,
        scopeRoot: '${dir.path}/scope',
      ),
      throwsA(isA<FileSystemException>()),
    );
    DatabaseFiles.faultForTest = null;
    expect(digest(live), liveBefore, reason: '지금 DB는 그대로');
    expect(File('$live.exchange.json').existsSync(), isFalse, reason: '교환 기록 없음');
    expect(await LocalDbService.latestImportBackup(), isNull, reason: '되돌리기 사본도 만들지 않았다');
    expectSourceUntouched(trace, source, before);
    expectNoTempLeft(trace);
  });

  // 게시 직전 파일(스테이징)의 무결성 검사를 값으로 지킨다. 준비 사본은 논리
  // 사본 안의 검사를 통과한 뒤, 스테이징으로 이름을 바꾸기 직전(저장 모듈의
  // 'rename' 주입점은 실제 이름 바꾸기보다 먼저 불린다)에 디스크에서 망가진다
  // (검증 뒤 저장장치에서 바뀐 경우를 흉내). 표에는 행이 있는데 색인에는 없게
  // 만들어 열기·주인 확인·티켓 확인은 지나가고 무결성 검사에만 걸리게 한다.
  // 이 검사를 빼면 망가진 파일이 게시되어 이 시험이 실패한다.
  test('a staged file damaged after the snapshot check is refused by the '
      'staging integrity check before anything is published', () async {
    final source = await userBackup('damaged_after_check');
    final before = digest(source);
    final live = await LocalDbService.getDbPath();
    await LocalDbService.closeDb();
    final liveBefore = digest(live);
    final ticket = await freshTicketForTest(
      source,
      purpose: ImportPurpose.backupRestore,
    );
    final trace = await traced(source);
    var damaged = false;
    final record = DatabaseFiles.faultForTest!;
    DatabaseFiles.faultForTest = (point, path) async {
      record(point, path);
      if (point != 'rename' || p.basename(path) != _stagedName) return;
      final checked = p.join(p.dirname(path), 'backup.db');
      final db = await openDatabase(checked, singleInstance: false);
      final index = (await db.rawQuery(
        "SELECT type,name,tbl_name,rootpage,sql FROM sqlite_master "
        "WHERE name='sr_report_answer'",
      )).single;
      await db.execute('PRAGMA writable_schema=ON');
      await db.delete('sqlite_master', where: 'name=?', whereArgs: ['sr_report_answer']);
      await db.execute('PRAGMA writable_schema=OFF');
      await db.close();
      final unindexed = await openDatabase(checked, singleInstance: false);
      await unindexed.insert('reports', {
        'ID': 'not-in-index',
        '신고번호': 'SPP-X',
        'category': 'traffic',
        '답변일': '2026-11-17',
      });
      await unindexed.execute('PRAGMA writable_schema=ON');
      await unindexed.insert('sqlite_master', index);
      await unindexed.execute('PRAGMA writable_schema=OFF');
      await unindexed.close();
      final check = await openDatabase(checked, readOnly: true, singleInstance: false);
      expect(
        (await check.rawQuery('PRAGMA integrity_check')).first.values.first,
        isNot('ok'),
        reason: '주입한 손상이 무결성 검사에 실제로 걸린다',
      );
      await check.close();
      damaged = true;
    };
    await expectLater(
      LocalDbService.replaceFromBackup(
        source,
        ticket: ticket,
        scopeRoot: '${dir.path}/scope',
      ),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('백업 파일 검사에서 문제가 발견됐어요'),
        ),
      ),
    );
    DatabaseFiles.faultForTest = null;
    expect(damaged, isTrue);
    expect(trace.count('rename', _stagedName), 1);
    expect(digest(live), liveBefore, reason: '지금 DB는 그대로');
    expect(File('$live.exchange.json').existsSync(), isFalse, reason: '교환 기록 없음');
    expect(await LocalDbService.latestImportBackup(), isNull, reason: '되돌리기 사본도 만들지 않았다');
    expectSourceUntouched(trace, source, before);
    expectNoTempLeft(trace);
  });
}
