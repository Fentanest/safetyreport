// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2 gate item 11 (Reviewer(sol) b24 재검수 296f72f4, Astra 7절 11): late work of an ended engine after a real
// exchange (new inode) and new WAL writes.
//
// Why it matters: SQLite deletes "<db>-wal" BY NAME when a connection that was the last one closes, so an old
// connection closed after the file was replaced could take the new file's WAL with it. The design therefore
// admits the exchange only after every handle, open reservation and raw worker of the ended engine is
// proven (the reclaim), and a late request to that engine's helper afterwards must change nothing.
//
// Real files and real helpers; the native ledger is modelled ([NativeLedger]). Ended engine X (self-cleanup
// off: its helper stays alive with what it holds) leaves an open handle, an open reservation and a registered
// raw worker. After the reclaim proved them, the DB is replaced by another file (new inode), a new connection
// writes into the new WAL; then X's helper gets the late requests: SQL on the old handle, an open with the
// old reservation, the old worker's start, and another close of the family. The new DB/WAL/SHM bytes must
// not change, and the values and integrity must be exactly the new file's.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart'
    show SqfliteIsolate, srSelfCleanupOnCreatorExit;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/orphan_db_recovery.dart';

import 'support/b2_gate_support.dart';

Map<String, Object?> _neverRuns(Object? a) => {
  'rows': <Object>[],
  'closed': true,
};

Future<void> _ended(List<Object?> a) async {
  final report = a[0] as SendPort,
      ledger = a[1] as SendPort,
      path = a[2] as String;
  Future<Object?> native(List<Object?> call) async {
    final reply = ReceivePort();
    ledger.send(['b2g-old', call, reply.sendPort]);
    final r = await reply.first as List;
    reply.close();
    if (r[0] == 'error') throw StateError(r[1] as String);
    return r[1];
  }

  srSelfCleanupOnCreatorExit =
      false; // P9 helper: stays alive with what it holds
  final f = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer('b2g-old'),
  );
  final port = (await OwnerHelperPortServer.ensureCurrent(f, path))!;
  final helper = SqfliteIsolate(sendPort: port);
  final host =
      (await helper.handle(const FfiMethodCall('srHost')) as Map)['hostId']
          as String;
  final db = await f.openDatabase(
    path,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  final id = (db as SqfliteDatabase).id!;
  await native(['add', path, 'connection', 'handle:$host:$id', null]);
  await db.execute('BEGIN IMMEDIATE');
  await db.insert('t', {'v': -1}); // never committed
  final rid =
      (await helper.handle(FfiMethodCall('srOpenReserve', {'path': path}))
              as Map)['reservation']
          as int;
  await native(['add', path, 'connection', 'pending:$host:$rid', null]);
  final worker =
      (await helper.handle(const FfiMethodCall('srRawRegister'))
              as Map)['workerId']
          as int;
  await native(['add', path, 'connection', 'activity:$host:$worker', null]);
  report.send([host, id, rid, worker]);
  Isolate.exit();
}

String _sha(String path) => File(path).existsSync()
    ? sha256.convert(File(path).readAsBytesSync()).toString()
    : 'absent';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('11: after the reclaim proved the ended engine\'s work, a real exchange (new inode) and new WAL writes, '
      'its late requests change nothing in the new DB, WAL or SHM', () async {
    final root = await Directory.systemTemp.createTemp('b2g-late-');
    addTearDown(() => root.delete(recursive: true));
    final dir = root.path, path = '$dir/standalone_reports.db';
    final old = sqlite.sqlite3.open(path)
      ..execute('PRAGMA journal_mode=WAL')
      ..execute('CREATE TABLE t(v)');
    for (var i = 1; i <= 10; i++) {
      old.execute('INSERT INTO t VALUES (?)', [i]);
    }
    old.close();

    final model = NativeLedger()..attached.addAll(['b2g-old', 'reclaimer']);
    final served = model.serve();
    addTearDown(served.close);
    final oldSource = OrphanDbRecovery.source;
    OrphanDbRecovery.source = LedgerSource.local(model, 'reclaimer');
    OrphanDbRecovery.sink = (_) {};
    addTearDown(() {
      OrphanDbRecovery.source = oldSource;
      OrphanDbRecovery.sink = null;
    });

    final report = ReceivePort(), exited = ReceivePort();
    await Isolate.spawn(_ended, [
      report.sendPort,
      served.sendPort,
      path,
    ], onExit: exited.sendPort);
    final r = await report.first as List;
    await exited.first;
    // Keep the same synthetic endpoint alive while the test sends late work.
    final latePort = OrphanDbRecovery.lookupHelper('b2g-old')!;
    final lateHelper = SqfliteIsolate(sendPort: latePort);
    final keepLateEndpoint = Timer.periodic(
      const Duration(milliseconds: 100),
      (_) => unawaited(lateHelper.ping()),
    );
    addTearDown(keepLateEndpoint.cancel);
    model.attached.remove('b2g-old');
    final host = r[0] as String,
        id = r[1] as int,
        rid = r[2] as int,
        worker = r[3] as int;
    final oldIno = int.parse(
      ((await Process.run(
        'stat',
        Platform.isMacOS ? ['-f', '%i', path] : ['-c', '%i', path],
      )).stdout as String).trim(),
    );
    expect(model.of('b2g-old'), hasLength(3));
    expect(
      openDbFiles(dir),
      isNotEmpty,
      reason: 'the ended engine\'s helper still holds its handle',
    );

    final prepared = '$dir/prepared.db';
    final p = sqlite.sqlite3.open(prepared)..execute('CREATE TABLE t(v)');
    for (var i = 100; i <= 110; i++) {
      p.execute('INSERT INTO t VALUES (?)', [i]);
    }
    p.close();

    // The exchange is not admitted before the proof: the reclaim proves and returns all three.
    expect(await OrphanDbRecovery.reclaim(path), isTrue);
    expect(model.of('b2g-old'), isEmpty);
    expect(
      openDbFiles(dir),
      isEmpty,
      reason: 'the old handle is closed before any exchange',
    );

    // A real exchange: another complete file renamed over the DB (new inode), sidecars of the old one gone.
    for (final s in ['-wal', '-shm']) {
      final f = File('$path$s');
      if (f.existsSync()) f.deleteSync();
    }
    File(prepared).renameSync(path);
    final newIno = int.parse(
      ((await Process.run(
        'stat',
        Platform.isMacOS ? ['-f', '%i', path] : ['-c', '%i', path],
      )).stdout as String).trim(),
    );
    expect(newIno, isNot(oldIno));

    // A new connection writes into the new WAL and stays open (the WAL keeps those frames).
    final now = sqlite.sqlite3.open(path)
      ..execute('PRAGMA journal_mode=WAL')
      ..execute('PRAGMA wal_autocheckpoint=0');
    for (var i = 200; i <= 205; i++) {
      now.execute('INSERT INTO t VALUES (?)', [i]);
    }
    final before = {
      for (final s in ['', '-wal', '-shm']) s: _sha('$path$s'),
    };
    expect(before['-wal'], isNot('absent'));

    // The ended engine's late requests to its (still answering) helper.
    Future<String> outcome(FfiMethodCall call) => lateHelper
        .handle(call)
        .then((v) => 'answered:$v', onError: (Object e) => 'refused');
    final lateSql = await outcome(
      FfiMethodCall('execute', {'id': id, 'sql': 'INSERT INTO t VALUES (-9)'}),
    );
    final lateOpen = await outcome(
      FfiMethodCall('openDatabase', {
        'path': path,
        'singleInstance': false,
        'srReservation': rid,
      }),
    );
    final lateWorker = await outcome(
      FfiMethodCall('srRawStart', {
        'workerId': worker,
        'path': path,
        'entry': _neverRuns,
        'args': <Object>[],
      }),
    );
    final lateClose =
        await lateHelper.handle(
              FfiMethodCall('srQuiesceClose', {
                'operationId': 'late-repeat',
                'family': path,
                'ids': [id],
              }),
            )
            as Map;
    expect(lateSql, 'refused');
    expect(lateOpen, 'refused');
    expect(lateWorker, 'refused');
    expect(
      lateClose['closedIds'],
      isEmpty,
      reason: 'nothing left to close: no new handle on the new file',
    );
    expect((lateClose['status'] as Map)['$id'], 'closed_before');
    expect(await HelperExitObserver.state(host), anyOf('watching', 'exited'));
    keepLateEndpoint.cancel();

    final after = {
      for (final s in ['', '-wal', '-shm']) s: _sha('$path$s'),
    };
    expect(
      after,
      before,
      reason: 'the new DB, WAL and SHM are byte for byte unchanged',
    );
    expect(
      openDbFiles(dir).where((f) => !f.contains('standalone_reports.db')),
      isEmpty,
    );

    // The new connection goes on; the values are exactly the new file's.
    now.execute('INSERT INTO t VALUES (206)');
    now.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    expect(
      now.select('SELECT v FROM t ORDER BY v').map((r) => r['v']).toList(),
      [for (var i = 100; i <= 110; i++) i, for (var i = 200; i <= 206; i++) i],
    );
    expect(now.select('PRAGMA integrity_check').single.values.single, 'ok');
    now.close();
    report.close();
    exited.close();
  }, timeout: const Timeout(Duration(seconds: 60)));
}
