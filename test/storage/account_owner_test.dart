// 신고 자료의 주인 = 로그인한 카카오 계정 (2026-09-27 사용자 결정, 서버 tests/test_account_data.py 와 같은 규칙).
// - 주인 검사는 읽기 전용이고, 서버 연결 성공 뒤 빈 주인만 기록한다. 다르면 mismatch.
// - 카카오 로그아웃은 신고 자료만 지운다(감시목록·지오코딩 캐시 유지), 동기화·지도 변환 중이면 아무것도 지우지 않는다.
// - 가져오기·복원은 주인이 같은 DB 만 받는다(주인 없는 DB·다른 계정 DB·로그인 확인 불가 거절, 무엇이든 바꾸기 전에).
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/server_db_fixture.dart';
import '../support/kakao_owner.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';

Report _report(int i) => Report(
  id: 'm-$i',
  reportNumber: 'SPP-2609-00001$i',
  name: '신호위반',
  date: '2026-09-0$i',
  responseDate: '2026-09-1$i',
  agency: '서울특별시 강서경찰서 교통과',
  manager: '김담당',
  status: '수용',
  result: '수용',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '1$i가3451',
  law: '도로교통법 제5조',
  location: '서울특별시 강서구 마곡동 $i',
  occurrenceDate: '2026-09-0$i',
  occurrenceTime: '08:0$i',
  reportContent: '본문 $i',
  processContent: '처리 $i',
  rating: null,
  ratingCause: '',
  pollStatus: '참여 가능',
);

Future<void> _reset() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm']) {
    final f = File('$path$ext');
    if (f.existsSync()) await f.delete();
  }
}

Future<void> _seed() async {
  for (var i = 1; i <= 3; i++) {
    await LocalDbService.upsertReport(_report(i), 'traffic', '자동차·교통위반-신호위반');
  }
  await LocalDbService.setWatchlistNumbers({'SPP-2609-000012'});
  await (await LocalDbService.db).insert('geocode_cache', {
    '주소정규화': '남길 주소',
    '상태': 'ok',
    'source': 'kakao',
  });
}

Future<int> _count(String table) async =>
    (await (await LocalDbService.db).rawQuery('SELECT count(*) AS n FROM $table')).first['n'] as int;

/// 지금 스키마(6)의 서버 DB — 주인 [owner] 를 mysafety_sync_meta 에 적는다.
Future<String> _serverDb(Directory dir, String? owner, {String id = 's1'}) async {
  final path = '${dir.path}/server_${DateTime.now().microsecondsSinceEpoch}.db';
  final db = await openServerSchemaDb(path);
  await insertServerReport(db, {
    'ID': id,
    '상태': '수용',
    '신고번호': 'SPP-$id',
    '신고명': '신호위반',
    '신고일': '2026-09-01',
    '감시목록': 'N',
    '처리상태': '수용',
    '처리기관': '기관',
    '위반장소': '서울 강서구 1',
    '종결여부': 'Y',
    'category': 'traffic',
  });
  if (owner != null) {
    await db.insert('mysafety_sync_meta', {'key': LocalDbService.kakaoMemberMetaKey, 'value': owner});
  }
  await db.close();
  return path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  final defaultProvider = LocalDbService.currentKakaoId;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_account_owner_test_');
    await databaseFactory.setDatabasesPath(dir.path);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LocalDbService.currentKakaoId = () async => '910001';
    await _reset();
    await _seed();
  });
  tearDown(() => LocalDbService.currentKakaoId = defaultProvider);
  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  test('owner checks never stamp; successful connection adopts only an empty owner', () async {
    expect(await LocalDbService.dbOwner(), isNull);
    expect(await LocalDbService.checkOwner('910001'), 'empty');
    expect(await LocalDbService.checkOwner('910002'), 'empty');
    expect(await LocalDbService.dbOwner(), isNull);
    expect(await LocalDbService.adoptOwnerIfEmpty('910001'), 'ok');
    expect(await LocalDbService.dbOwner(), '910001');
    expect(await LocalDbService.checkOwner('910001'), 'ok');
    expect(await LocalDbService.checkOwner('910002'), 'mismatch');
    expect(await LocalDbService.adoptOwnerIfEmpty('910002'), 'mismatch');
    expect(await LocalDbService.dbOwner(), '910001', reason: '다른 계정이 와도 주인은 바뀌지 않는다');
    expect(await LocalDbService.checkOwner(null), 'unknown');
    expect(await LocalDbService.checkOwner(''), 'unknown');
  });

  test('adoption rolls back if the login is interrupted during the write', () async {
    var checks = 0;
    await expectLater(
      LocalDbService.adoptOwnerIfEmpty('910001', checkScope: () {
        if (++checks == 2) throw StateError('interrupted');
      }),
      throwsStateError,
    );
    expect(checks, 2);
    expect(await LocalDbService.dbOwner(), isNull);
    expect(await _count('reports'), 3);
  });

  test('logout wipe empties the reports only and clears the owner', () async {
    await LocalDbService.adoptOwnerIfEmpty('910001');
    await (await LocalDbService.db).insert('report_override', {
      'ID': 'm-1',
      'column_name': '처리상태',
      'value': '불수용',
      'updated_at': 1,
    });
    final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    final dataset = await store.localDatasetId();
    expect(await _count('reports'), 3);
    final info = await LocalDbService.wipeReportData('kakao_logout', scopeRoot: '${dir.path}/scope');
    expect(await store.localDatasetId(), isNot(dataset), reason: '지운 자료의 공유 대기 사본이 다음 계정으로 가지 않게 먼저 선회전');
    expect(await _count('reports'), 0);
    expect(await _count('report_override'), 0);
    expect(await LocalDbService.getWatchlistNumbers(), {'SPP-2609-000012'});
    expect(await _count('geocode_cache'), 1);
    expect(await LocalDbService.dbOwner(), isNull, reason: '비운 DB 는 다음 로그인 계정이 주인이 된다');
    expect(info['kept'], LocalDbService.legacyKept);
    final db = await LocalDbService.db;
    expect(await db.getVersion(), LocalDbService.dbVersion);
    expect((await db.rawQuery('PRAGMA integrity_check')).first.values.first, 'ok');
    // 비운 뒤에도 앱이 쓰는 보기·검색이 그대로 동작한다
    expect(await db.query(LocalDbService.effectiveReportsView), isEmpty);
    await LocalDbService.upsertReport(_report(1), 'traffic', '자동차·교통위반-신호위반');
    expect(await db.query(LocalDbService.effectiveReportsView), hasLength(1));
  });

  test('D274: the temp-copy sweep runs first; its failure aborts the wipe with nothing deleted', () async {
    await LocalDbService.adoptOwnerIfEmpty('910001');
    final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    final dataset = await store.localDatasetId();
    final original = LocalDbService.sweepTransferTempCopies;
    addTearDown(() => LocalDbService.sweepTransferTempCopies = original);
    LocalDbService.sweepTransferTempCopies = () async => throw StateError('sweep_failed');
    await expectLater(
      LocalDbService.wipeReportData('kakao_logout', scopeRoot: '${dir.path}/scope'),
      throwsA(isA<StateError>()),
    );
    expect(await _count('reports'), 3, reason: '정리 실패면 신고를 지우지 않는다(반쯤 지운 상태 0)');
    expect(await store.localDatasetId(), dataset, reason: '공유 dataset 선회전도 하지 않는다');
    expect(await LocalDbService.dbOwner(), '910001');

    var swept = 0;
    LocalDbService.sweepTransferTempCopies = () async {
      expect(await _count('reports'), 3, reason: '정리가 지우기보다 먼저');
      swept++;
    };
    await LocalDbService.wipeReportData('kakao_logout', scopeRoot: '${dir.path}/scope');
    expect(swept, 1);
    expect(await _count('reports'), 0);
  });

  test('session-only logout quarantines unowned data across reopen until explicit adopt', () async {
    final readOwner = LocalDbService.currentKakaoId;
    LocalDbService.currentKakaoId = () async => '910002';
    addTearDown(() => LocalDbService.currentKakaoId = readOwner);
    await LocalDbService.quarantineUnverifiedOwner();
    await LocalDbService.closeDb();
    expect(await LocalDbService.checkOwner('910002'), 'quarantined');
    expect(await LocalDbService.adoptOwnerIfEmpty('910002'), 'quarantined');
    expect(await LocalDbService.dbOwner(), isNull);
    expect(await _count('reports'), 3);
    await LocalDbService.wipeReportData('db_owner_adopt', thenOwner: '910002', scopeRoot: '${dir.path}/scope');
    expect(await LocalDbService.checkOwner('910002'), 'ok');
    expect(await _count('reports'), 0);
    expect(await LocalDbService.checkOwner('910001'), 'mismatch');
  });

  test('session-only logout preserves known owner and prevents another account access', () async {
    await LocalDbService.adoptOwnerIfEmpty('910001');
    await LocalDbService.quarantineUnverifiedOwner();
    await LocalDbService.closeDb();
    expect(await LocalDbService.checkOwner('910002'), 'mismatch');
    expect(await LocalDbService.checkOwner('910001'), 'ok');
    expect(await _count('reports'), 3);
  });

  test('adopt wipes and stamps the new owner', () async {
    final readOwner = LocalDbService.currentKakaoId;
    LocalDbService.currentKakaoId = () async => '910002';
    addTearDown(() => LocalDbService.currentKakaoId = readOwner);
    await LocalDbService.adoptOwnerIfEmpty('910001');
    await LocalDbService.wipeReportData('db_owner_adopt', thenOwner: '910002');
    expect(await _count('reports'), 0);
    expect(await LocalDbService.dbOwner(), '910002');
    expect(await LocalDbService.checkOwner('910002'), 'ok');
  });

  test('a mismatched explicit wipe preserves owner, reports and dataset', () async {
    await LocalDbService.adoptOwnerIfEmpty('910001');
    final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    final dataset = await store.localDatasetId();
    await expectLater(
      LocalDbService.wipeReportData(
        'db_owner_adopt', thenOwner: '910002', scopeRoot: '${dir.path}/scope',
      ),
      throwsA(isA<ForeignDatabaseException>()),
    );
    expect(await store.localDatasetId(), dataset);
    expect(await LocalDbService.dbOwner(), '910001');
    expect(await _count('reports'), 3);
  });

  test('nothing is wiped while sync or map conversion is running', () async {
    await LocalDbService.adoptOwnerIfEmpty('910001');
    final release = Completer<void>();
    final work = LocalDbService.runBackgroundWork(() => release.future);
    try {
      await expectLater(LocalDbService.wipeReportData('kakao_logout'), throwsA(isA<DbBusyException>()));
    } finally {
      release.complete();
      await work;
    }
    expect(await _count('reports'), 3);
    expect(await LocalDbService.dbOwner(), '910001');
  });

  test('work started while the wipe runs waits and writes after it, never into the half-wiped DB', () async {
    await LocalDbService.adoptOwnerIfEmpty('910001');
    final wipe = LocalDbService.wipeReportData('kakao_logout'); // 파일 배타 잠금은 동기 구간에서 걸린다
    var ranAfterWipe = false;
    final work = LocalDbService.runBackgroundWork(() async {
      ranAfterWipe = await _count('reports') == 0;
      await LocalDbService.upsertReport(_report(9), 'traffic', '자동차·교통위반-신호위반');
    });
    await Future.wait([wipe, work]);
    expect(ranAfterWipe, isTrue, reason: '지우는 동안 시작한 작업은 끝날 때까지 기다린다(Codex 검수 P1)');
    expect(await _count('reports'), 1);
  });

  group('import refusal', () {
    setUp(() async => LocalDbService.adoptOwnerIfEmpty('910001'));

    test('a server DB of another account, without an owner, or without a known login is refused before anything changes', () async {
      for (final (owner, current) in [('910002', '910001'), (null, '910001'), ('910001', null)]) {
        LocalDbService.currentKakaoId = () async => current;
        final path = await _serverDb(dir, owner);
        await expectLater(LocalDbService.importFromServerDb(path), throwsA(isA<BackupInputException>()),
            reason: '$owner/$current');
        expect(await _count('reports'), 3);
        expect(await LocalDbService.dbOwner(), '910001');
      }
    });

    test('D178 same-account server DB is refused and keeps existing owner', () async {
      final path = await _serverDb(dir, '910001');
      await expectLater(LocalDbService.importFromServerDb(path), throwsA(isA<BackupInputException>()));
      expect(await _count('reports'), 3);
      expect(await LocalDbService.dbOwner(), '910001');
    });

    test('a mobile backup of another account or without an owner is refused (revert uses the same path)', () async {
      final live = await LocalDbService.getDbPath();
      await LocalDbService.closeDb();
      for (final owner in ['910002', null]) {
        final copy = '${dir.path}/backup_${owner ?? 'none'}.db';
        await File(live).copy(copy);
        final db = await openDatabase(copy, singleInstance: false);
        if (owner == null) {
          await db.delete('sync_meta', where: 'key = ?', whereArgs: [LocalDbService.kakaoMemberMetaKey]);
        } else {
          await db.update('sync_meta', {'value': owner}, where: 'key = ?', whereArgs: [LocalDbService.kakaoMemberMetaKey]);
        }
        await db.close();
        await expectLater(restoreFreshDb(copy), throwsA(isA<ForeignDatabaseException>()),
            reason: '$owner');
        expect(await _count('reports'), 3);
        expect(await LocalDbService.dbOwner(), '910001');
      }
      final same = '${dir.path}/backup_same.db';
      await LocalDbService.closeDb();
      await File(live).copy(same);
      // 로그인한 카카오 계정을 모르면 같은 주인의 백업도 받지 않는다(서버 DB 시험에서 옮긴 경우).
      LocalDbService.currentKakaoId = () async => null;
      await expectLater(restoreFreshDb(same), throwsA(isA<ForeignDatabaseException>()));
      expect(await LocalDbService.dbOwner(), '910001');
      LocalDbService.currentKakaoId = () async => testKakaoId;
      await restoreFreshDb(same);
      expect(await _count('reports'), 3);
      expect(await LocalDbService.dbOwner(), '910001');
    });
  });

  // 티켓 요구(직전 직접 확인 1회분, 개정 묶음, 1회 소모)는 D178 뒤 남은 진입인
  // 앱 백업 복원으로 값 단언한다(예전에는 서버 DB 가져오기로 단언했다).
  group('fresh verify ticket', () {
    setUp(() async => LocalDbService.adoptOwnerIfEmpty('910001'));

    /// 지금 DB(주인 910001, 신고 3건)를 복사해 신고를 [keep]건만 남긴 앱 백업.
    /// 복원되면 신고 수가 [keep]으로 바뀌므로 적용 여부를 값으로 본다.
    Future<String> appBackup(String name, int keep) async {
      final live = await LocalDbService.getDbPath();
      await LocalDbService.closeDb();
      final path = '${dir.path}/$name.db';
      await File(live).copy(path);
      final db = await openDatabase(path, singleInstance: false);
      await db.delete('reports', where: 'ID NOT IN (${List.filled(keep, '?').join(',')})',
          whereArgs: [for (var i = 1; i <= keep; i++) 'm-$i']);
      await db.close();
      return path;
    }

    test('no ticket (verify never called) refuses even with matching owner', () async {
      FlutterSecureStorage.setMockInitialValues({});
      await DirectKakaoOwner.instance.forgetForTest();
      final path = await appBackup('no_ticket', 1);
      await expectLater(
        LocalDbService.replaceFromBackup(path, ticket: null, scopeRoot: '$path.scope'),
        throwsA(
          isA<ForeignDatabaseException>().having(
            (e) => e.toString(),
            'message',
            contains('다시 로그인'),
          ),
        ),
      );
      expect(await _count('reports'), 3);
    });

    test('generation changed after verify refuses until re-verified', () async {
      final path = await appBackup('generation', 1);
      final stale = await freshTicketForTest(path, purpose: ImportPurpose.backupRestore);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('native_config_generation', 1);
      await expectLater(
        LocalDbService.replaceFromBackup(path, ticket: stale, scopeRoot: '$path.scope'),
        throwsA(isA<ForeignDatabaseException>()),
      );
      expect(await _count('reports'), 3);
      final fresh = await freshTicketForTest(path, purpose: ImportPurpose.backupRestore);
      await LocalDbService.replaceFromBackup(path, ticket: fresh, scopeRoot: '$path.scope');
      expect(await _count('reports'), 1);
    });

    test('one success consumes the ticket; a second entry needs a new verify', () async {
      final first = await appBackup('first', 2);
      final second = await appBackup('second', 1);
      final used = await freshTicketForTest(first, purpose: ImportPurpose.backupRestore);
      await LocalDbService.replaceFromBackup(first, ticket: used, scopeRoot: '$first.scope');
      expect(await _count('reports'), 2);
      await expectLater(
        LocalDbService.replaceFromBackup(second, ticket: used, scopeRoot: '$second.scope'),
        throwsA(isA<ForeignDatabaseException>()),
      );
      expect(await _count('reports'), 2);
      final fresh = await freshTicketForTest(second, purpose: ImportPurpose.backupRestore);
      await LocalDbService.replaceFromBackup(second, ticket: fresh, scopeRoot: '$second.scope');
      expect(await _count('reports'), 1);
    });
  });
}
