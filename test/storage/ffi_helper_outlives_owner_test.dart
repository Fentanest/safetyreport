// Reviewer(sol) evidence (gatedb-562c5a31): the sqflite_common_ffi helper isolate keeps the SQLite
// handle and an uncommitted write after its owner isolate exits. Engine detach is therefore not a
// close ACK, and DatabaseBridge must not release the destroyed engine's leases on detach.
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/database.dart';
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/isolate.dart';
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart';

class CapturePort implements SqfliteFfiIsolatePortServer {
  SendPort? port;
  @override
  SendPort? lookupPort() => null;
  @override
  bool registerPort(SendPort p) {
    port = p;
    return true;
  }

  @override
  bool unregisterPort() => true;
}

Future<void> owner(List<Object> args) async {
  final result = args[0] as SendPort;
  final path = args[1] as String;
  final capture = CapturePort();
  final factory = createDatabaseFactoryFfi(isolatePortServer: capture);
  final db = await factory.openDatabase(path);
  await db.execute('CREATE TABLE t(v INTEGER)');
  await db.execute('BEGIN IMMEDIATE');
  await db.execute('INSERT INTO t VALUES(41)');
  result.send([capture.port!, (db as SqfliteDatabase).id!]);
  // Model Flutter root isolate shutdown after the engine's native detach callback.
  Isolate.exit();
}

void main() {
  test(
    'FFI helper still owns an open write transaction after owner isolate exits',
    () async {
      final root = await Directory.systemTemp.createTemp('gatedb-orphan-');
      final ready = ReceivePort(), exited = ReceivePort();
      await Isolate.spawn(owner, [
        ready.sendPort,
        '${root.path}/db.sqlite',
      ], onExit: exited.sendPort);
      final data = await ready.first as List;
      await exited.first;
      final helper = SqfliteIsolate(sendPort: data[0] as SendPort);
      final id = data[1];
      final result = await helper
          .handle(
            FfiMethodCall('query', {
              'id': id,
              'sql': 'SELECT v FROM t',
              'arguments': <Object>[],
            }),
          )
          .timeout(const Duration(seconds: 5));
      // ignore: avoid_print
      print('REPRO owner has exited; helper query result=$result');
      final other = await databaseFactoryFfiNoIsolate.openDatabase(
        '${root.path}/db.sqlite',
        options: OpenDatabaseOptions(singleInstance: false),
      );
      await other.execute('PRAGMA busy_timeout=100');
      for (var i = 0; i < 2; i++) {
        await expectLater(
          other.execute('INSERT INTO t VALUES(99)'),
          throwsA(isA<DatabaseException>()),
        );
        // ignore: avoid_print
        print('REPRO other connection write retry ${i + 1}: still locked');
      }
      await helper.handle(FfiMethodCall('closeDatabase', {'id': id}));
      await other.execute('INSERT INTO t VALUES(99)');
      expect(await other.rawQuery('SELECT v FROM t'), [
        {'v': 99},
      ]);
      await other.close();
      await root.delete(recursive: true);
      ready.close();
      exited.close();
    },
  );
}
