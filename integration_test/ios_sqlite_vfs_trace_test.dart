// Test-only VFS observation/fault wrapper. Not imported by the product app.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;
import 'package:app_file_storage/src/darwin_storage_platform.dart';
import 'package:flutter/foundation.dart' show FlutterError, FlutterErrorDetails;
import 'dart:typed_data';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/sqflite_ffi_impl.dart' as transport;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/isolate_io.dart'
    show srSelfCleanupOnCreatorExit;
import 'package:sqlite3/sqlite3.dart' as sqlite;
// ignore: implementation_imports
import 'package:sqlite3/src/ffi/libsqlite3.g.dart' as native;
import 'package:safetyreport/services/bundled_sqlite.dart';
import 'package:safetyreport/services/darwin_sqlite.dart';
import 'package:safetyreport/services/darwin_sqlite_vfs.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

@Native<
  Int Function(Pointer<native.sqlite3>, Pointer<Utf8>, Int, Pointer<Void>)
>(
  symbol: 'sqlite3_file_control',
  assetId: 'package:sqlite3/src/ffi/libsqlite3.g.dart',
)
external int _fileControl(
  Pointer<native.sqlite3> db,
  Pointer<Utf8> name,
  int op,
  Pointer<Void> argument,
);

typedef _SyncC = Int Function(Pointer<native.sqlite3_file>, Int);
typedef _CloseC = Int Function(Pointer<native.sqlite3_file>);

final class _Trace {
  final events = <Map<String, Object>>[];
  final hooks = <int>{};
  bool failNext = false;
  void attach(sqlite.Database db, int opcode, String role) {
    final file = calloc<Pointer<native.sqlite3_file>>(),
        name = 'main'.toNativeUtf8();
    try {
      final status = _fileControl(db.handle.cast(), name, opcode, file.cast());
      if (status != 0 ||
          file.value == nullptr ||
          file.value.ref.pMethods == nullptr) {
        throw StateError('trace_file_pointer:$opcode:$status');
      }
      final ptr = file.value;
      if (!hooks.add(ptr.address)) return;
      final original = ptr.ref.pMethods,
          copy = calloc<native.sqlite3_io_methods>();
      copy
          .cast<Uint8>()
          .asTypedList(sizeOf<native.sqlite3_io_methods>())
          .setAll(
            0,
            original.cast<Uint8>().asTypedList(
              sizeOf<native.sqlite3_io_methods>(),
            ),
          );
      final sync = original.ref.xSync
          .asFunction<int Function(Pointer<native.sqlite3_file>, int)>();
      final close = original.ref.xClose
          .asFunction<int Function(Pointer<native.sqlite3_file>)>();
      late final NativeCallable<_SyncC> syncCallback;
      late final NativeCallable<_CloseC> closeCallback;
      syncCallback = NativeCallable<_SyncC>.isolateLocal((
        Pointer<native.sqlite3_file> file,
        int flags,
      ) {
        if (failNext) {
          failNext = false;
          events.add({
            'role': role,
            'flags': flags,
            'status': 1034,
            'fault': true,
          });
          return 1034; // SQLITE_IOERR_FSYNC, no fake successful commit
        }
        final result = sync(file, flags);
        events.add({
          'role': role,
          'flags': flags,
          'status': result,
          'fault': false,
        });
        return result;
      }, exceptionalReturn: 1034);
      closeCallback = NativeCallable<_CloseC>.isolateLocal((
        Pointer<native.sqlite3_file> file,
      ) {
        file.ref.pMethods = original;
        final result = close(file);
        scheduleMicrotask(() {
          syncCallback.close();
          closeCallback.close();
          calloc.free(copy);
          hooks.remove(ptr.address);
        });
        return result;
      }, exceptionalReturn: 4106);
      copy.ref.xSync = syncCallback.nativeFunction;
      copy.ref.xClose = closeCallback.nativeFunction;
      ptr.ref.pMethods = copy;
    } finally {
      calloc.free(file);
      calloc.free(name);
    }
  }
}

SqfliteFfiInit _traceInitializer(List<(String, String)> roots, int owner) {
  final initialize = darwinSqliteInitializer(roots, owner);
  return () {
    initialize();
    transport.sqfliteFfiHandler = _TraceHandler(transport.sqfliteFfiHandler);
  };
}

final class _TraceHandler implements transport.SqfliteFfiHandler {
  _TraceHandler(this.delegate);
  final transport.SqfliteFfiHandler delegate;
  @override
  Future<sqlite.Database> openPlatform(Map args) async {
    final db = (await delegate.openPlatform(args)) as sqlite.Database;
    final trace = _Trace();
    trace.attach(db, 7, 'main');
    db.createFunction(
      functionName: 'sr_sync_log',
      argumentCount: const sqlite.AllowedArgumentCount(0),
      function: (_) => jsonEncode(trace.events),
    );
    db.createFunction(
      functionName: 'sr_fail_next_sync',
      argumentCount: const sqlite.AllowedArgumentCount(0),
      function: (_) {
        trace.failNext = true;
        return 1;
      },
    );
    db.createFunction(
      functionName: 'sr_trace_wal',
      argumentCount: const sqlite.AllowedArgumentCount(0),
      function: (_) {
        trace.attach(db, 28, 'wal');
        return 1;
      },
    );
    return db;
  }

  @override
  Future<void> deleteDatabasePlatform(String path) =>
      delegate.deleteDatabasePlatform(path);
  @override
  Future<void> writeDatabaseBytesPlatform(String path, Uint8List bytes) =>
      delegate.writeDatabaseBytesPlatform(path, bytes);
  @override
  Future<Uint8List> readDatabaseBytesPlatform(String path) =>
      delegate.readDatabaseBytesPlatform(path);
  @override
  Future<bool> handleDatabaseExistsPlatform(String path) =>
      delegate.handleDatabaseExistsPlatform(path);
  @override
  String getDatabasesPathPlatform() => delegate.getDatabasesPathPlatform();
  @override
  Future<void> handleOptionsPlatform(Map args) =>
      delegate.handleOptionsPlatform(args);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('failed post-open path check closes VFS file and family', (
    tester,
  ) async {
    final support = await getApplicationSupportDirectory();
    final root = await support.createTemp('vfs-open-race-');
    final canonical = await root.resolveSymbolicLinks();
    final path = '$canonical/race.db';
    final owner = await DatabaseStorage.engineOwner();
    final guard = DarwinSqliteVfs(
      [(canonical, canonical)],
      int.parse('0x$owner'),
      0,
      path,
    );
    final original = guard.base.ref.xOpen;
    final callback =
        NativeCallable<
          Int Function(
            Pointer<native.sqlite3_vfs>,
            Pointer<Char>,
            Pointer<native.sqlite3_file>,
            Int,
            Pointer<Int>,
          )
        >.isolateLocal((
          Pointer<native.sqlite3_vfs> vfs,
          Pointer<Char> name,
          Pointer<native.sqlite3_file> file,
          int flags,
          Pointer<Int> outFlags,
        ) {
          final result = original
              .asFunction<
                int Function(
                  Pointer<native.sqlite3_vfs>,
                  Pointer<Char>,
                  Pointer<native.sqlite3_file>,
                  int,
                  Pointer<Int>,
                )
              >()(vfs, name, file, flags, outFlags);
          if (result == 0) {
            File(path).renameSync('$path.held');
            Link(path).createSync('$path.held');
          }
          return result;
        }, exceptionalReturn: 14);
    final file = calloc<Uint8>(
      guard.vfs.ref.szOsFile,
    ).cast<native.sqlite3_file>();
    final name = path.toNativeUtf8(), outFlags = calloc<Int>();
    try {
      guard.base.ref.xOpen = callback.nativeFunction;
      final result = guard.vfs.ref.xOpen
          .asFunction<
            int Function(
              Pointer<native.sqlite3_vfs>,
              Pointer<Char>,
              Pointer<native.sqlite3_file>,
              int,
              Pointer<Int>,
            )
          >()(guard.vfs, name.cast(), file, 0x106, outFlags);
      expect(result, 14);
      expect(guard.failure, isNotNull);
      expect(file.ref.pMethods, nullptr);
      expect(guard.files, isEmpty);
      expect(guard.families, isEmpty);
    } finally {
      guard.base.ref.xOpen = original;
      guard.close();
      callback.close();
      calloc.free(file);
      calloc.free(name);
      calloc.free(outFlags);
      await root.delete(recursive: true);
    }
    await Future<void>.delayed(Duration.zero);
  });
  testWidgets('drain registration collision reports and blocks admission', (
    tester,
  ) async {
    final owner = await DatabaseStorage.engineOwner();
    final name = 'sr.storage.drain.$owner';
    final existing = IsolateNameServer.lookupPortByName(name);
    final port = ReceivePort();
    if (existing == null) {
      expect(IsolateNameServer.registerPortWithName(port.sendPort, name), true);
    }
    final failures = <FlutterErrorDetails>[];
    final previous = FlutterError.onError;
    FlutterError.onError = failures.add;
    try {
      final platform = DarwinStoragePlatform();
      platform.listen((_) async {});
      await expectLater(platform.admitted(() async => true), throwsStateError);
      expect(failures, hasLength(1));
      expect(
        failures.single.exception.toString(),
        contains('database_drain_registration'),
      );
      expect(
        IsolateNameServer.lookupPortByName(name),
        existing ?? port.sendPort,
      );
    } finally {
      FlutterError.onError = previous;
      if (existing == null) IsolateNameServer.removePortNameMapping(name);
      port.close();
    }
  });
  testWidgets('bundled Darwin VFS FULL sync trace and injected fsync failure', (
    tester,
  ) async {
    expect(Platform.isIOS, true);
    final owner = await DatabaseStorage.engineOwner();
    final documents = await databaseFactorySqflitePlugin.getDatabasesPath();
    final support = await getApplicationSupportDirectory(),
        temporary = await getTemporaryDirectory();
    final roots = <(String, String)>[];
    for (final dir in [Directory(documents), support, temporary]) {
      roots.add((dir.path, await dir.resolveSymbolicLinks()));
    }
    srSelfCleanupOnCreatorExit = true;
    OrphanDbRecovery.configureDarwinCoordinator();
    await BundledSqlite.install(
      platformFactory: databaseFactorySqflitePlugin,
      bundledFactory: createDatabaseFactoryFfi(
        ffiInit: _traceInitializer(roots, int.parse('0x$owner')),
        isolatePortServer: OwnerHelperPortServer(owner!),
      ),
    );
    final root = await support.createTemp('vfs-trace-'),
        path = '${root.path}/trace.db';
    Database? db;
    try {
      db = await openAppDatabase(
        path,
        version: 1,
        singleInstance: false,
        onConfigure: (db) async {
          await db.rawQuery('PRAGMA journal_mode=DELETE');
        },
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE proof(id INTEGER PRIMARY KEY,value TEXT)',
          );
        },
      );
      await db.rawInsert('INSERT INTO proof VALUES(1,?)', ['durable 한글']);
      var events =
          jsonDecode(
                (await db.rawQuery(
                      'SELECT sr_sync_log()',
                    )).single.values.single!
                    as String,
              )
              as List;
      expect(
        events.any(
          (dynamic e) =>
              e['role'] == 'main' &&
              (e['flags'] as int) & 15 == 3 &&
              e['status'] == 0,
        ),
        true,
      );
      await db.rawQuery('PRAGMA journal_mode=WAL');
      await db.rawInsert('INSERT INTO proof VALUES(2,?)', ['WAL']);
      await db.rawQuery('SELECT sr_trace_wal()');
      await db.rawInsert('INSERT INTO proof VALUES(3,?)', ['WAL FULL']);
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
      events =
          jsonDecode(
                (await db.rawQuery(
                      'SELECT sr_sync_log()',
                    )).single.values.single!
                    as String,
              )
              as List;
      expect(
        events.any(
          (dynamic e) =>
              e['role'] == 'wal' &&
              (e['flags'] as int) & 15 == 3 &&
              e['status'] == 0,
        ),
        true,
      );
      await db.rawQuery('SELECT sr_fail_next_sync()');
      await expectLater(
        db.rawInsert('INSERT INTO proof VALUES(4,?)', ['must not ACK']),
        throwsA(isA<DatabaseException>()),
      );
      events =
          jsonDecode(
                (await db.rawQuery(
                      'SELECT sr_sync_log()',
                    )).single.values.single!
                    as String,
              )
              as List;
      expect(
        events.any((dynamic e) => e['fault'] == true && e['status'] == 1034),
        true,
      );
      await db.close();
      db = null;
      db = await openAppDatabase(path, singleInstance: false);
      expect(
        (await db.rawQuery('PRAGMA integrity_check')).single.values.single,
        'ok',
      );
      expect(
        (await db.rawQuery('SELECT count(*) FROM proof')).single.values.single,
        3,
      );
      // A failed close handler must report the error without poisoning this
      // engine. Keep its live connection until the next successful drain.
      final previousHandler = DatabaseStorage.onDrain;
      final previousError = FlutterError.onError;
      final errors = <FlutterErrorDetails>[];
      final failed = Completer<void>(), closed = Completer<void>();
      var attempts = 0;
      final drainPath = (await DatabaseStorage.resolve(path)).path;
      final drainPaths = <String>[];
      FlutterError.onError = (details) {
        errors.add(details);
        if (!failed.isCompleted) failed.complete();
      };
      DatabaseStorage.onDrain = (requested) async {
        drainPaths.add(requested);
        attempts++;
        if (attempts == 1) throw StateError('injected_close_handler');
        await db!.close();
        db = null;
        closed.complete();
      };
      try {
        final drain = IsolateNameServer.lookupPortByName(
          'sr.storage.drain.$owner',
        )!;
        drain.send((await DatabaseStorage.resolve(path)).path);
        await failed.future;
        expect(errors, hasLength(1));
        expect(
          errors.single.exception.toString(),
          contains('injected_close_handler'),
        );
        await db!.rawInsert('INSERT INTO proof VALUES(4,?)', [
          'recovered same engine',
        ]);
        drain.send((await DatabaseStorage.resolve(path)).path);
        await closed.future;
        // Exchange can only finish after the original connection's leases and
        // actual SQLite handles have closed; no restart/detach releases them.
        await DatabaseStorage.withExchange(path, () async {});
        db = await openAppDatabase(path, singleInstance: false);
        expect(
          (await db!.rawQuery('PRAGMA integrity_check')).single.values.single,
          'ok',
        );
        expect(
          (await db!.rawQuery(
            'SELECT count(*) FROM proof',
          )).single.values.single,
          4,
        );
        expect(attempts, 2);
        expect(drainPaths, [drainPath, drainPath]);
      } finally {
        DatabaseStorage.onDrain = previousHandler;
        FlutterError.onError = previousError;
      }
    } finally {
      await db?.close();
      await root.delete(recursive: true);
    }
  });
}
