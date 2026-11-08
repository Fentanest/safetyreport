// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2 gate item 9 (Reviewer(sol) b24 재검수 296f72f4, Astra 7절 9): another, live engine's work in progress is
// kept while a dead engine of the same family is cleaned up (P10) and reclaimed.
//
// Live engine L (its own real helper) holds at once: a read transaction with a paged cursor on the personal
// DB, an uncommitted writer on the community DB, a half-written temporary snapshot copy (destination in an
// open transaction), an in-memory DB and an ATTACHed temporary DB. Dead engine X leaves an abandoned
// uncommitted writer on the personal DB, a reader on the community DB and its own half-written snapshot.
// After X's self-cleanup and the reclaim: X's leases come back, its writes are rolled back, its snapshot
// holds nothing half-done — and L continues every piece of its work to the end with the right values.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart'
    show SqfliteIsolate, srSelfCleanupOnCreatorExit;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/orphan_db_recovery.dart';

import 'support/b2_gate_support.dart';

const _rows = 50;

Future<Object?> _native(SendPort ledger, String me, List<Object?> call) async {
  final reply = ReceivePort();
  ledger.send([me, call, reply.sendPort]);
  final r = await reply.first as List;
  reply.close();
  if (r[0] == 'error') throw StateError(r[1] as String);
  return r[1];
}

Future<(Database, String, int)> _open(
  DatabaseFactory f,
  String path,
  SendPort ledger,
  String me,
  String family,
) async {
  final db = await f.openDatabase(
    path,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  final id = (db as SqfliteDatabase).id!;
  final host =
      (await SqfliteIsolate(
                sendPort: OwnerHelperPortServer.currentPort!,
              ).handle(const FfiMethodCall('srHost'))
              as Map)['hostId']
          as String;
  if (path == family) {
    await _native(ledger, me, [
      'add',
      family,
      'connection',
      'handle:$host:$id',
      null,
    ]);
  }
  return (db, host, id);
}

/// Live engine L: sets its work up, reports, waits, then finishes every piece of it and reports the values.
Future<void> _live(List<Object?> a) async {
  final report = a[0] as SendPort,
      ledger = a[1] as SendPort,
      dir = a[2] as String;
  final personalPath = '$dir/standalone_reports.db';
  srSelfCleanupOnCreatorExit = true;
  final f = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer('b2g-live'),
  );
  await OwnerHelperPortServer.ensureCurrent(f, personalPath);
  final (personal, host, _) = await _open(
    f,
    personalPath,
    ledger,
    'b2g-live',
    personalPath,
  );
  final (community, _, _) = await _open(
    f,
    '$dir/community.db',
    ledger,
    'b2g-live',
    personalPath,
  );
  final (snap, _, _) = await _open(
    f,
    '$dir/live-snapshot.db',
    ledger,
    'b2g-live',
    personalPath,
  );
  final mem = await f.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  await mem.execute('CREATE TABLE m(v)');
  await mem.insert('m', {'v': 'kept'});
  await personal.execute("ATTACH DATABASE '$dir/live-temp.db' AS tmp");
  await personal.execute('CREATE TABLE IF NOT EXISTS tmp.x(v)');

  // A read transaction with a paged cursor (one row per page) on the personal DB.
  await personal.execute('BEGIN');
  final cursor = await personal.rawQueryCursor(
    'SELECT v FROM t ORDER BY v',
    null,
    bufferSize: 1,
  );
  final read = <int>[];
  for (var i = 0; i < 5 && await cursor.moveNext(); i++) {
    read.add(cursor.current['v'] as int);
  }
  // An uncommitted writer on the community DB.
  await community.execute('BEGIN IMMEDIATE');
  await community.insert('c', {'v': 'live-writer'});
  // A half-written temporary snapshot (destination in an open transaction).
  await snap.execute('CREATE TABLE IF NOT EXISTS t(v)');
  await snap.execute('BEGIN');
  for (final v in read) {
    await snap.insert('t', {'v': v});
  }
  final go = ReceivePort();
  report.send(['ready', host, go.sendPort]);
  await go.first;

  // Continue every piece of work.
  final helperAnswers = await SqfliteIsolate(
    sendPort: OwnerHelperPortServer.currentPort!,
  ).ping();
  while (await cursor.moveNext()) {
    read.add(cursor.current['v'] as int);
  }
  await cursor.close();
  await personal.execute('COMMIT');
  await community.insert('c', {'v': 'live-writer-2'});
  await community.execute('COMMIT');
  for (final v in read.skip(5)) {
    await snap.insert('t', {'v': v});
  }
  await snap.execute('COMMIT');
  await personal.insert('tmp.x', {'v': 1});
  final tmpRows = (await personal.rawQuery(
    'SELECT count(*) AS n FROM tmp.x',
  )).single['n'];
  final memRows = await mem.rawQuery('SELECT v FROM m');
  final again = await f.openDatabase(
    personalPath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  await again.insert('t', {
    'v': 1000,
  }); // a new open and write in the live engine still work
  await again.close();
  final snapCheck = await snap.rawQuery('PRAGMA integrity_check');
  report.send([
    'done',
    {
      'helperAnswers': helperAnswers,
      'read': read,
      'tmpRows': tmpRows,
      'mem': memRows.single['v'],
      'snapCount': (await snap.rawQuery(
        'SELECT count(*) AS n FROM t',
      )).single['n'],
      'snapIntegrity': snapCheck.single.values.single,
    },
  ]);
  await personal.execute('DETACH DATABASE tmp');
  for (final db in [personal, community, snap, mem]) {
    await db.close();
  }
  Isolate.exit();
}

/// Dead engine X: an abandoned writer on the personal DB, a reader on the community DB, its own
/// half-written snapshot; then its root ends.
Future<void> _dead(List<Object?> a) async {
  final report = a[0] as SendPort,
      ledger = a[1] as SendPort,
      dir = a[2] as String;
  final personalPath = '$dir/standalone_reports.db';
  srSelfCleanupOnCreatorExit = true;
  final f = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer('b2g-dead'),
  );
  await OwnerHelperPortServer.ensureCurrent(f, personalPath);
  final (personal, host, _) = await _open(
    f,
    personalPath,
    ledger,
    'b2g-dead',
    personalPath,
  );
  final (community, _, _) = await _open(
    f,
    '$dir/community.db',
    ledger,
    'b2g-dead',
    personalPath,
  );
  final (snap, _, _) = await _open(
    f,
    '$dir/dead-snapshot.db',
    ledger,
    'b2g-dead',
    personalPath,
  );
  await personal.execute('BEGIN IMMEDIATE');
  await personal.insert('t', {'v': -1}); // never committed
  await community.rawQuery('SELECT count(*) FROM c');
  await snap.execute('CREATE TABLE IF NOT EXISTS t(v)');
  await snap.execute('BEGIN');
  await snap.insert('t', {'v': -2}); // never committed
  report.send(['host', host]);
  Isolate.exit();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    '9: a live engine\'s cursor, writer, snapshot copy, in-memory and ATTACH work is kept while a dead '
    'engine of the same family is cleaned up and reclaimed',
    () async {
      final root = await Directory.systemTemp.createTemp('b2g-live-');
      addTearDown(() => root.delete(recursive: true));
      final dir = root.path, path = '$dir/standalone_reports.db';
      final p = sqlite.sqlite3.open(path)
        ..execute('PRAGMA journal_mode=WAL')
        ..execute('CREATE TABLE t(v)');
      for (var i = 1; i <= _rows; i++) {
        p.execute('INSERT INTO t VALUES (?)', [i]);
      }
      p.close();
      sqlite.sqlite3.open('$dir/community.db')
        ..execute('PRAGMA journal_mode=WAL')
        ..execute('CREATE TABLE c(v)')
        ..close();

      final model = NativeLedger()
        ..attached.addAll(['b2g-live', 'b2g-dead', 'reclaimer']);
      final served = model.serve();
      addTearDown(served.close);
      final old = OrphanDbRecovery.source;
      OrphanDbRecovery.source = LedgerSource.local(model, 'reclaimer');
      OrphanDbRecovery.sink = (_) {};
      addTearDown(() {
        OrphanDbRecovery.source = old;
        OrphanDbRecovery.sink = null;
      });

      // L sets its work up.
      final liveReport = ReceivePort(), liveExit = ReceivePort();
      final liveEvents = StreamIterator(liveReport);
      await Isolate.spawn(_live, [
        liveReport.sendPort,
        served.sendPort,
        dir,
      ], onExit: liveExit.sendPort);
      expect(await liveEvents.moveNext(), isTrue);
      final ready = liveEvents.current as List;
      final liveHost = ready[1] as String;
      final go = ready[2] as SendPort;

      // X runs and its root ends.
      final deadReport = ReceivePort(), deadExit = ReceivePort();
      await Isolate.spawn(_dead, [
        deadReport.sendPort,
        served.sendPort,
        dir,
      ], onExit: deadExit.sendPort);
      final deadHost = ((await deadReport.first) as List)[1] as String;
      await deadExit.first;
      model.attached.remove('b2g-dead');
      expect(
        model.of('b2g-dead'),
        hasLength(1),
        reason: 'only the personal family is leased natively',
      );

      expect(
        await until(
          () async => await HelperExitObserver.state(deadHost) == 'exited',
        ),
        isTrue,
        reason: 'X\'s helper closed everything and ended',
      );
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(model.of('b2g-dead'), isEmpty, reason: 'X\'s leases came back');
      expect(
        model.of('b2g-live'),
        hasLength(1),
        reason: 'L\'s leases are not touched',
      );
      expect(await HelperExitObserver.state(liveHost), 'watching');

      // L continues everything.
      go.send(true);
      expect(await liveEvents.moveNext(), isTrue);
      final done = (liveEvents.current as List)[1] as Map;
      await liveExit.first;
      expect(
        done['helperAnswers'],
        isTrue,
        reason: 'L\'s helper was never quiesced',
      );
      expect(done['read'], [
        for (var i = 1; i <= _rows; i++) i,
      ], reason: 'the cursor read every row once, in order');
      expect(done['snapCount'], _rows);
      expect(done['snapIntegrity'], 'ok');
      expect(done['tmpRows'], 1);
      expect(done['mem'], 'kept');

      // Files: X's uncommitted work is gone, L's committed work is there.
      expect(openDbFiles(dir), isEmpty);
      final personal = sqlite.sqlite3.open(path);
      expect(
        personal.select('PRAGMA integrity_check').single.values.single,
        'ok',
      );
      final values = personal
          .select('SELECT v FROM t ORDER BY v')
          .map((r) => r['v'])
          .toList();
      expect(values, [for (var i = 1; i <= _rows; i++) i, 1000]);
      personal.close();
      final community = sqlite.sqlite3.open('$dir/community.db');
      expect(
        community
            .select('SELECT v FROM c ORDER BY rowid')
            .map((r) => r['v'])
            .toList(),
        ['live-writer', 'live-writer-2'],
      );
      community.close();
      final deadSnap = sqlite.sqlite3.open('$dir/dead-snapshot.db');
      expect(
        deadSnap.select('SELECT count(*) AS n FROM t').single['n'],
        0,
        reason: 'half-done copy rolled back',
      );
      expect(
        deadSnap.select('PRAGMA integrity_check').single.values.single,
        'ok',
      );
      deadSnap.close();
      liveReport.close();
      deadReport.close();
      liveExit.close();
      deadExit.close();
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
