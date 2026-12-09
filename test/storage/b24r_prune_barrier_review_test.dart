// Reviewer(sol) b24-62b8e296 P2 evidence test, brought in (source: .team/reviews/b24-62b8e296-evidence/prune_barrier_review_test.dart).
// ignore_for_file: avoid_print
// Adapted (Opus, b24-62b8e296 fix): the six-round test's scope also answers native's referencedHosts
// (_NativeModelScope) — the evidence GC no longer trusts the detached list; everything else unchanged.
// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2-4 (Astra astra-orphandb.md "P10 판단", contracts 1-7): once the isolate that created a SQLite helper has
// exited, the helper closes everything it holds (every family, community and temporary DBs, transactions
// rolled back, cursors finalized), settles its raw workers, hands its evidence to the exit observer and
// ends. Native leases are still returned only through the reclaim (claim + evidence). Real helpers, real
// files; native leases modelled by [_Scope]. The engine isolates here turn self-cleanup on (Android default).
import '../support/darwin_host_storage.dart';
import '../support/open_fd_probe.dart';
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'dart:ui' show IsolateNameServer;

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common/src/mixin/factory.dart'
    show SqfliteInvokeHandler;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart'
    show SqfliteIsolate, srSelfCleanupOnCreatorExit;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/orphan_db_recovery.dart';

class _Scope implements ReceiptLeaseSource {
  _Scope(this.rows);
  final List<Map<String, Object?>> rows;
  final finished = <({String host, List<int> ids, List<int> workers})>[];
  @override
  Future<List<Map<String, Object?>>> detachedOwners(String family) async => [
    for (final r in rows) {...r},
  ];
  @override
  Future<int> releaseDetached(String owner, String family) =>
      throw UnsupportedError('receipt_required');
  @override
  Future<int> finish(
    ReclaimClaim claim,
    String owner,
    String family,
    String hostId,
    List<int> closedIds, {
    List<int> closedWorkers = const [],
    List<int> closedReservations = const [],
  }) async {
    finished.add((host: hostId, ids: closedIds, workers: closedWorkers));
    final row = rows.firstWhere((r) => r['owner'] == owner);
    bool gone(Object? e, List<int> ids) =>
        e is Map && e['host'] == hostId && ids.contains(e['id']);
    row['handles'] = [
      for (final h in row['handles'] as List)
        if (!gone(h, closedIds)) h,
    ];
    row['workers'] = [
      for (final w in (row['workers'] as List?) ?? const [])
        if (!gone(w, closedWorkers)) w,
    ];
    if ((row['handles'] as List).isEmpty && (row['workers'] as List).isEmpty) {
      rows.remove(row);
    }
    return closedIds.length * 2 + closedWorkers.length;
  }
}

/// The native ledger's own answer (DatabaseBridge.referencedHosts): every host its rows name, no engine
/// waiting at a file-queue barrier, no claim running (Reviewer(sol) b24-62b8e296 P2: the evidence GC asks
/// native, never the detached list).
class _NativeModelScope extends _Scope implements HostReferenceSource {
  _NativeModelScope(super.rows);
  @override
  Future<Map<String, Object?>> referencedHosts() async => {
    'hosts': [
      for (final r in rows)
        for (final key in ['handles', 'reservations', 'workers'])
          for (final e in (r[key] as List?) ?? const [])
            if (e is Map) e['host'],
    ],
    'detaching': 0,
    'claims': 0,
  };
}

List<String> _fds(String dir) {
  if (Platform.isMacOS) { return OpenFdProbe.directory(dir); }
  final out = <String>[];
  for (final e in Directory('/proc/self/fd').listSync(followLinks: false)) {
    try {
      final t = Link(e.path).targetSync();
      if (t.startsWith(dir) && RegExp(r'\.db(-wal|-shm)?$').hasMatch(t)) {
        out.add(t);
      }
    } catch (_) {}
  }
  return out;
}

Future<bool> _until(Future<bool> Function() check, {int seconds = 10}) async {
  final until = DateTime.now().add(Duration(seconds: seconds));
  while (DateTime.now().isBefore(until)) {
    if (await check()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  return check();
}

Map<String, Object?> _slowEntry(Object? a) {
  final args = a as List;
  final db = sqlite.sqlite3.open(
    args[0] as String,
    mode: sqlite.OpenMode.readOnly,
  );
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < (args[1] as int)) {}
  final n = db.select('SELECT COUNT(*) AS n FROM t').single['n'];
  db.close();
  return {
    'rows': [
      {'n': n},
    ],
    'closed': true,
  };
}

/// A root (an engine): opens its DBs through its own helper, leaves them in [mode], reports and ends.
Future<void> _root(List<Object> a) async {
  final ready = a[0] as SendPort, dir = a[1] as String, owner = a[2] as String;
  final mode = a[3] as String;
  srSelfCleanupOnCreatorExit = true;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer(owner),
  );
  final invoke = factory as SqfliteInvokeHandler;
  final personal = await factory.openDatabase(
    '$dir/standalone_reports.db',
    options: OpenDatabaseOptions(singleInstance: false),
  );
  final community = await factory.openDatabase(
    '$dir/community.db',
    options: OpenDatabaseOptions(singleInstance: false),
  );
  final id = (personal as SqfliteDatabase).id!;
  final host =
      (await SqfliteIsolate(
                sendPort: OrphanDbRecovery.lookupHelper(owner)!,
              ).handle(const FfiMethodCall('srHost'))
              as Map)['hostId']
          as String;
  int? workerId;
  switch (mode) {
    case 'busy':
      await personal.insert('t', {'v': 1}); // committed
      await community.insert('c', {'v': 1});
      final mem = await factory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      await mem.execute('CREATE TABLE m(v)');
      await personal.execute("ATTACH DATABASE '$dir/temp.db' AS tmp");
      await personal.execute('BEGIN IMMEDIATE');
      await personal.insert('t', {'v': 99}); // never committed
      await invoke.invokeMethod<dynamic>('query', {
        'id': id,
        'sql': 'SELECT v FROM t',
        'arguments': <Object>[],
        'cursorPageSize': 1,
        'transactionId': -1,
      });
      // Queued behind the abandoned transaction: must not block the cleanup.
      unawaited(
        invoke
            .invokeMethod<dynamic>('execute', {
              'id': id,
              'sql': 'INSERT INTO t(v) VALUES(7)',
            })
            .catchError((_) => null),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
    case 'worker':
      final helper = SqfliteIsolate(
        sendPort: OrphanDbRecovery.lookupHelper(owner)!,
      );
      workerId =
          (await helper.handle(const FfiMethodCall('srRawRegister'))
                  as Map)['workerId']
              as int;
      final openBefore = _fds(dir).length;
      unawaited(
        helper
            .handle(
              FfiMethodCall('srRawStart', {
                'workerId': workerId,
                'path': '$dir/standalone_reports.db',
                'entry': _slowEntry,
                'args': ['$dir/standalone_reports.db', 2500],
              }),
            )
            .catchError((_) => null),
      );
      // Wait for the worker's own open (one more fd) instead of sleeping.
      if (!await _until(() async => _fds(dir).length > openBefore)) {
        throw StateError('raw worker did not open $dir/standalone_reports.db');
      }
    case 'idle':
      ready.send([host, id, null]);
      await Future<void>.delayed(const Duration(seconds: 3));
      await personal.insert('t', {'v': 5}); // still usable after idling
      await personal.close();
      await community.close();
      ready.send('done');
      return;
  }
  ready.send([host, id, workerId]);
  Isolate.exit();
}


class _BarrierScope extends _Scope {
 _BarrierScope(super.rows);bool attached=true;
 @override Future<List<Map<String,Object?>>> detachedOwners(String f)async=>attached?[]:super.detachedOwners(f);
}
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String dir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('b24-');
    dir = root.path;
    configureDarwinHostForTest();
    sqfliteFfiInit();
    final p = await databaseFactoryFfiNoIsolate.openDatabase(
      '$dir/standalone_reports.db',
    );
    await p.execute('PRAGMA journal_mode=WAL');
    await p.execute('CREATE TABLE t(v)');
    await p.close();
    final c = await databaseFactoryFfiNoIsolate.openDatabase(
      '$dir/community.db',
    );
    await c.execute('PRAGMA journal_mode=WAL');
    await c.execute('CREATE TABLE c(v)');
    await c.close();
    OrphanDbRecovery.sink = (_) {};
  });

  tearDown(() async {
    OrphanDbRecovery.sink = null;
    await root.delete(recursive: true);
  });

  Future<({String host, int id, int? worker})> start(
    String owner,
    String mode,
  ) async {
    final ready = ReceivePort(), exited = ReceivePort();
    await Isolate.spawn(_root, [
      ready.sendPort,
      dir,
      owner,
      mode,
    ], onExit: exited.sendPort);
    final r = await ready.first as List;
    await exited.first;
    ready.close();
    exited.close();
    return (host: r[0] as String, id: r[1] as int, worker: r[2] as int?);
  }


  test('review startup pruning preserves evidence while the native owner is still attached at its file barrier',()async{
    final d=await start('review-prune-barrier','busy');final path='$dir/standalone_reports.db';
    expect(await _until(()async=>(await HelperExitObserver.record(d.host))['exited']==true),isTrue);
    final before=await HelperExitObserver.record(d.host);
    final src=_BarrierScope([{'owner':'review-prune-barrier','handles':[{'host':d.host,'id':d.id}],'reservations':<Object>[],'workers':<Object>[],'provable':true}]);
    final oldSource=OrphanDbRecovery.source,oldFamilies=OrphanDbRecovery.startupFamilies;
    OrphanDbRecovery.source=src;OrphanDbRecovery.startupFamilies=()async=>[path];
    try{
      // Native detachedOwners excludes an owner until its already queued file work and detach barrier finish.
      await OrphanDbRecovery.reclaimAtEngineStart();
      final after=await HelperExitObserver.record(d.host);
      src.attached=false;
      final recovered=await OrphanDbRecovery.reclaim(path);
      print('REVIEW prune before native barrier: beforeExited=${before["exited"]} afterExited=${after["exited"]} recoveredAfterDetach=$recovered fd=${_fds(dir).length}');
      expect(before['exited'],isTrue);expect(after['exited'],isTrue,reason:'not detached is not proof of no lease references');
      expect(recovered,isTrue);
    }finally{OrphanDbRecovery.source=oldSource;OrphanDbRecovery.startupFamilies=oldFamilies;}
  });
  test(
    'self-cleanup: every DB of the ended root (personal, community, in-memory, ATTACH) is closed, the '
    'transaction rolled back, the cursor finalized and queued SQL dropped; evidence handed over, helper gone',
    () async {
      final d = await start('p10-busy', 'busy');
      expect(
        await _until(
          () async => await HelperExitObserver.state(d.host) == 'exited',
        ),
        isTrue,
        reason: 'ended within 10 s without any reclaim or Busy',
      );
      expect(_fds(dir), isEmpty);
      final record = await HelperExitObserver.record(d.host);
      final prepared = record['prepared'] as Map;
      expect(prepared['closedIds'], contains(d.id));
      expect(
        IsolateNameServer.lookupPortByName('${sqliteHelperPortPrefix}p10-busy'),
        isNull,
      );
      final p = await databaseFactoryFfiNoIsolate.openDatabase(
        '$dir/standalone_reports.db',
      );
      expect(await p.rawQuery('SELECT v FROM t ORDER BY v'), [
        {'v': 1},
      ], reason: 'committed kept; uncommitted 99 and queued 7 never written');
      expect(
        (await p.rawQuery('PRAGMA integrity_check')).single.values.single,
        'ok',
      );
      await p.close();
    },
  );

  test(
    'a running raw worker is awaited (never killed); late requests through the old port are refused '
    'meanwhile; its own close is the evidence the reclaim returns the worker guard with',
    () async {
      final d = await start('p10-worker', 'worker');
      final helper = SqfliteIsolate(
        sendPort: OrphanDbRecovery.lookupHelper('p10-worker')!,
      );
      // Quiescing while the worker runs: nothing new is accepted.
      for (final call in [
        FfiMethodCall('openDatabase', {
          'path': '$dir/standalone_reports.db',
          'singleInstance': false,
        }),
        FfiMethodCall('execute', {'id': d.id, 'sql': 'COMMIT'}),
        const FfiMethodCall('srRawRegister'),
        FfiMethodCall('srOpenReserve', {'path': '$dir/x.db'}),
      ]) {
        await expectLater(
          helper.handle(call),
          throwsA(predicate((e) => '$e'.contains('sr_quiesced'))),
          reason: call.method,
        );
      }
      expect(await HelperExitObserver.state(d.host), 'watching');
      expect(
        await _until(
          () async => await HelperExitObserver.state(d.host) == 'exited',
        ),
        isTrue,
      );
      final prepared =
          (await HelperExitObserver.record(d.host))['prepared'] as Map;
      expect((prepared['workers'] as Map)['${d.worker}'], 'closed');
      expect(_fds(dir), isEmpty);
      final src = _Scope([
        {
          'owner': 'p10-worker',
          'handles': [
            {'host': d.host, 'id': d.id},
          ],
          'reservations': <Object>[],
          'workers': [
            {'host': d.host, 'id': d.worker},
          ],
          'provable': true,
        },
      ]);
      OrphanDbRecovery.source = src;
      expect(
        await OrphanDbRecovery.reclaim('$dir/standalone_reports.db'),
        isTrue,
      );
      expect(src.finished.single.ids, [d.id]);
      expect(src.finished.single.workers, [d.worker]);
    },
  );

  test(
    'an abnormal helper exit without handed-over evidence never returns a raw worker guard',
    () async {
      // A helper without self-cleanup (P9 helper), killed: its exit is observed, nothing was prepared.
      final ready = ReceivePort(), exited = ReceivePort();
      await Isolate.spawn(_plainRootWithWorker, [
        ready.sendPort,
        dir,
      ], onExit: exited.sendPort);
      final r = await ready.first as List;
      await exited.first;
      final host = r[0] as String, worker = r[1] as int;
      final helper = SqfliteIsolate(
        sendPort: OrphanDbRecovery.lookupHelper('p10-abnormal')!,
      );
      final control =
          await helper.handle(const FfiMethodCall('srControl')) as List;
      final gone = ReceivePort();
      Isolate(
          control[0] as SendPort,
          terminateCapability: control[1] as Capability,
        )
        ..addOnExitListener(gone.sendPort)
        ..kill(priority: Isolate.immediate);
      await gone.first;
      expect(await HelperExitObserver.state(host), 'exited');
      final src = _Scope([
        {
          'owner': 'p10-abnormal',
          'handles': <Object>[],
          'reservations': <Object>[],
          'workers': [
            {'host': host, 'id': worker},
          ],
          'provable': true,
        },
      ]);
      OrphanDbRecovery.source = src;
      await OrphanDbRecovery.reclaim('$dir/standalone_reports.db');
      expect(
        src.finished.expand((f) => f.workers),
        isEmpty,
        reason: 'the helper exit is not evidence for its child worker',
      );
      // Let the (separate) worker finish before the directory goes.
      await Future<void>.delayed(const Duration(seconds: 3));
    },
  );

  test(
    'an external reclaim overlapping the self-cleanup: each handle is closed once, the reclaim gets a '
    'consistent answer (closed / closed before, or the exit evidence) and no error',
    () async {
      final ready = ReceivePort(), exited = ReceivePort();
      await Isolate.spawn(_root, [
        ready.sendPort,
        dir,
        'p10-race',
        'busy',
      ], onExit: exited.sendPort);
      final r = await ready.first as List;
      final host = r[0] as String, id = r[1] as int;
      final helper = SqfliteIsolate(
        sendPort: OrphanDbRecovery.lookupHelper('p10-race')!,
      );
      await exited.first; // the root just ended: race the self-cleanup
      Map? receipt;
      try {
        receipt =
            await helper
                    .handle(
                      FfiMethodCall('srQuiesceClose', {
                        'operationId': 'race',
                        'family': '$dir/standalone_reports.db',
                        'ids': [id],
                      }),
                    )
                    .timeout(const Duration(seconds: 3))
                as Map;
      } on TimeoutException {
        receipt =
            null; // the helper had already ended: the exit evidence answers instead
      }
      if (receipt != null) {
        expect(const {
          'closed',
          'closed_before',
        }, contains((receipt['status'] as Map)['$id']));
      }
      expect(
        await _until(
          () async => await HelperExitObserver.state(host) == 'exited',
        ),
        isTrue,
      );
      expect(_fds(dir), isEmpty);
    },
  );

  test(
    'six ended roots (personal + community each): helpers and DB files do not accumulate, and the '
    'engine-start reclaim consumes the leases and the observer records',
    () async {
      final src = _NativeModelScope([]);
      OrphanDbRecovery.source = src;
      for (var round = 0; round < 6; round++) {
        final owner = 'p10-round-$round';
        final d = await start(owner, 'busy');
        src.rows.add({
          'owner': owner,
          'handles': [
            {'host': d.host, 'id': d.id},
          ],
          'reservations': <Object>[],
          'workers': <Object>[],
          'provable': true,
        });
        expect(
          await _until(
            () async => await HelperExitObserver.state(d.host) == 'exited',
          ),
          isTrue,
          reason: 'round $round',
        );
        expect(_fds(dir), isEmpty, reason: 'round $round');
        expect(OrphanDbRecovery.lookupHelper(owner), isNull);
      }
      // The next engine starts: its reclaim returns every ended engine's lease with the exit evidence.
      OrphanDbRecovery.startupFamilies = () async => [
        '$dir/standalone_reports.db',
      ];
      addTearDown(() => OrphanDbRecovery.startupFamilies = null);
      await OrphanDbRecovery.reclaimAtEngineStart();
      expect(src.rows, isEmpty, reason: 'all six owners finished');
      expect(src.finished, hasLength(6));
      final after = await HelperExitObserver.counts();
      expect(
        after['exited'],
        0,
        reason:
            'no lease references an ended helper any more: every exit record consumed',
      );
      expect(after['prepared'], 0);
    },
  );

  test('a live root that idles keeps its helper and DBs', () async {
    final ready = ReceivePort();
    await Isolate.spawn(_root, [ready.sendPort, dir, 'p10-idle', 'idle']);
    final inbox = StreamIterator(ready);
    await inbox.moveNext();
    final host = (inbox.current as List)[0] as String;
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(await HelperExitObserver.state(host), 'watching');
    await inbox.moveNext();
    expect(inbox.current, 'done', reason: 'its DB stayed usable while idle');
    ready.close();
  });
}

/// A root whose helper has no self-cleanup (P9 helper): registers and starts a slow raw worker, then ends.
Future<void> _plainRootWithWorker(List<Object> a) async {
  final ready = a[0] as SendPort, dir = a[1] as String;
  srSelfCleanupOnCreatorExit = false;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer('p10-abnormal'),
  );
  await factory.getDatabasesPath(); // creates the helper
  final helper = SqfliteIsolate(
    sendPort: OrphanDbRecovery.lookupHelper('p10-abnormal')!,
  );
  final host =
      (await helper.handle(const FfiMethodCall('srHost')) as Map)['hostId']
          as String;
  final worker =
      (await helper.handle(const FfiMethodCall('srRawRegister'))
              as Map)['workerId']
          as int;
  final openBefore = _fds(dir).length;
  unawaited(
    helper
        .handle(
          FfiMethodCall('srRawStart', {
            'workerId': worker,
            'path': '$dir/standalone_reports.db',
            'entry': _slowEntry,
            'args': ['$dir/standalone_reports.db', 2000],
          }),
        )
        .catchError((_) => null),
  );
  // Wait for the worker's own open (one more fd) instead of sleeping.
  if (!await _until(() async => _fds(dir).length > openBefore)) {
    throw StateError('raw worker did not open $dir/standalone_reports.db');
  }
  ready.send([host, worker]);
  Isolate.exit();
}
