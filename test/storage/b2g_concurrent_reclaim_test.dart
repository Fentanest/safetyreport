// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2 gate items 7 and 8 (Reviewer(sol) b24 재검수 296f72f4, Astra 7절 7·8): P10 together with two real reclaim
// isolates over two families in both orders, a lost reply, a dead caller, a helper that ends in the middle of
// a reclaim and a delayed exit observer.
//
// Ended engine X (real root and helper) holds handles on the personal DB and on the demo DB (two families)
// and leaves an uncommitted write. Reclaim engines A and B are real isolates, each with its own
// OrphanDbRecovery; native leases and claims are one model ([NativeLedger], DatabaseBridge semantics: one claim
// per family, a dead claimant's claim taken over with the same operation id) served from the test isolate.
// In every combination: each of X's leases is released exactly once, no claim is left, no DB file stays
// open, the uncommitted write is gone and both DBs pass the integrity check.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart'
    show SqfliteIsolate, srSelfCleanupOnCreatorExit;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/orphan_db_recovery.dart';

import 'support/b2_gate_support.dart';

Future<void> _ended(List<Object?> a) async {
  final report = a[0] as SendPort, ledger = a[1] as SendPort;
  final families = (a[2] as List).cast<String>();
  final selfCleanup = a[3] as bool;
  Future<Object?> native(List<Object?> call) async {
    final reply = ReceivePort();
    ledger.send(['x', call, reply.sendPort]);
    final r = await reply.first as List;
    reply.close();
    if (r[0] == 'error') throw StateError(r[1] as String);
    return r[1];
  }

  srSelfCleanupOnCreatorExit = selfCleanup;
  final f = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer('x'),
  );
  final port = (await OwnerHelperPortServer.ensureCurrent(f, families[0]))!;
  final host =
      (await SqfliteIsolate(
                sendPort: port,
              ).handle(const FfiMethodCall('srHost'))
              as Map)['hostId']
          as String;
  for (final family in families) {
    final db = await f.openDatabase(
      family,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await native([
      'add',
      family,
      'connection',
      'handle:$host:${(db as SqfliteDatabase).id!}',
      null,
    ]);
    await db.execute('BEGIN IMMEDIATE');
    await db.insert('t', {'v': -1}); // never committed
  }
  final control =
      await SqfliteIsolate(
            sendPort: port,
          ).handle(const FfiMethodCall('srControl'))
          as List;
  report.send([host, control[0], control[1]]);
  Isolate.exit();
}

Future<void> _reclaimer(List<Object?> a) async {
  final control = a[0] as SendPort,
      ledger = a[1] as SendPort,
      me = a[2] as String;
  final order = (a[3] as List).cast<String>();
  final src = LedgerSource.remote(ledger, me);
  final claims = LedgerClaims(src);
  OrphanDbRecovery.source = src;
  OrphanDbRecovery.claims = claims;
  OrphanDbRecovery.familyResult = claims.result;
  OrphanDbRecovery.sink = (_) {};
  final go = ReceivePort();
  control.send(['ready', go.sendPort]);
  await go.first;
  final results = <String, bool>{};
  for (final f in order) {
    results[f] = await OrphanDbRecovery.reclaim(f);
  }
  control.send(['done', results]);
  Isolate.exit();
}

class _Engine {
  _Engine(this.isolate, this.go, this.results);
  final Isolate isolate;
  final SendPort go;
  final Future<Map<String, bool>> results;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String personal, demo;
  late NativeLedger model;
  late ReceivePort served;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('b2g-conc-');
    personal = '${root.path}/standalone_reports.db';
    demo = '${root.path}/standalone_reports_demo.db';
    for (final f in [personal, demo]) {
      sqlite.sqlite3.open(f)
        ..execute('PRAGMA journal_mode=WAL')
        ..execute('CREATE TABLE t(v)')
        ..execute('INSERT INTO t VALUES (1)')
        ..close();
    }
    model = NativeLedger()..attached.addAll(['x', 'a', 'b']);
  });

  tearDown(() async {
    served.close();
    await root.delete(recursive: true);
  });

  Future<({String host, SendPort control, Capability kill})> endX({
    required bool selfCleanup,
  }) async {
    final report = ReceivePort(), exited = ReceivePort();
    await Isolate.spawn(_ended, [
      report.sendPort,
      served.sendPort,
      [personal, demo],
      selfCleanup,
    ], onExit: exited.sendPort);
    final r = await report.first as List;
    await exited.first;
    model.attached.remove('x');
    report.close();
    exited.close();
    expect(model.of('x'), hasLength(2));
    return (
      host: r[0] as String,
      control: r[1] as SendPort,
      kill: r[2] as Capability,
    );
  }

  Future<_Engine> engine(String me, List<String> order) async {
    final control = ReceivePort();
    final events = StreamIterator(control);
    final isolate = await Isolate.spawn(_reclaimer, [
      control.sendPort,
      served.sendPort,
      me,
      order,
    ]);
    await events.moveNext();
    final go = (events.current as List)[1] as SendPort;
    final results = () async {
      await events.moveNext();
      final r = Map<String, bool>.from((events.current as List)[1] as Map);
      control.close();
      return r;
    }();
    return _Engine(isolate, go, results);
  }

  Future<void> expectClean() async {
    expect(
      model.of('x'),
      isEmpty,
      reason: 'every lease of the ended engine came back',
    );
    expect(
      model.releases.values.every((n) => n == 1),
      isTrue,
      reason: 'never released twice: ${model.releases}',
    );
    expect(model.claims, isEmpty, reason: 'no claim left');
    expect(await until(() => openDbFiles(root.path).isEmpty), isTrue);
    for (final f in [personal, demo]) {
      final db = sqlite.sqlite3.open(f);
      expect(db.select('PRAGMA integrity_check').single.values.single, 'ok');
      expect(db.select('SELECT v FROM t').map((r) => r['v']).toList(), [
        1,
      ], reason: 'uncommitted write gone');
      db.close();
    }
  }

  void expectEachFamilyAnswered(List<Map<String, bool>> results) {
    for (final f in [personal, demo]) {
      expect(
        results.any((r) => r[f] == true),
        isTrue,
        reason: '$f: one of the engines reports the release',
      );
    }
  }

  /// Each finish answers after 400 ms, so A and B hold different families' claims at the same time; [slow]'s
  /// after 1200 ms, so the other one asks for the family [slow] still holds and waits for its result.
  Duration Function(String, List<Object?>) slowFinish([String? slow]) =>
      (me, call) => call[0] != 'finish'
      ? Duration.zero
      : Duration(milliseconds: me == slow ? 1200 : 400);

  /// A waiter whose holder finished meanwhile reports that holder's release (newer result) as its own.
  void expectWaiterAnswered(Map<String, bool> waiter, String family) {
    expect(
      model.events.where((e) => e.startsWith('claim:$family:')),
      hasLength(2),
    );
    expect(
      waiter[family],
      isTrue,
      reason: 'waited for the holder, its release answers',
    );
  }

  test(
    '7/8a: P10 self-cleanup done; A reclaims personal then demo while B reclaims demo then personal',
    () async {
      served = model.serve(delay: slowFinish('b'));
      final x = await endX(selfCleanup: true);
      expect(
        await until(
          () async => await HelperExitObserver.state(x.host) == 'exited',
        ),
        isTrue,
      );
      final a = await engine('a', [personal, demo]),
          b = await engine('b', [demo, personal]);
      a.go.send(true);
      b.go.send(true);
      final ra = await a.results, rb = await b.results;
      expectEachFamilyAnswered([ra, rb]);
      expectWaiterAnswered(ra, demo);
      await expectClean();
    },
  );

  test(
    '7b: the exit observer delays accepting the evidence: both orders reclaim through the still answering, '
    'already quiesced helper; it ends once accepted',
    () async {
      served = model.serve(delay: slowFinish('a'));
      // A proxy in front of the real observer holds back 'prepare' (the evidence hand-over) for 3 s.
      final warm = createDatabaseFactoryFfi(
        isolatePortServer: OwnerHelperPortServer('warm-observer'),
      );
      await warm.databaseExists(
        personal,
      ); // the real observer exists from here on
      final real = IsolateNameServer.lookupPortByName(
        HelperExitObserver.portName,
      )!;
      final proxy = ReceivePort();
      final held = <List>[];
      proxy.listen((m) {
        if (m is List && m.isNotEmpty && m[0] == 'prepare') {
          held.add(m);
          Future<void>.delayed(const Duration(seconds: 3), () => real.send(m));
        } else {
          real.send(m);
        }
      });
      IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
      IsolateNameServer.registerPortWithName(
        proxy.sendPort,
        HelperExitObserver.portName,
      );
      try {
        final x = await endX(selfCleanup: true);
        await until(() => held.isNotEmpty, timeout: const Duration(seconds: 5));
        expect(
          held,
          isNotEmpty,
          reason: 'the helper closed everything and waits for the acceptance',
        );
        final a = await engine('a', [personal, demo]),
            b = await engine('b', [demo, personal]);
        a.go.send(true);
        b.go.send(true);
        final ra = await a.results, rb = await b.results;
        expectEachFamilyAnswered([ra, rb]);
        expectWaiterAnswered(rb, personal);
        await expectClean();
        expect(
          await ended(x.control),
          isTrue,
          reason: 'it ends once the evidence is accepted',
        );
      } finally {
        IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
        IsolateNameServer.registerPortWithName(
          real,
          HelperExitObserver.portName,
        );
        proxy.close();
      }
    },
  );

  test(
    '7c: A\'s finish is applied natively but its reply is lost; A (the caller) dies holding the claim; B '
    'takes the claim over with the same operation and completes both families',
    () async {
      final applied = Completer<void>();
      served = model.serve(
        intercept: (me, call) {
          if (me == 'a' && call[0] == 'finish' && !applied.isCompleted) {
            model.handle(me, call); // applied natively …
            applied.complete();
            return dropReply; // … the reply never reaches A
          }
          return null;
        },
      );
      final x = await endX(selfCleanup: true);
      expect(
        await until(
          () async => await HelperExitObserver.state(x.host) == 'exited',
        ),
        isTrue,
      );
      final a = await engine('a', [personal, demo]);
      a.go.send(true);
      await applied.future.timeout(const Duration(seconds: 10));
      a.isolate.kill(
        priority: Isolate.immediate,
      ); // the caller's engine is destroyed
      model.attached.remove('a');
      final b = await engine('b', [personal, demo]);
      b.go.send(true);
      final rb = await b.results;
      expect(
        model.events.where((e) => e.startsWith('claim:$personal:b:takeover')),
        hasLength(1),
      );
      expect(rb[demo], isTrue);
      await expectClean();
    },
  );

  test(
    '7d: the ended engine\'s helper (holding its handles, no self-cleanup) ends in the middle of A\'s '
    'reclaim; A goes on with the recorded exit; B reclaims in the other order meanwhile',
    () async {
      late ({String host, SendPort control, Capability kill}) x;
      var killed = false;
      served = model.serve(
        intercept: (me, call) {
          if (me == 'a' && call[0] == 'list' && !killed) {
            // A has just started: the helper ends now (beforeNextEvent, as the product would).
            killed = true;
            Isolate(
              x.control,
              terminateCapability: x.kill,
            ).kill(priority: Isolate.beforeNextEvent);
          }
          return null;
        },
        delay: slowFinish(),
      );
      x = await endX(selfCleanup: false);
      expect(
        openDbFiles(root.path),
        isNotEmpty,
        reason: 'the helper still holds the handles',
      );
      final a = await engine('a', [personal, demo]),
          b = await engine('b', [demo, personal]);
      a.go.send(true);
      b.go.send(true);
      final results = [await a.results, await b.results];
      expect(killed, isTrue);
      expect(await HelperExitObserver.state(x.host), 'exited');
      // A retry answers what a first round could not (the exit was recorded after one engine looked).
      for (final f in [personal, demo]) {
        if (!results.any((r) => r[f] == true)) {
          final c = await engine('a', [f]);
          c.go.send(true);
          results.add(await c.results);
        }
      }
      expectEachFamilyAnswered(results);
      await expectClean();
    },
  );
}
