import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/duplicate_projection_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sqlite_connection.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
// The public logger API observes the pinned sqflite implementation in this test.
// ignore: depend_on_referenced_packages
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../tool/large_data_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr-same-isolate-lock-');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() async {
    databaseFactory = databaseFactoryFfi;
    await LocalDbService.closeDb();
    await dir.delete(recursive: true);
  });

  for (final exclusive in <bool?>[null, false]) {
    test(
      'second FFI handle blocks queued COMMIT (exclusive=$exclusive)',
      () async {
        // Both handles must be opened before the holder starts. They share one
        // FFI worker; a separate Dart isolate would test a different failure.
        const budgetMs = 200;
        final path = '${dir.path}/race.db';
        final holder = await openAppDatabase(path, busyTimeoutMs: budgetMs);
        await holder.rawQuery('PRAGMA journal_mode=WAL');
        final contender = await openAppDatabase(
          path,
          singleInstance: false,
          busyTimeoutMs: budgetMs,
        );
        final acquired = Completer<void>();
        final release = Completer<void>();
        final commitQueued = Completer<void>();
        Future<void>? holding;
        try {
          await holder.execute('CREATE TABLE data(id INTEGER PRIMARY KEY)');
          holding = holder.transaction((tx) async {
            await tx.insert('data', {'id': 1});
            acquired.complete();
            await release.future;
            commitQueued.complete();
          });
          await acquired.future;
          final timer = Stopwatch()..start();
          final attempting = contender.transaction((tx) async {
            await tx.insert('data', {'id': 2});
          }, exclusive: exclusive);
          // Install the error handler before yielding to either connection.
          final outcome = expectLater(
            attempting,
            throwsA(
              isA<DatabaseException>()
                  .having((e) => e.getResultCode(), 'SQLite result code', 5)
                  .having(
                    (e) => '$e',
                    'statement',
                    contains('BEGIN IMMEDIATE'),
                  ),
            ),
          );
          // The begin request is already enqueued. Release A without a timer or
          // arbitrary sleep: its COMMIT cannot execute until B's busy wait ends.
          release.complete();
          await commitQueued.future;
          await outcome;
          expect(
            timer.elapsedMilliseconds,
            greaterThanOrEqualTo(budgetMs - 20),
          );
          await holding;
          expect(await holder.query('data'), [
            {'id': 1},
          ]);
          // Failure is bounded and does not poison the handles or lose A's data.
          await contender.insert('data', {'id': 2});
          expect(await holder.query('data', orderBy: 'id'), [
            {'id': 1},
            {'id': 2},
          ]);
          expect(
            (await holder.rawQuery(
              'PRAGMA integrity_check',
            )).single.values.single,
            'ok',
          );
        } finally {
          if (!release.isCompleted) release.complete();
          await holding;
          await contender.close();
          await holder.close();
        }
      },
    );
  }

  test(
    'shared FFI handle serializes overlapping transactions without busy',
    () async {
      final db = await openAppDatabase('${dir.path}/shared.db');
      final acquired = Completer<void>();
      final release = Completer<void>();
      Future<void>? holding;
      try {
        await db.execute('CREATE TABLE data(id INTEGER PRIMARY KEY)');
        holding = db.transaction((tx) async {
          await tx.insert('data', {'id': 1});
          acquired.complete();
          await release.future;
        });
        await acquired.future;
        var contenderEntered = false;
        final attempting = db.transaction((tx) async {
          contenderEntered = true;
          await tx.insert('data', {'id': 2});
        }, exclusive: false);
        expect(contenderEntered, isFalse);
        release.complete();
        await Future.wait([holding, attempting]);
        expect(contenderEntered, isTrue);
        expect(await db.query('data', orderBy: 'id'), [
          {'id': 1},
          {'id': 2},
        ]);
      } finally {
        if (!release.isCompleted) release.complete();
        await holding;
        await db.close();
      }
    },
  );

  test(
    'duplicate rebuild does not open a second writable source handle',
    () async {
      final db = await LocalDbService.db;
      await seedLargeDataFixture(db, 12, giantRawGroups: true);
      final independentWritablePaths = <String>[];
      // Public API, pinned by pubspec.lock; observe opens without faking SQL.
      databaseFactory = DatabaseStorage.decorateFactory(
        databaseFactoryFfi,
        // ignore: experimental_member_use
        (coordinated) => SqfliteDatabaseFactoryLogger(
          coordinated,
          options: SqfliteLoggerOptions(
            log: (event) {
              if (event is SqfliteLoggerDatabaseOpenEvent &&
                  event.options?.singleInstance == false &&
                  event.options?.readOnly != true) {
                independentWritablePaths.add(event.path!);
              }
            },
          ),
        ),
      );
      final result = await DuplicateProjectionService.refreshDuplicateGroups(
        db,
      );
      // Row zero has a unique giant raw; the other eleven form one group.
      expect(result['member_count'], 11);
      expect(
        independentWritablePaths.where((path) => path == db.path),
        isEmpty,
        reason: 'same-file FFI handles can block the shared connection COMMIT',
      );
      expect(
        (await db.rawQuery('PRAGMA integrity_check')).single.values.single,
        'ok',
      );
    },
  );
}
