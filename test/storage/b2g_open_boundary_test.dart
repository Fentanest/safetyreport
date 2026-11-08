// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2 gate item 6 (Reviewer(sol) b24 재검수 296f72f4, Astra 7절 6 / P10 contract 1): an engine (root isolate)
// ends at each boundary of its first open, with self-cleanup on (the Android default):
//   spawn (before the helper's creator listener/ping; right after spawn), the outside watch still unconfirmed,
//   after the reservation, after the native lease, open sent, open replied (before dbTag), after dbTag, after
//   the reservation was forgotten.
// The root drives its own real FFI helper through the same protocol as the product (srOpenReserve → native
// dbConnect pending tag → openDatabase with srReservation → dbTag handle → srForgetReservation) and reports
// each native call to the ledger model in the test isolate. Afterwards: the helper ended by itself, no DB file
// is open, nothing was granted where nothing was asked, and the next reclaim returns exactly the leases taken.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart'
    show SqfliteIsolate, srSelfCleanupOnCreatorExit;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/orphan_db_recovery.dart';

import 'support/b2_gate_support.dart';

const _spawnName = 'b2g.open.spawned';
const _slowName = 'b2g.open.slow';

/// Runs first in the helper isolate: reports the helper's control port; when asked, holds the helper here
/// (before its creator listener and ping) long enough for the root to end first.
void _helperInit() {
  IsolateNameServer.lookupPortByName(
    _spawnName,
  )?.send(Isolate.current.controlPort);
  if (IsolateNameServer.lookupPortByName(_slowName) != null) {
    final sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < 600) {}
  }
}

Future<void> _root(List<Object?> a) async {
  final report = a[0] as SendPort, ledgerPort = a[1] as SendPort;
  final dir = a[2] as String, owner = a[3] as String, boundary = a[4] as String;
  final path = '$dir/standalone_reports.db';
  final ledger = LedgerSource.remote(ledgerPort, owner);
  Future<Object?> native(List<Object?> call) async {
    final reply = ReceivePort();
    ledgerPort.send([owner, call, reply.sendPort]);
    final r = await reply.first as List;
    reply.close();
    if (r[0] == 'error') throw StateError(r[1] as String);
    return r[1];
  }

  srSelfCleanupOnCreatorExit = true;
  final spawned = ReceivePort();
  IsolateNameServer.removePortNameMapping(_spawnName);
  IsolateNameServer.registerPortWithName(spawned.sendPort, _spawnName);
  final factory = createDatabaseFactoryFfi(
    ffiInit: _helperInit,
    isolatePortServer: OwnerHelperPortServer(owner),
  );
  final helperControl = spawned.first;

  if (boundary == 'spawned' || boundary == 'spawned-before-listener') {
    unawaited(factory.databaseExists(path).catchError((_) => false));
    report.send(['helper', await helperControl]);
    Isolate.exit();
  }
  if (boundary == 'watch-pending') {
    final die = ReceivePort();
    report.send(['inbox', die.sendPort]);
    unawaited(
      OwnerHelperPortServer.ensureCurrent(
        factory,
        path,
      ).catchError((_) => null),
    );
    report.send(['helper', await helperControl]);
    await die.first;
    Isolate.exit();
  }

  final port = (await OwnerHelperPortServer.ensureCurrent(factory, path))!;
  report.send(['helper', await helperControl]);
  final helper = SqfliteIsolate(sendPort: port);
  final host =
      (await helper.handle(const FfiMethodCall('srHost')) as Map)['hostId']
          as String;
  report.send(['host', host]);
  final r =
      await helper.handle(FfiMethodCall('srOpenReserve', {'path': path}))
          as Map;
  final rid = r['reservation'] as int;
  if (boundary == 'reserved') Isolate.exit();
  final lease =
      await native(['add', path, 'connection', 'pending:$host:$rid', null])
          as String;
  if (boundary == 'leased') Isolate.exit();
  final open = helper.handle(
    FfiMethodCall('openDatabase', {
      'path': path,
      'singleInstance': false,
      'srReservation': rid,
    }),
  );
  if (boundary == 'open-sent') {
    unawaited(open.catchError((_) => null));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    Isolate.exit();
  }
  final id = (await open as Map)['id'] as int;
  report.send(['id', id]);
  if (boundary == 'opened') Isolate.exit();
  await native(['tag', lease, 'handle:$host:$id']);
  if (boundary == 'tagged') Isolate.exit();
  await helper.handle(
    FfiMethodCall('srForgetReservation', {'reservation': rid}),
  );
  await ledger
      .referencedHosts(); // one more round trip: everything above reached the ledger
  Isolate.exit();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String dir, path;
  late NativeLedger model;
  late ReceivePort served;
  final oldSource = OrphanDbRecovery.source;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('b2g-open-');
    dir = root.path;
    path = '$dir/standalone_reports.db';
    final db = sqlite.sqlite3.open(path);
    db.execute('PRAGMA journal_mode=WAL');
    db.execute('CREATE TABLE t(v)');
    db.execute('INSERT INTO t VALUES (1)');
    db.close();
    model = NativeLedger()..attached.add('reclaimer');
    served = model.serve();
    OrphanDbRecovery.sink = (_) {};
    OrphanDbRecovery.source = LedgerSource.local(model, 'reclaimer');
  });

  tearDown(() async {
    OrphanDbRecovery.source = oldSource;
    OrphanDbRecovery.sink = null;
    IsolateNameServer.removePortNameMapping(_spawnName);
    IsolateNameServer.removePortNameMapping(_slowName);
    served.close();
    await root.delete(recursive: true);
  });

  /// Starts the root; [onMessage] sees what it reports. Returns once the root ended (natively detached then).
  Future<Map<String, Object?>> run(
    String owner,
    String boundary, {
    void Function(String kind, Object? value)? onMessage,
  }) async {
    final report = ReceivePort(), exited = ReceivePort();
    final seen = <String, Object?>{};
    report.listen((m) {
      final kind = (m as List)[0] as String;
      seen[kind] = m[1];
      onMessage?.call(kind, m[1]);
    });
    model.attached.add(owner);
    await Isolate.spawn(_root, [
      report.sendPort,
      served.sendPort,
      dir,
      owner,
      boundary,
    ], onExit: exited.sendPort);
    await exited.first;
    model.attached.remove(
      owner,
    ); // the engine is gone: its leases are now a detached owner's
    await Future<void>.delayed(const Duration(milliseconds: 50));
    report.close();
    exited.close();
    return seen;
  }

  Future<void> expectEmptyEnd(Map<String, Object?> seen, String owner) async {
    expect(
      await ended(seen['helper'] as SendPort),
      isTrue,
      reason: 'the helper ends by itself (nothing was granted)',
    );
    expect(
      OrphanDbRecovery.lookupHelper(owner),
      isNull,
      reason: 'never published',
    );
    expect(
      model.of(owner),
      isEmpty,
      reason: 'no native lease was ever asked for',
    );
    expect(openDbFiles(dir), isEmpty);
    expect(
      await OrphanDbRecovery.reclaim(path),
      isFalse,
      reason: 'nothing to reclaim',
    );
  }

  test(
    '6a spawn: the root ends while its helper has not registered its creator listener yet',
    () async {
      final slow = ReceivePort();
      IsolateNameServer.registerPortWithName(slow.sendPort, _slowName);
      try {
        final seen = await run('b2g-spawn-slow', 'spawned-before-listener');
        await expectEmptyEnd(seen, 'b2g-spawn-slow');
      } finally {
        slow.close();
      }
    },
  );

  test(
    '6b spawn: the root ends right after its helper was spawned (listener/ping in flight)',
    () async {
      final seen = await run('b2g-spawn', 'spawned');
      await expectEmptyEnd(seen, 'b2g-spawn');
    },
  );

  test(
    '6c the root ends while the outside watch is still unconfirmed (a late confirmation grants nothing)',
    () async {
      final real = IsolateNameServer.lookupPortByName(
        HelperExitObserver.portName,
      );
      IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
      final observer = ReceivePort();
      IsolateNameServer.registerPortWithName(
        observer.sendPort,
        HelperExitObserver.portName,
      );
      SendPort? inbox, watchReply;
      final watched = Completer<void>();
      final prepared = <Object?>[];
      observer.listen((m) {
        if (m is! List) return;
        switch (m[0]) {
          case 'ping':
            (m[1] as SendPort).send(true);
          case 'watch':
            watchReply = m[3] as SendPort;
            if (!watched.isCompleted) watched.complete();
          case 'prepare':
            prepared.add(m[2]);
            (m[3] as SendPort).send(true);
        }
      });
      try {
        final seenF = run(
          'b2g-watch',
          'watch-pending',
          onMessage: (k, v) async {
            if (k == 'inbox') inbox = v as SendPort;
          },
        );
        await watched.future.timeout(const Duration(seconds: 5));
        await until(() => inbox != null);
        inbox!.send('die');
        final seen = await seenF;
        watchReply!.send(true); // the confirmation arrives after the root ended
        await expectEmptyEnd(seen, 'b2g-watch');
        expect(
          prepared.every((r) => r is Map && (r['closedIds'] as List).isEmpty),
          isTrue,
          reason: 'whatever it hands over holds nothing',
        );
      } finally {
        IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
        if (real != null) {
          IsolateNameServer.registerPortWithName(
            real,
            HelperExitObserver.portName,
          );
        }
        observer.close();
      }
    },
  );

  for (final c in [
    (boundary: 'reserved', leases: 0),
    (boundary: 'leased', leases: 1),
    (boundary: 'open-sent', leases: 1),
    (boundary: 'opened', leases: 1),
    (boundary: 'tagged', leases: 1),
    (boundary: 'forgotten', leases: 1),
  ]) {
    test(
      '6 the root ends ${c.boundary}: the helper closes and ends; the next reclaim returns exactly what '
      'was taken',
      () async {
        final owner = 'b2g-${c.boundary}';
        final seen = await run(owner, c.boundary);
        final host = seen['host'] as String;
        expect(model.of(owner), hasLength(c.leases));
        expect(
          await ended(seen['helper'] as SendPort),
          isTrue,
          reason: 'P10: closed everything and ended',
        );
        expect(await HelperExitObserver.state(host), 'exited');
        expect(
          openDbFiles(dir),
          isEmpty,
          reason: 'every handle of the ended root closed',
        );
        final record = await HelperExitObserver.record(host);
        final reservations = (record['prepared'] as Map)['reservations'] as Map;
        if (c.boundary == 'reserved' || c.boundary == 'leased') {
          expect(
            reservations.values.single,
            'cancelled',
            reason: 'a late open is refused',
          );
        }
        expect(await OrphanDbRecovery.reclaim(path), c.leases > 0);
        expect(
          model.of(owner),
          isEmpty,
          reason: 'every lease the root took came back',
        );
        expect(model.releases.values.every((n) => n == 1), isTrue);
        final db = sqlite.sqlite3.open(path);
        expect(db.select('PRAGMA integrity_check').single.values.single, 'ok');
        expect(db.select('SELECT v FROM t').map((r) => r['v']).toList(), [1]);
        db.close();
      },
    );
  }
}
