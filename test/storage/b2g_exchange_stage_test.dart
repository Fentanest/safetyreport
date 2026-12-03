// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2 gate item 10 (Reviewer(sol) b24 재검수 296f72f4, Astra 7절 10): an engine ends at each stage of a DB
// exchange — the source/destination snapshot copy, an ATTACH copy, the published journal's 'prepared' and
// 'publishing' stages before and after the file rename (with a borrowed handle open in the exchange scope)
// — and with a handle whose close fails.
//
// Real files, real helpers (self-cleanup on, the Android default) and the product code paths
// (copyReadOnlyDatabaseSnapshot, LocalDatabaseExchange.publish/recover, CommunityStore). Native leases are
// modelled ([NativeLedger]): the ending engine records what native would hold (its connection, drain,
// exchange and borrowed records with the helper's handle tags). After it ended: the reclaim proves what its
// helper closed, hands the exchange over (adopt) and recovers the journal in that scope; the DB is then
// exactly the previous file or exactly the published one (values, integrity, dataset), with no journal or
// backup left. A handle whose close fails keeps the exchange held (no adopt, files untouched) for as long as
// that helper lives; once it has ended, its exit proves the handle and the recovery completes.
import '../support/darwin_host_storage.dart';
import 'dart:async';
import 'dart:convert';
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
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/database_snapshot.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

import 'support/b2_gate_support.dart';

const _rows = 20000;

/// A store that ends the engine when the exchange deactivates the community context (the journal is in its
/// 'prepared' stage then).
class _EndAtDeactivate implements CommunityStore {
  _EndAtDeactivate(this.real);
  final CommunityStore real;
  @override
  Future<String> localDatasetId([DatabaseExecutor? ex]) =>
      real.localDatasetId(ex);
  @override
  Future<String?> meta(String key, [DatabaseExecutor? ex]) =>
      real.meta(key, ex);
  @override
  Future<void> deactivateContext(
    String reason, {
    DatabaseExecutor? executor,
    bool preserveUnshared = false,
  }) async => Isolate.exit();
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Future<void> _engine(List<Object?> a) async {
  configureDarwinHostForTest();
  final report = a[0] as SendPort, ledgerPort = a[1] as SendPort;
  final dir = a[2] as String, stage = a[3] as String;
  final path = '$dir/standalone_reports.db';
  Future<Object?> native(List<Object?> call) async {
    final reply = ReceivePort();
    ledgerPort.send(['x', call, reply.sendPort]);
    final r = await reply.first as List;
    reply.close();
    if (r[0] == 'error') throw StateError(r[1] as String);
    return r[1];
  }

  srSelfCleanupOnCreatorExit = true;
  final f = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer('x'),
  );
  databaseFactory = f;
  final port = (await OwnerHelperPortServer.ensureCurrent(f, path))!;
  final helper = SqfliteIsolate(sendPort: port);
  final host =
      (await helper.handle(const FfiMethodCall('srHost')) as Map)['hostId']
          as String;
  report.send(['host', host]);
  Future<String> lease(Database db, String kind, {String? parent}) async =>
      await native([
            'add',
            path,
            kind,
            'handle:$host:${(db as SqfliteDatabase).id!}',
            parent,
          ])
          as String;

  switch (stage) {
    case 'source':
      // _publishDatabaseExchange's undo snapshot: a read transaction on the DB copied page by page into a
      // private destination; the engine ends in the middle of the copy.
      final checkpoint = await openAppDatabase(path, singleInstance: false);
      await lease(checkpoint, 'connection');
      Timer(const Duration(milliseconds: 300), () {
        report.send(['ending', true]);
        Isolate.exit();
      });
      await checkpoint.transaction(
        (tx) => copyReadOnlyDatabaseSnapshot(
          path,
          '$path.import-undo-pending-x.db',
          sourceSnapshot: tx,
        ),
      );
      report.send([
        'ending',
        false,
      ]); // the copy finished before the end: the test fails on this
      Isolate.exit();
    case 'attach':
      // A copy through ATTACH: a new private file with the DB attached, the engine ends mid-transaction.
      final out = await openAppDatabase(
        '$dir/attach-out.db',
        singleInstance: false,
      );
      await lease(out, 'connection');
      await out.execute("ATTACH DATABASE '$path' AS src");
      await out.execute('BEGIN IMMEDIATE');
      await out.execute('CREATE TABLE copy(v)');
      await out.execute(
        'INSERT INTO copy SELECT v FROM src.t WHERE rowid <= 1000',
      );
      Isolate.exit();
  }

  // The publication stages: the exchange scope (drain + exchange natively), a borrowed handle inside it.
  final store = await CommunityStore.open(scopeRoot: '${'$dir/community.db'}.scope', 
    path: '$dir/community.db',
    factory: f,
  );
  final drain = await native(['add', path, 'drain', null, null]) as String;
  final exchange =
      await native(['add', path, 'exchange', null, drain]) as String;
  Future<void> borrowedOpen({bool failClose = false}) async {
    final db = await openAppDatabase(path, singleInstance: false);
    await lease(db, 'borrowed', parent: exchange);
    await db.rawQuery('SELECT count(*) FROM t');
    if (failClose) {
      await helper.handle(
        FfiMethodCall('srDebugFailClose', {
          'ids': [(db as SqfliteDatabase).id!],
          'times': 1000,
        }),
      );
    }
  }

  await LocalDatabaseExchange.publish(
    destination: path,
    prepared: '$dir/prepared.db',
    reason: 'b2g-stage',
    store: stage == 'prepared' ? _EndAtDeactivate(store) : store,
    commit: () async {
      switch (stage) {
        case 'publishing-before-rename':
          await borrowedOpen();
          Isolate.exit();
        case 'close-failed':
          await borrowedOpen(failClose: true);
          Isolate.exit();
        case 'publishing-after-rename':
          for (final s in ['-wal', '-shm']) {
            if (File('$path$s').existsSync()) File('$path$s').deleteSync();
          }
          File('$dir/prepared.db').renameSync(path);
          await borrowedOpen();
          Isolate.exit();
      }
    },
  );
  Isolate.exit();
}

String _sha(String path) =>
    sha256.convert(File(path).readAsBytesSync()).toString();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String dir, path, previousSha, preparedSha;
  late NativeLedger model;
  late ReceivePort served;
  final oldSource = OrphanDbRecovery.source;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('b2g-stage-');
    dir = root.path;
    path = '$dir/standalone_reports.db';
    final db = sqlite.sqlite3.open(path)
      ..execute('PRAGMA journal_mode=DELETE')
      ..execute('CREATE TABLE t(v)');
    db.execute('BEGIN');
    for (var i = 1; i <= _rows; i++) {
      db.execute('INSERT INTO t VALUES (?)', [i]);
    }
    db.execute('COMMIT');
    db.close();
    previousSha = _sha(path);
    sqlite.sqlite3.open('$dir/prepared.db')
      ..execute('CREATE TABLE t(v)')
      ..execute('INSERT INTO t VALUES (-7)')
      ..close();
    preparedSha = _sha('$dir/prepared.db');
    final store = await CommunityStore.open(scopeRoot: '${'$dir/community.db'}.scope', 
      path: '$dir/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('local_dataset_id', 'old-dataset');
    await store.setMeta('dataset_history', '[]');
    await CommunityStore.closeForTest(store.path);
    model = NativeLedger()..attached.addAll(['x', 'reclaimer']);
    served = model.serve();
    OrphanDbRecovery.sink = (_) {};
    OrphanDbRecovery.source = LedgerSource.local(model, 'reclaimer');
    // The handed-over scope on the host: the reclaimer's own exchange scope; afterwards its drain/exchange are
    // released natively, as DatabaseStorage.withAdoptedExchange does on Android.
    OrphanDbRecovery.runAdopted = (family, tokens, body) async {
      await DatabaseStorage.withExchange(family, body);
      model.release(tokens['exchange']!);
      model.release(tokens['drain']!);
    };
  });

  tearDown(() async {
    OrphanDbRecovery.source = oldSource;
    OrphanDbRecovery.sink = null;
    OrphanDbRecovery.recoverExchange = null;
    served.close();
    await CommunityStore.closeForTest('$dir/community.db');
    await root.delete(recursive: true);
  });

  /// Runs the engine to its end at [stage]; returns its helper host and what it reported.
  Future<Map<String, Object?>> end(String stage) async {
    final report = ReceivePort(), exited = ReceivePort();
    final seen = <String, Object?>{};
    report.listen((m) => seen[(m as List)[0] as String] = m[1]);
    await Isolate.spawn(_engine, [
      report.sendPort,
      served.sendPort,
      dir,
      stage,
    ], onExit: exited.sendPort);
    await exited.first;
    model.attached.remove('x');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    report.close();
    exited.close();
    return seen;
  }

  Future<CommunityStore> recoveryStore() async {
    final store = await CommunityStore.open(scopeRoot: '${'$dir/community.db'}.scope', 
      path: '$dir/community.db',
      factory: databaseFactoryFfi,
    );
    OrphanDbRecovery.recoverExchange = (family) =>
        LocalDatabaseExchange.recover(family, store: store);
    return store;
  }

  Future<void> expectExactly({
    required bool published,
    required CommunityStore store,
  }) async {
    expect(_sha(path), published ? preparedSha : previousSha);
    final db = sqlite.sqlite3.open(path);
    expect(db.select('PRAGMA integrity_check').single.values.single, 'ok');
    expect(
      db.select('SELECT count(*) AS n FROM t').single['n'],
      published ? 1 : _rows,
    );
    db.close();
    expect(
      File('$path.exchange.json').existsSync(),
      isFalse,
      reason: 'journal finished',
    );
    expect(
      dir.isEmpty
          ? <String>[]
          : Directory(dir)
                .listSync()
                .map((e) => e.path)
                .where((p) => p.contains('.exchange-')),
      isEmpty,
      reason: 'no backup or recovery copy left',
    );
    final dataset = await store.localDatasetId();
    if (published) {
      expect(dataset, isNot('old-dataset'));
    } else {
      expect(dataset, 'old-dataset');
    }
    expect(
      await until(
        () =>
            openDbFiles(dir).where((f) => !f.contains('community.db')).isEmpty,
      ),
      isTrue,
    );
    expect(model.of('x'), isEmpty);
    expect(
      model.of('reclaimer'),
      isEmpty,
      reason: 'the handed-over scope was released after the recovery',
    );
  }

  test(
    '10 source/destination: the engine ends in the middle of the snapshot copy',
    () async {
      final seen = await end('source');
      expect(seen['ending'], isTrue, reason: 'ended during the copy');
      expect(
        await until(
          () async =>
              await HelperExitObserver.state(seen['host'] as String) ==
              'exited',
        ),
        isTrue,
      );
      releaseDeadEngineHostLocks(dir);
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(model.of('x'), isEmpty);
      expect(_sha(path), previousSha, reason: 'the source is untouched');
      final partial = sqlite.sqlite3.open('$path.import-undo-pending-x.db');
      expect(
        partial.select('PRAGMA integrity_check').single.values.single,
        'ok',
      );
      final n =
          partial
                  .select(
                    "SELECT count(*) AS n FROM sqlite_master WHERE name='t'",
                  )
                  .single['n'] ==
              1
          ? partial.select('SELECT count(*) AS n FROM t').single['n'] as int
          : 0;
      expect(
        n,
        lessThan(_rows),
        reason:
            'a half copy, never presented as a backup (no undo slot was named)',
      );
      partial.close();
      expect(
        Directory(
          dir,
        ).listSync().where((e) => e.path.contains('before_import')),
        isEmpty,
      );
      expect(await until(() => openDbFiles(dir).isEmpty), isTrue);
    },
  );

  test(
    '10 ATTACH: the engine ends mid-transaction of a copy through ATTACH',
    () async {
      final seen = await end('attach');
      expect(
        await until(
          () async =>
              await HelperExitObserver.state(seen['host'] as String) ==
              'exited',
        ),
        isTrue,
      );
      releaseDeadEngineHostLocks(dir);
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(_sha(path), previousSha);
      final out = sqlite.sqlite3.open('$dir/attach-out.db');
      expect(out.select('PRAGMA integrity_check').single.values.single, 'ok');
      expect(
        out
            .select("SELECT count(*) AS n FROM sqlite_master WHERE name='copy'")
            .single['n'],
        0,
        reason: 'rolled back',
      );
      out.close();
      expect(await until(() => openDbFiles(dir).isEmpty), isTrue);
    },
  );

  for (final c in [
    (stage: 'prepared', published: false),
    (stage: 'publishing-before-rename', published: false),
    (stage: 'publishing-after-rename', published: true),
  ]) {
    test(
      '10 publish: the engine ends at ${c.stage}; the reclaim hands the exchange over and the recovery '
      'leaves exactly the ${c.published ? 'published' : 'previous'} file',
      () async {
        final seen = await end(c.stage);
        final journal =
            jsonDecode(File('$path.exchange.json').readAsStringSync()) as Map;
        expect(
          journal['stage'],
          c.stage == 'prepared' ? 'prepared' : 'publishing',
        );
        expect(
          await until(
            () async =>
                await HelperExitObserver.state(seen['host'] as String) ==
                'exited',
          ),
          isTrue,
        );
        releaseDeadEngineHostLocks(dir);
        final store = await recoveryStore();
        expect(await OrphanDbRecovery.reclaim(path), isTrue);
        expect(
          model.events.where((e) => e.startsWith('adopt:x->reclaimer')),
          hasLength(1),
        );
        await expectExactly(published: c.published, store: store);
      },
    );
  }

  test(
    '10 close failure: while the helper whose close failed lives, the exchange stays held and nothing is '
    'touched; once it ended, its exit proves the handle and the recovery completes',
    () async {
      final proxy = await ObserverProxy.start(path, const Duration(seconds: 3));
      try {
        final seen = await end('close-failed');
        final host = seen['host'] as String;
        final journalBefore = File('$path.exchange.json').readAsStringSync();
        releaseDeadEngineHostLocks(dir);
        final store = await recoveryStore();
        // The helper lives on (its evidence not accepted yet); the failed handle is not proven.
        expect(await HelperExitObserver.state(host), 'watching');
        expect(await OrphanDbRecovery.reclaim(path), isFalse);
        expect(
          model.events.where((e) => e.startsWith('adopt:')),
          isEmpty,
          reason: 'no adopt without proof',
        );
        expect(
          model.of('x').where((l) => l.startsWith('borrowed:')),
          hasLength(1),
        );
        expect(
          File('$path.exchange.json').readAsStringSync(),
          journalBefore,
          reason: 'journal untouched',
        );
        expect(_sha(path), previousSha, reason: 'DB untouched');
        // It ends (evidence accepted); its exit is the proof for the handle whose close failed.
        expect(
          await until(
            () async => await HelperExitObserver.state(host) == 'exited',
            timeout: const Duration(seconds: 12),
          ),
          isTrue,
        );
        expect(await OrphanDbRecovery.reclaim(path), isTrue);
        await expectExactly(published: false, store: store);
        final prepared = (await HelperExitObserver.record(host))['prepared'];
        expect(
          prepared,
          isA<Map>(),
          reason: 'the evidence was handed over before it ended',
        );
      } finally {
        proxy.stop();
      }
    },
  );
}
