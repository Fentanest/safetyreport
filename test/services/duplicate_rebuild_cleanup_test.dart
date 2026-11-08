import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/duplicate_projection_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../tool/large_data_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Database db;
  void Function(SqfliteLoggerEvent)? observe;

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('sr-cleanup-');
    await databaseFactoryFfi.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    // Observe real SQL completions, including failure immediately after native
    // ATTACH. This covers the uncertainty of a success flag not being set.
    databaseFactory = DatabaseStorage.decorateFactory(
      databaseFactoryFfi,
      // ignore: experimental_member_use
      (coordinated) => SqfliteDatabaseFactoryLogger(
        coordinated,
        options: SqfliteLoggerOptions(log: (e) => observe?.call(e)),
      ),
    );
    db = await LocalDbService.db;
    await seedLargeDataFixture(db, 12, giantRawGroups: true);
    await DuplicateProjectionService.refreshDuplicateGroups(db);
    final group = (await db.query('duplicate_group')).single;
    await DuplicateProjectionService.updateDuplicateGroup(
      db,
      group['group_id'] as String,
      representativeId: 'fixture-000000001',
      representativeMode: 'manual',
      duplicateStatus: 'not_duplicate',
      note: '수동 판단 보존',
    );
    await db.execute('CREATE TEMP TABLE sr_dup_unrelated(value TEXT)');
    await db.execute('CREATE TABLE sr_dup_rank(value TEXT)');
    await db.insert('sr_dup_rank', {'value': 'persistent table preserved'});
    await db.execute('ATTACH DATABASE ? AS unrelated', [
      '${dir.path}/other.db',
    ]);
  });
  tearDown(() async {
    observe = null;
    await LocalDbService.closeDb();
    databaseFactory = databaseFactoryFfi;
    await dir.delete(recursive: true);
  });

  Future<void> clean() async {
    expect(db.isOpen, isTrue);
    expect(
      await db.rawQuery(
        "SELECT name FROM sqlite_temp_master WHERE name LIKE 'sr_dup_%' AND name <> 'sr_dup_unrelated'",
      ),
      isEmpty,
    );
    final aliases = (await db.rawQuery(
      'PRAGMA database_list',
    )).map((e) => e['name']);
    expect(aliases, isNot(contains('sr_dup_output')));
    expect(aliases, contains('unrelated'));
    expect(await db.query('main.sr_dup_rank'), [
      {'value': 'persistent table preserved'},
    ]);
    expect(
      await db.rawQuery(
        "SELECT name FROM sqlite_temp_master WHERE name='sr_dup_unrelated'",
      ),
      hasLength(1),
    );
    expect(
      (await db.rawQuery('PRAGMA integrity_check')).single.values.single,
      'ok',
    );
  }

  Future<List<Object?>> projection() async => [
    await db.query('duplicate_group', orderBy: 'group_id'),
    await db.query('duplicate_member', orderBy: 'group_id,report_id'),
    await db.query('duplicate_decision', orderBy: 'group_id'),
  ];

  for (final sql in [
    'CREATE TEMP TABLE sr_dup_fields',
    'ATTACH DATABASE ? AS sr_dup_output',
    'CREATE TABLE sr_dup_output.groups',
  ]) {
    test(
      'failure after $sql cleans owned resources and preserves decisions',
      () async {
        final before = await projection();
        final failure = StateError('primary staging failure');
        var fired = false;
        String? path;
        observe = (e) {
          if (e is! SqfliteLoggerSqlEvent) return;
          if (e.sql == 'ATTACH DATABASE ? AS sr_dup_output') {
            path = (e.arguments as List).single as String;
          }
          if (!fired && e.sql.startsWith(sql)) {
            fired = true;
            throw failure;
          }
        };
        await expectLater(
          DuplicateProjectionService.refreshDuplicateGroups(db),
          throwsA(same(failure)),
        );
        observe = null;
        expect(fired, isTrue);
        expect(await projection(), before);
        await clean();
        if (path != null) {
          expect(await Directory(File(path!).parent.path).exists(), isFalse);
        }
        await DuplicateProjectionService.refreshDuplicateGroups(db);
        expect((await db.query('duplicate_group')).single['note'], '수동 판단 보존');
        await clean();
      },
    );
  }

  test(
    'cleanup failure does not mask first failure and next run recovers',
    () async {
      final failure = StateError('original');
      var failed = false;
      var cleanupFailed = false;
      observe = (e) {
        if (e is! SqfliteLoggerSqlEvent) return;
        if (!failed && e.sql.startsWith('CREATE TEMP TABLE sr_dup_fields')) {
          failed = true;
          throw failure;
        }
        if (failed &&
            !cleanupFailed &&
            e.sql == 'DROP TABLE IF EXISTS temp.sr_dup_rank') {
          cleanupFailed = true;
          throw StateError('cleanup');
        }
      };
      final before = await projection();
      await expectLater(
        DuplicateProjectionService.refreshDuplicateGroups(db),
        throwsA(same(failure)),
      );
      observe = null;
      expect(cleanupFailed, isTrue);
      expect(await projection(), before);
      await DuplicateProjectionService.refreshDuplicateGroups(db);
      await clean();
    },
  );

  test('publish rollback preserves old projection, retry succeeds', () async {
    final before = await projection();
    await db.execute(
      "CREATE TEMP TRIGGER fail_publish BEFORE INSERT ON main.duplicate_group BEGIN SELECT RAISE(ABORT, 'injected publish'); END",
    );
    await expectLater(
      DuplicateProjectionService.refreshDuplicateGroups(db),
      throwsA(isA<DatabaseException>()),
    );
    expect(await projection(), before);
    await clean();
    await db.execute('DROP TRIGGER temp.fail_publish');
    await DuplicateProjectionService.refreshDuplicateGroups(db);
    await clean();
  });

  test(
    'DETACH caller failure is recovered without closing shared handle',
    () async {
      var fired = false;
      String? path;
      observe = (e) {
        if (e is! SqfliteLoggerSqlEvent) return;
        if (e.sql == 'ATTACH DATABASE ? AS sr_dup_output') {
          path = (e.arguments as List).single as String;
        }
        if (!fired && e.sql == 'DETACH DATABASE sr_dup_output') {
          fired = true;
          throw StateError('detach completion');
        }
      };
      await expectLater(
        DuplicateProjectionService.refreshDuplicateGroups(db),
        throwsStateError,
      );
      observe = null;
      expect(fired, isTrue);
      await clean();
      expect(await File(path!).parent.exists(), isFalse);
      await DuplicateProjectionService.refreshDuplicateGroups(db);
      await clean();
    },
  );
  test(
    'three invalidated revisions preserve projection then retry cleanly',
    () async {
      final before = await projection();
      var attempts = 0;
      final edits = <Future<void>>[];
      observe = (e) {
        if (e is SqfliteLoggerSqlEvent &&
            e.sql.startsWith('CREATE TEMP TABLE sr_dup_new_members')) {
          attempts++;
          edits.add(
            db
                .update(
                  'reports',
                  {'신고내용': 'revision $attempts'},
                  where: 'ID=?',
                  whereArgs: ['fixture-000000001'],
                )
                .then((_) {}),
          );
        }
      };
      await expectLater(
        DuplicateProjectionService.refreshDuplicateGroups(db),
        throwsStateError,
      );
      await Future.wait(edits);
      observe = null;
      expect(attempts, 3);
      expect(await projection(), before);
      await clean();
      await DuplicateProjectionService.refreshDuplicateGroups(db);
      await clean();
    },
  );

  test('concurrent rebuild calls serialize complete TEMP lifetimes', () async {
    final results = await Future.wait([
      DuplicateProjectionService.refreshDuplicateGroups(db),
      DuplicateProjectionService.refreshDuplicateGroups(db, trackChanges: true),
    ]);
    expect(results.map((r) => r['member_count']), everyElement(11));
    expect((await db.query('duplicate_group')).single['note'], '수동 판단 보존');
    await clean();
  });
}
