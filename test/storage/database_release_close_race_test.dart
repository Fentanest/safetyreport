// ignore_for_file: implementation_imports, depend_on_referenced_packages
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common/src/mixin/factory.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/b2_gate_support.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  late Directory root;
  late String path;
  late NativeLedger ledger;
  late SqfliteInvokeHandler transport;
  late Completer<void> rawClose;
  late Completer<void> sqlEntered;
  late Completer<void> finishSql;
  late Completer<void> writeEntered;
  late Completer<void> finishWrite;
  late Completer<void> releaseEntered;
  late Completer<void> finishRelease;
  late String connection;
  late Map<String, Object?> handle;
  String? pauseSql;
  var pauseWrite = false;
  var pauseRelease = false;
  var earlyReleases = 0, invalidWrites = 0, writes = 0, closeCalls = 0;
  var failConnectionRelease = 0;

  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('db-release-close-');
    addTearDown(() => root.delete(recursive: true));
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(root.path);
    path = await LocalDbService.getDbPath();
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, 'owner');
    await LocalDbService.closeDb();

    ledger = NativeLedger()..attached.add('foreground');
    rawClose = Completer<void>();
    sqlEntered = Completer<void>();
    finishSql = Completer<void>();
    writeEntered = Completer<void>();
    finishWrite = Completer<void>();
    releaseEntered = Completer<void>();
    finishRelease = Completer<void>();
    pauseSql = null;
    pauseWrite = false;
    pauseRelease = false;
    earlyReleases = invalidWrites = writes = closeCalls = 0;
    failConnectionRelease = 0;
    DatabaseStorage.debugNativeBridge = true;
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
      final args = call.arguments as Map;
      final token = args['token'] as String?;
      final PlatformException busy = PlatformException(code: 'DATABASE_BUSY');
      switch (call.method) {
        case 'dbResolve':
          return {'path': args['path'], 'family': args['path']};
        case 'dbConnect':
          return ledger.add('foreground', path, 'connection');
        case 'dbCheck':
          if (!ledger.leases.containsKey(token)) throw StateError('dbCheck');
          return null;
        case 'dbWrite':
          if (ledger.leases[token]?.kind != 'connection') {
            invalidWrites++;
            throw PlatformException(code: 'FILE_STORAGE');
          }
          writes++;
          final write = ledger.add('foreground', path, 'write', parent: token);
          if (pauseWrite) {
            pauseWrite = false;
            writeEntered.complete();
            await finishWrite.future;
          }
          return write;
        case 'dbTag':
          return null;
        case 'dbRelease':
          if (pauseRelease && ledger.leases[token]?.parent == connection) {
            pauseRelease = false;
            releaseEntered.complete();
            await finishRelease.future;
          }
          if (ledger.leases.values.any((lease) => lease.parent == token)) {
            earlyReleases++;
            throw PlatformException(code: 'FILE_STORAGE');
          }
          if (ledger.leases[token]?.kind == 'connection' &&
              failConnectionRelease > 0) {
            failConnectionRelease--;
            throw PlatformException(code: 'FILE_STORAGE');
          }
          ledger.release(token!);
          return null;
        case 'dbDrain':
          return ledger.add('foreground', path, 'drain');
        case 'dbExchange':
          if (ledger.leases.values.any((lease) => lease.kind == 'connection')) {
            throw busy;
          }
          return ledger.add('foreground', path, 'exchange', parent: token);
        default:
          throw StateError(call.method);
      }
    });

    final ffi = databaseFactoryFfi as SqfliteInvokeHandler;
    final delayed = buildDatabaseFactory(
      invokeMethod: (method, [arguments]) async {
        final result = await ffi.invokeMethod<dynamic>(method, arguments);
        if (method == pauseSql) {
          pauseSql = null;
          sqlEntered.complete();
          await finishSql.future;
        }
        if (method == 'closeDatabase') {
          closeCalls++;
          if (!rawClose.isCompleted) rawClose.complete();
        }
        return result;
      },
    );
    databaseFactory = DatabaseStorage.decorateFactory(delayed, (coordinated) {
      transport = coordinated as SqfliteInvokeHandler;
      return coordinated;
    });
    await databaseFactory.setDatabasesPath(root.path);
    final db = await LocalDbService.db as SqfliteDatabase;
    expect(db.path, path);
    handle = {'id': db.id};
    connection = ledger.leases.keys.single;
    addTearDown(() async {
      if (!finishSql.isCompleted) finishSql.complete();
      if (!finishWrite.isCompleted) finishWrite.complete();
      if (!finishRelease.isCompleted) finishRelease.complete();
      await LocalDbService.closeDb();
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
      DatabaseStorage.debugNativeBridge = false;
      databaseFactory = databaseFactoryFfi;
    });
  });

  for (final method in ['query', 'insert']) {
    test(
      'local exchange joins the in-flight $method and closes once',
      () async {
        pauseSql = method;
        final operation = method == 'query'
            ? LocalDbService.dbOwner().then((owner) => expect(owner, 'owner'))
            : LocalDbService.setMeta('changed', 'committed');
        await sqlEntered.future;
        expect(
          ledger.leases.values.where((lease) => lease.parent == connection),
          hasLength(1),
        );

        var entered = false;
        final exchange = LocalDbService.withStorageExchange(path, () async {
          entered = true;
          expect(ledger.leases.containsKey(connection), isFalse);
        }, waitForDrain: false);
        await Future.any([rawClose.future, exchange]);
        expect(rawClose.isCompleted, isTrue);
        final duplicate = transport.invokeMethod<dynamic>(
          'closeDatabase',
          handle,
        );
        final writesBeforeLateCall = writes;
        await expectLater(
          transport.invokeMethod<dynamic>('query', {
            ...handle,
            'sql': 'SELECT 1',
          }),
          throwsA(isA<DatabaseStorageBusy>()),
        );
        expect(entered, isFalse);
        expect(earlyReleases, 0);
        expect(writes, writesBeforeLateCall);

        pauseRelease = true;
        finishSql.complete();
        await releaseEntered.future;
        expect(entered, isFalse);
        expect(ledger.leases.containsKey(connection), isTrue);
        expect(earlyReleases, 0);
        finishRelease.complete();
        await operation;
        await duplicate;
        await exchange;
        expect(closeCalls, 1);
        expect(earlyReleases, 0);
        expect(invalidWrites, 0);
        expect(ledger.leases, isEmpty);
        await expectLater(
          transport.invokeMethod<dynamic>('query', {
            ...handle,
            'sql': 'SELECT 1',
          }),
          throwsA(isA<DatabaseException>()),
        );
        expect(writes, writesBeforeLateCall);
        expect(
          await LocalDbService.withStorageExchange(path, () async => true),
          isTrue,
        );
        if (method == 'insert') {
          expect(await LocalDbService.getMeta('changed'), 'committed');
        }
      },
    );
  }

  test(
    'close waits for dbWrite admission and retires its unused guard',
    () async {
      pauseWrite = true;
      final query = expectLater(
        LocalDbService.dbOwner(),
        throwsA(isA<DatabaseStorageBusy>()),
      );
      await writeEntered.future;
      final closing = LocalDbService.closeDb();
      await rawClose.future;
      expect(ledger.leases.containsKey(connection), isTrue);
      finishWrite.complete();
      await query;
      await closing;
      expect(earlyReleases, 0);
      expect(invalidWrites, 0);
      expect(ledger.leases, isEmpty);
      for (final wait in [false, true]) {
        await DatabaseStorage.withExchange(
          path,
          () async {},
          waitForDrain: wait,
        );
        expect(ledger.leases, isEmpty);
      }
    },
  );

  test(
    'next exchange resumes release after sqflite forgets the handle',
    () async {
      failConnectionRelease = 2;
      await LocalDbService.closeDb();
      expect(ledger.leases.containsKey(connection), isTrue);
      expect(closeCalls, 1);
      await DatabaseStorage.withExchange(path, () async {
        expect(ledger.leases.containsKey(connection), isFalse);
      }, waitForDrain: false);
      expect(ledger.leases, isEmpty);
      expect(closeCalls, 1);
      expect(ledger.releases[connection], 1);
    },
  );

  test(
    'a lock-holding exchange leaves orphan reclaim to an unlocked attempt',
    () async {
      final original = DatabaseStorage.reclaimOrphans;
      addTearDown(() => DatabaseStorage.reclaimOrphans = original);
      final orphan = ledger.add('detached', path, 'connection');
      var reclaimCalls = 0;
      DatabaseStorage.reclaimOrphans = (family) async {
        expect(family, path);
        reclaimCalls++;
        ledger.release(orphan);
        return true;
      };
      await expectLater(
        LocalDbService.withStorageExchange(
          path,
          () async {},
          waitForDrain: false,
        ),
        throwsA(isA<DatabaseStorageBusy>()),
      );
      expect(reclaimCalls, 0);
      expect(ledger.leases.keys, [orphan]);
      await LocalDbService.withStorageExchange(path, () async {});
      expect(reclaimCalls, 1);
      expect(ledger.leases, isEmpty);
    },
  );
}
