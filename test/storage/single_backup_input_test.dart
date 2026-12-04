import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../../integration_test/support/restore_gate_data.dart';
import '../../integration_test/support/restore_gate_seed.dart';
import '../../integration_test/support/restore_gate_v264_schema.dart';
import '../support/kakao_owner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory root;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('single-backup-');
    await databaseFactory.setDatabasesPath(root.path);
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() async {
    await LocalDbService.closeDb();
    await root.delete(recursive: true);
  });

  for (final paths in <List<String?>>[
    [],
    [null],
    [''],
    ['missing.db', 'missing.db-wal'],
    ['missing.db', 'missing.db-shm'],
    ['missing.db', 'missing.db-journal'],
    ['a.db', 'b.db'],
    ['a.db', 'notes.txt'],
    ['a.db', null],
  ]) {
    test(
      'cardinality rejects $paths before any path IO or SQLite open',
      () async {
        final before = root.listSync().map((e) => e.path).toList();
        for (final work in [
          () => LocalDbService.validateBackupFiles(paths),
          // 티켓 확인보다 먼저 개수에서 거절된다(티켓 없음이면 다른 오류가 난다).
          () => LocalDbService.replaceFromBackupFiles(paths, ticket: null),
        ]) {
          await expectLater(
            work(),
            throwsA(
              isA<BackupInputException>().having(
                (e) => e.message,
                'message',
                '이 앱에서 만든 백업 파일 하나만 선택해 주세요.',
              ),
            ),
          );
          expect(root.listSync().map((e) => e.path).toList(), before);
        }
      },
    );
  }

  test(
    'D178 v2.6.4 closed WAL main alone preserves every legacy cell through v18->19 restore',
    () async {
      final sourcePath = '${root.path}/old-live.db';
      final source = await openDatabase(sourcePath, singleInstance: false);
      await source.rawQuery('PRAGMA journal_mode=WAL');
      for (final sql in v264PersonalDdl) {
        await source.execute(sql);
      }
      await fillGateDb(source, schemaVersion: 18, withDetailRaw: true);
      await stampOwner(source);
      await source.setVersion(18);
      final before = await snapshotGateDb(source);
      await source.close();
      final backup = '${root.path}/renamed.db';
      await File(
        sourcePath,
      ).copy(backup); // actual historical export shape, no normalization
      final original = await File(backup).readAsBytes();
      expect(original.sublist(18, 20), [2, 2]);
      for (final suffix in ['-wal', '-shm', '-journal']) {
        expect(await File('$backup$suffix').exists(), isFalse);
      }
      final expectedPath = '${root.path}/expected.db';
      await File(backup).copy(expectedPath);
      final expectedDb = await openDatabase(
        expectedPath,
        singleInstance: false,
      );
      await applyGateLegacyExpectation(expectedDb, LocalDbService.dbVersion);
      expect(before.counts()['reports'], greaterThan(0));
      await LocalDbService.validateBackupFiles([backup]);
      await LocalDbService.replaceFromBackupFiles(
        [backup],
        ticket: await freshTicketForTest(
          backup,
          purpose: ImportPurpose.backupRestore,
        ),
        scopeRoot: '${root.path}/scope',
      );
      // 설계된 추가 행(새 세대 + 조건부 면제 근거)만 기대에 명시해 넣고, 나머지는 그대로 대조한다.
      await addDesignedRestoreRebuildRows(
        expectedDb,
        await LocalDbService.db,
        sourceSchema: 18,
      );
      final expected = await snapshotGateDb(expectedDb);
      await expectedDb.close();
      final restored = await snapshotGateDb(await LocalDbService.db);
      expect(diffGateSnapshots(expected, restored), isEmpty);
      expect(await File(backup).readAsBytes(), original);
      expect(await (await LocalDbService.db).getVersion(), 19);
    },
  );
}
