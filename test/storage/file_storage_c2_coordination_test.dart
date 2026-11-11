import '../support/darwin_host_storage.dart';
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/mixin/factory.dart';
import 'package:safetyreport/services/sqlite_connection.dart';
import 'package:safetyreport/services/file_storage.dart';

// Keep the worker closure's context to the path; the test's gates/real database
// factory contain Futures and cannot cross an isolate boundary.
Future<void> _competingExchange(String path) =>
    Isolate.run(() { configureDarwinHostForTest(); return DatabaseStorage.withExchange(path, () async {}); });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String path;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('c2-coordination-');
    path = '${root.path}/standalone_reports.db';
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  test(
    'actual SQLite connection blocks file exchange across independent Dart isolates',
    () async {
      final db = await openAppDatabase(path);
      await db.execute('CREATE TABLE t(v INTEGER)');
      final blocked = await Isolate.run(() async {
  configureDarwinHostForTest();
        try {
          await DatabaseStorage.withExchange(path, () async {});
          return false;
        } on DatabaseStorageBusy {
          return true;
        }
      });
      expect(blocked, isTrue);
      await db.close();
      expect(
        await Isolate.run(
          () { configureDarwinHostForTest(); return DatabaseStorage.withExchange(path, () async => true); },
        ),
        isTrue,
      );
    },
  );
  test(
    'real transaction and actual close ACK precede replacement admission',
    () async {
      final db = await openAppDatabase(path);
      await db.execute('CREATE TABLE t(v INTEGER)');
      final entered = Completer<void>(), finish = Completer<void>();
      final tx = db.transaction((tx) async {
        await tx.insert('t', {'v': 1});
        entered.complete();
        await finish.future;
      });
      await entered.future;
      final closing = db.close();
      await expectLater(
        DatabaseStorage.withExchange(path, () async {}),
        throwsA(isA<DatabaseStorageBusy>()),
      );
      finish.complete();
      await tx;
      await closing;
      expect(
        await DatabaseStorage.withExchange(path, () async => true),
        isTrue,
      );
    },
  );
  test('file exchange refuses its own still-open SQLite handle', () async {
    await DatabaseStorage.withExchange(path, () async {
      final db = await openAppDatabase(path);
      await db.execute('CREATE TABLE t(v INTEGER)');
      await expectLater(
        DatabaseStorage.requireClosedExchange(path),
        throwsA(isA<DatabaseStorageBusy>()),
      );
      await db.close();
      await DatabaseStorage.requireClosedExchange(path);
    });
  });
  test(
    'SQL errors return to the caller error zone and business callbacks keep its scope',
    () async {
      final marker = Object(), value = Object();
      final completed = Completer<void>();
      final uncaught = <Object>[];
      runZonedGuarded(
        () async {
          try {
            await DatabaseStorage.withExchange(path, () async {
              final db = await openAppDatabase(path);
              try {
                await expectLater(
                  db.rawQuery('SELECT * FROM missing_table'),
                  throwsA(isA<DatabaseException>()),
                );
                await db.transaction((tx) async {
                  expect(Zone.current[marker], same(value));
                  await tx.execute('CREATE TABLE t(v INTEGER)');
                  expect(Zone.current[marker], same(value));
                });
              } finally {
                await db.close();
              }
              await DatabaseStorage.requireClosedExchange(path);
            });
            completed.complete();
          } catch (error, stack) {
            completed.completeError(error, stack);
          }
        },
        (error, stack) {
          uncaught.add(error);
        },
        zoneValues: {marker: value},
      );
      await completed.future.timeout(const Duration(seconds: 10));
      expect(uncaught, isEmpty);
    },
  );
  test(
    'exchange waits for an in-flight SQLite open and its actual close ACK',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final closeEntered = Completer<void>(), closeRelease = Completer<void>();
      final port = databaseFactoryFfi as SqfliteInvokeHandler;
      final delayed = buildDatabaseFactory(
        invokeMethod: (method, [args]) async {
          if (method == 'openDatabase') {
            entered.complete();
            await release.future;
          }
          if (method == 'closeDatabase') {
            closeEntered.complete();
            await closeRelease.future;
          }
          return port.invokeMethod<dynamic>(method, args);
        },
      );
      late Future<Database> opening;
      var exchanged = false;
      final exchange =
          DatabaseStorage.withExchange(path, () async {
            opening = DatabaseStorage.open(delayed, path);
            await entered.future;
          }).then((_) {
            exchanged = true;
          });
      await entered.future;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(exchanged, isFalse);
      release.complete();
      await closeEntered.future.timeout(const Duration(seconds: 10));
      expect(exchanged, isFalse);
      await expectLater(
        _competingExchange(path),
        throwsA(isA<DatabaseStorageBusy>()),
      );
      closeRelease.complete();
      await exchange.timeout(const Duration(seconds: 10));
      expect((await opening).isOpen, isFalse);
      expect(
        await DatabaseStorage.withExchange(path, () async => true),
        isTrue,
      );
    },
  );
}
