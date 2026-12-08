// CommunityStore.open: a failed rollback close must not replace the original
// migration/initialization failure. The store reports both failures, keeps the
// original stack as the main one and tells the caller the database is still open.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'temp_store_cleanup.dart' show FaultyFactory;

void main() {
  sqfliteFfiInit();

  late Directory dir;
  late String path;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('community_open_failure_');
    path = '${dir.path}/community.db';
  });

  /// Closes the real handle (the injected first close failure is already spent)
  /// and removes the temporary directory. Safe to call more than once.
  Future<void> cleanup(List<FaultyFactory> factories) async {
    for (final factory in factories) {
      for (final db in factory.opened) {
        try {
          if (db.isOpen) await db.real.close();
        } catch (_) {}
      }
    }
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } catch (_) {}
  }

  test(
    'migration failure plus rollback close failure keeps both causes and the live DB',
    () async {
      final migrationError = const FormatException(
        'injected migration failure',
      );
      final closeError = StateError('injected rollback close failure');
      final factory = FaultyFactory(
        migrationError: migrationError,
        firstCloseError: closeError,
      );
      addTearDown(() => cleanup([factory]));

      Object? caught;
      StackTrace? caughtStack;
      try {
        await CommunityStore.open(
          path: path,
          scopeRoot: '$path.scope',
          factory: factory,
        );
      } catch (error, stack) {
        caught = error;
        caughtStack = stack;
      }

      final db = factory.opened.single;
      expect(caught, isA<CommunityStoreOpenFailure>());
      final failure = caught as CommunityStoreOpenFailure;

      // 1. The migration failure is first, the rollback close failure second.
      expect(failure.errors, [same(migrationError), same(closeError)]);

      // 2. The original failure and its stack survive, including the stack the
      // caller sees.
      expect(failure.error, same(migrationError));
      expect(failure.stackTrace.toString(), contains('FaultyDatabase.execute'));
      expect(caughtStack.toString(), failure.stackTrace.toString());

      // 3. The close failure keeps its own, different stack.
      expect(failure.closeError, same(closeError));
      expect(
        failure.closeStackTrace.toString(),
        contains('FaultyDatabase.close'),
      );
      expect(
        failure.stackTrace.toString(),
        isNot(failure.closeStackTrace.toString()),
      );

      // 4. The store never treats the failed close as cleanup and the cache is
      // already empty, so closeForTest does not rethrow the failed open.
      expect(failure.dbStillOpen, isTrue);
      expect(db.isOpen, isTrue);
      await expectLater(CommunityStore.closeForTest(path), completes);

      await cleanup([factory]);
      expect(dir.existsSync(), isFalse);
    },
  );

  test(
    'migration failure with a successful rollback rethrows the original error unwrapped',
    () async {
      final migrationError = const FormatException(
        'injected migration failure',
      );
      final factory = FaultyFactory(migrationError: migrationError);
      addTearDown(() => cleanup([factory]));

      Object? caught;
      StackTrace? caughtStack;
      try {
        await CommunityStore.open(
          path: path,
          scopeRoot: '$path.scope',
          factory: factory,
        );
      } catch (error, stack) {
        caught = error;
        caughtStack = stack;
      }

      final db = factory.opened.single;
      expect(caught, isNot(isA<CommunityStoreOpenFailure>()));
      expect(caught, same(migrationError));
      expect(caughtStack.toString(), contains('FaultyDatabase.execute'));
      expect(db.isOpen, isFalse);
      await expectLater(CommunityStore.closeForTest(path), completes);

      await cleanup([factory]);
      expect(dir.existsSync(), isFalse);
    },
  );
}
