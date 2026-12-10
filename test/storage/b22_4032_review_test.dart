// ignore_for_file: implementation_imports, depend_on_referenced_packages
// Reviewer(sol) b22-4040ed2d + "재검수 4032dd72" tests, brought in as a regression test (.team/reviews/b22-4032dd72-evidence/live_failed_close_review_test.dart; superset of b22_4040_review_test).
// ignore_for_file: avoid_print, annotate_overrides, unnecessary_underscores, curly_braces_in_flow_control_structures, duplicate_import, unnecessary_import
// B2-2 (Astra astra-orphandb.md 구현 방식 결정 3): PlateGroupSql's raw sqlite3 worker is managed by the engine's
// SQLite helper (pinned sqflite_common_ffi, SR patch P7). Real helpers and worker isolates; files via
// /proc/self/fd.
import '../support/darwin_host_storage.dart';
import '../support/open_fd_probe.dart';
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:sqflite_common_ffi/src/sqflite_ffi_impl.dart'
    show SqfliteFfiMethodCallHandler;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart'
    show HelperExitObserver;
import 'package:safetyreport/services/plate_group_sql.dart';

import '../community/fake_account.dart';

class _Receipts implements ReceiptLeaseSource {
  _Receipts(this.rows);
  List<Map<String, Object?>> rows;
  final finished = <({List<int> handles, List<int> workers})>[];
  @override
  Future<List<Map<String, Object?>>> detachedOwners(String family) async =>
      rows;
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
    List<int> closedReservations = const [], // adaptation (B2-3 signature)
  }) async {
    finished.add((handles: closedIds, workers: closedWorkers));
    return (closedIds.length + closedWorkers.length) * 2;
  }
}

List<String> _fds(String path) {
  if (Platform.isMacOS) { return OpenFdProbe.family(path); }
  final out = <String>[];
  for (final e in Directory('/proc/self/fd').listSync(followLinks: false)) {
    try {
      final t = Link(e.path).targetSync();
      if (t == path || t == '$path-wal' || t == '$path-shm') out.add(t);
    } catch (_) {}
  }
  return out;
}

/// A raw reader that holds the file open for [args][1] ms in a Dart loop (interruptible by kill), then closes.
Map<String, Object?> _slowRawEntry(Object? a) {
  final args = a as List;
  final donePort = args.length > 2 ? args[2] as SendPort? : null;
  final db = sqlite.sqlite3.open(
    args[0] as String,
    mode: sqlite.OpenMode.readOnly,
  );
  try {
    final rows = db.select('SELECT COUNT(*) AS n FROM sync_meta');
    final sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < (args[1] as int)) {}
    return {
      'rows': [
        {'n': rows.single['n']},
      ],
      'closed': true,
    };
  } finally {
    db.close();
    donePort?.send(true);
  }
}

typedef _Dead = ({String host, int workerId, int? writerId});

/// An engine that registers (and optionally starts) a managed raw worker, optionally leaves a helper writer
/// mid-transaction, then its root isolate ends.
Future<_Dead> _engine(
  String path,
  String owner, {
  required bool start,
  int holdMs = 1500,
  bool writer = false,
  SendPort? donePort,
}) async {
  final ready = ReceivePort(), exited = ReceivePort();
  await Isolate.spawn(_deadEngine, [
    ready.sendPort,
    path,
    owner,
    start,
    holdMs,
    writer,
    donePort,
  ], onExit: exited.sendPort);
  final r = await ready.first as List;
  await exited.first;
  ready.close();
  exited.close();
  return (host: r[0] as String, workerId: r[1] as int, writerId: r[2] as int?);
}

Future<void> _deadEngine(List<Object?> a) async {
  final ready = a[0] as SendPort, path = a[1] as String, owner = a[2] as String;
  final start = a[3] as bool, holdMs = a[4] as int, writer = a[5] as bool;
  final donePort = a.length > 6 ? a[6] as SendPort? : null;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer(owner),
  );
  final db = await factory.openDatabase(path);
  int? writerId;
  if (writer) {
    await db.execute('BEGIN IMMEDIATE');
    await db.insert('sync_meta', {'key': 'engine_uncommitted', 'value': 'x'});
    writerId = (db as dynamic).id as int;
  } else {
    await db
        .close(); // only the raw worker (and, in the writer case, the writer) stays open
  }
  final helper = SqfliteIsolate(
    sendPort: IsolateNameServer.lookupPortByName(
      '$sqliteHelperPortPrefix$owner',
    )!,
  );
  final reg = await helper.handle(const FfiMethodCall('srRawRegister')) as Map;
  if (start) {
    final openBefore = _fds(path).length;
    // The root dies while its worker runs: the reply is never received here.
    unawaited(
      helper
          .handle(
            FfiMethodCall('srRawStart', {
              'workerId': reg['workerId'],
              'path': path,
              'entry': _slowRawEntry,
              'args': [path, holdMs, donePort],
            }),
          )
          .catchError((_) => null),
    );
    // The helper's 'running' count is set before the worker opens the file, so
    // wait for the worker's own open file in this process instead of sleeping.
    while (_fds(path).length <= openBefore) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }
  ready.send([reg['hostId'], reg['workerId'], writerId]);
  Isolate.exit();
}

SqfliteIsolate _helper(String owner) =>
    SqfliteIsolate(sendPort: OrphanDbRecovery.lookupHelper(owner)!);

/// Until the owner's raw workers are no longer running. A helper ends only after its running workers closed
/// themselves or exited (`srRawQuiesceAll`), so a helper that is gone means the same. Not a time budget: the
/// old 100 polls x 100 ms crashed on `lookupHelper(owner)!` when the helper ended between two polls under load
/// (same cause and fix as b22_raw_worker_test 146ad0dc). A worker that never ends fails by the test timeout.
Future<void> _untilIdle(String owner) async {
  while (true) {
    final port = OrphanDbRecovery.lookupHelper(owner);
    if (port == null) return;
    final s =
        await SqfliteIsolate(sendPort: port).handle(const FfiMethodCall('srRawStats')) as Map;
    if (s['running'] == 0) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String path;
  late OrphanLeaseSource originalSource;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('b22-');
    configureDarwinHostForTest();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(root.path);
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    path = await LocalDbService.getDbPath();
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
    await LocalDbService.closeDb();
    originalSource = OrphanDbRecovery.source;
    OrphanDbRecovery.sink = (_) {};
  });

  tearDown(() async {
    DatabaseStorage.reclaimOrphans = null;
    OrphanDbRecovery.source = originalSource;
    OrphanDbRecovery.sink = null;
    await LocalDbService.closeDb();
    await root.delete(recursive: true);
  });

  Map<String, Object?> workerRow(String owner, _Dead d) => {
    'owner': owner,
    'handles': [
      if (d.writerId != null) {'host': d.host, 'id': d.writerId},
    ],
    'workers': [
      {'host': d.host, 'id': d.workerId},
    ],
    'provable': true,
  };

  test('review live failed close must keep guard until observed exit', () async {
    final owner = 'review-live-failed-close';
    final d = await _engine(path, owner, start: false);
    final exit = ReceivePort();
    Object? failure;
    bool admittedDuringGuard = false;
    final resolved = await DatabaseStorage.resolve(path);
    try {
      await DatabaseStorage.readActivity(
        path,
        () async {
          try {
            await DatabaseStorage.withExchange(path, () async {
              admittedDuringGuard = true;
            });
          } catch (_) {}
          return _helper(owner).handle(
            FfiMethodCall('srRawStart', {
              'workerId': d.workerId,
              'path': path,
              'entry': _heldFailedEntry,
              'args': [path, exit.sendPort],
            }),
          );
        },
        workerHost: d.host,
        workerId: d.workerId,
      );
    } catch (e) {
      failure = e;
    }
    final fdsAfterFailure = _fds(path).length;
    bool exchanged = false;
    try {
      await DatabaseStorage.withExchange(path, () async {
        exchanged = true;
      });
    } catch (_) {}
    print(
      'REVIEW live failed close: scoped=${resolved.family.isNotEmpty} admittedDuringGuard=$admittedDuringGuard bodyFailed=${failure != null} fdAfterFailure=$fdsAfterFailure exchangeAdmitted=$exchanged',
    );
    await exit.first.timeout(const Duration(seconds: 5));
    exit.close();
    expect(_fds(path), isEmpty);
    expect(resolved.family, isNotEmpty);
    expect(admittedDuringGuard, isFalse);
    expect(
      exchanged && fdsAfterFailure > 0,
      isFalse,
      reason:
          'error is not a successful close ACK: guard cannot disappear while the worker still has an open DB',
    );
  });
  test(
    'review safe stop keeps raw protection until its own synchronous close',
    () async {
      final owner = 'review-safe-stop';
      final d = await _engine(path, owner, start: true, holdMs: 3000);
      final src = _Receipts([workerRow(owner, d)]);
      OrphanDbRecovery.source = src;
      bool stopped = false;
      final stop = _helper(owner)
          .handle(FfiMethodCall('srRawStop', {'workerId': d.workerId}))
          .then((s) {
            stopped = true;
            return s;
          });
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(
        stopped,
        isFalse,
        reason: 'stop must wait for the synchronous entry and its own close',
      );
      expect(_fds(path), isNotEmpty);
      final early = await OrphanDbRecovery.reclaim(path);
      expect(early, isFalse);
      expect(src.finished.last.workers, isEmpty);
      final state = await stop.timeout(const Duration(seconds: 10));
      expect(state, 'closed');
      expect(_fds(path), isEmpty);
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(src.finished.last.workers, [d.workerId]);
      print(
        'REVIEW safe stop: before close stopped=false/reclaim=$early; after own close state=$state/fd=${_fds(path).length}/workers=${src.finished.last.workers}',
      );
    },
  );
  test(
    'review two concurrent headless-style roots keep managed results and leave no worker records',
    () async {
      final ports = [ReceivePort(), ReceivePort()],
          exits = [ReceivePort(), ReceivePort()];
      for (var i = 0; i < 2; i++) {
        await Isolate.spawn(_stressEngine, [
          ports[i].sendPort,
          path,
          'review-concurrent-$i',
        ], onExit: exits[i].sendPort);
      }
      final stats = await Future.wait([
        for (final p in ports) p.first.timeout(const Duration(seconds: 30)),
      ]);
      await Future.wait([
        for (final p in exits) p.first.timeout(const Duration(seconds: 5)),
      ]);
      for (final p in [...ports, ...exits]) {
        p.close();
      }
      print('REVIEW concurrent roots: $stats fd=${_fds(path).length}');
      expect(stats, [
        {'records': 0, 'running': 0},
        {'records': 0, 'running': 0},
      ]);
      expect(_fds(path), isEmpty);
    },
  );
  test(
    'review a failed close report is replaced by an actually observed worker exit',
    () async {
      final owner = 'review-failed-exit';
      final d = await _engine(path, owner, start: false);
      final done = ReceivePort();
      await expectLater(
        _helper(owner).handle(
          FfiMethodCall('srRawStart', {
            'workerId': d.workerId,
            'path': path,
            'entry': _failedRawEntry,
            'args': [path, done.sendPort],
          }),
        ),
        throwsA(anything),
      );
      await done.first.timeout(const Duration(seconds: 3));
      done.close();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final settled =
          await _helper(owner).handle(
                FfiMethodCall('srRawSettle', {
                  'workerIds': [d.workerId],
                }),
              )
              as Map;
      final src = _Receipts([workerRow(owner, d)]);
      OrphanDbRecovery.source = src;
      final recovered = await OrphanDbRecovery.reclaim(path);
      print(
        'REVIEW failed report then observed exit: status=${settled["status"]} fd=${_fds(path).length} recovered=$recovered finishes=${src.finished}',
      );
      expect(_fds(path), isEmpty);
      expect(
        (settled['status'] as Map)['${d.workerId}'],
        'exited',
        reason:
            'actual onExit is independent proof even after a failed close report',
      );
      expect(recovered, isTrue);
    },
  );
  test(
    'review stop arriving while spawn is pending still stops its worker',
    () async {
      final unexpectedEntry = File('${root.path}/unexpected-raw-entry');
      final result = ReceivePort(), exit = ReceivePort();
      try {
        await Isolate.spawn(
          _stopWhileSpawnIsPending,
          (path, unexpectedEntry.path, result.sendPort),
          onExit: exit.sendPort,
        );
        final reply = await result.first.timeout(const Duration(seconds: 10));
        await exit.first.timeout(const Duration(seconds: 10));
        expect((reply as Map)['error'], isNull);
        expect(reply['accepted'], {'records': 1, 'running': 1});
        expect(reply['stop'], 'exited');
        expect(reply['start'], contains('sr_raw_exited'));
        expect(reply['retired'], {'records': 0, 'running': 0});
        expect(unexpectedEntry.existsSync(), isFalse);
        expect(_fds(path), isEmpty);
      } finally {
        result.close();
        exit.close();
      }
    },
  );

  test(
    'review helper exit proves its writer but never its live raw worker',
    () async {
      final owner = 'review-mixed-exit';
      final workerDone = ReceivePort();
      try {
        final d = await _engine(
          path,
          owner,
          start: true,
          writer: true,
          holdMs: 7000,
          donePort: workerDone.sendPort,
        );
        final c =
            await _helper(owner).handle(const FfiMethodCall('srControl'))
                as List;
        final exit = ReceivePort();
        final helper = Isolate(
          c[0] as SendPort,
          terminateCapability: c[1] as Capability,
        );
        helper.addOnExitListener(exit.sendPort);
        helper.kill(priority: Isolate.immediate);
        await exit.first.timeout(const Duration(seconds: 3));
        exit.close();
        for (
          var i = 0;
          i < 50 && await HelperExitObserver.state(d.host) != 'exited';
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        final src = _Receipts([workerRow(owner, d)]);
        OrphanDbRecovery.source = src;
        expect(await OrphanDbRecovery.reclaim(path), isTrue);
        print(
          'REVIEW helper exited, raw remains: finish=${src.finished} fd=${_fds(path).length}',
        );
        expect(src.finished.single.handles, [d.writerId]);
        expect(src.finished.single.workers, isEmpty);
        expect(
          _fds(path),
          isNotEmpty,
          reason: 'helper exit did not close the separate raw isolate',
        );
        await workerDone.first.timeout(const Duration(seconds: 20));
        expect(_fds(path), isEmpty);
      } finally {
        workerDone.close();
      }
    },
  );

  test(
    'review 150 fast managed product lookups preserve results and leave no records',
    () async {
      final done = ReceivePort();
      await Isolate.spawn(_stressEngine, [done.sendPort, path]);
      final answer = await done.first.timeout(const Duration(seconds: 30));
      done.close();
      print('REVIEW 150 fast managed product lookups: $answer');
      expect(answer, {'records': 0, 'running': 0});
    },
  );
  test(
    '3: a running raw worker keeps its guard; once it reports its own close, exactly that guard returns',
    () async {
      final d = await _engine(path, 'w-running', start: true, holdMs: 1500);
      final src = _Receipts([workerRow('w-running', d)]);
      OrphanDbRecovery.source = src;
      expect(_fds(path), isNotEmpty, reason: 'the worker still reads');
      expect(await OrphanDbRecovery.reclaim(path), isFalse);
      expect(
        src.finished.single.workers,
        isEmpty,
        reason: 'running: nothing proven',
      );
      await _untilIdle('w-running');
      expect(
        _fds(path),
        isEmpty,
        reason: 'the worker closed its own connection',
      );
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(src.finished.last.workers, [d.workerId]);
    },
  );

  test(
    '6: registered but never started (engine died first): cancelled, and a late start is refused',
    () async {
      final d = await _engine(path, 'w-registered', start: false);
      final src = _Receipts([workerRow('w-registered', d)]);
      OrphanDbRecovery.source = src;
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(src.finished.single.workers, [d.workerId]);
      await expectLater(
        _helper('w-registered').handle(
          FfiMethodCall('srRawStart', {
            'workerId': d.workerId,
            'path': path,
            'entry': _slowRawEntry,
            'args': [path, 10],
          }),
        ),
        throwsA(predicate((e) => '$e'.contains('sr_quiesced'))),
      );
      expect(_fds(path), isEmpty);
    },
  );

  test(
    '4: helper writer + running raw worker: the writer closes now (writes recover), the worker later',
    () async {
      final d = await _engine(
        path,
        'w-mixed',
        start: true,
        holdMs: 9000, // longer than the 5s busy_timeout of the blocked write
        writer: true,
      );
      final src = _Receipts([workerRow('w-mixed', d)]);
      OrphanDbRecovery.source = src;
      DatabaseStorage.reclaimOrphans = OrphanDbRecovery.reclaim;
      await LocalDbService.setMeta('after_mixed', 'v');
      expect(await LocalDbService.getMeta('after_mixed'), 'v');
      expect(await LocalDbService.getMeta('engine_uncommitted'), isNull);
      expect(src.finished.first.handles, [d.writerId]);
      expect(
        src.finished.first.workers,
        isEmpty,
        reason: 'raw protection stays while it runs',
      );
      await LocalDbService.closeDb();
      await _untilIdle('w-mixed');
      src.rows = [
        {
          'owner': 'w-mixed',
          'handles': const [],
          'workers': [
            {'host': d.host, 'id': d.workerId},
          ],
        },
      ];
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(src.finished.last.workers, [d.workerId]);
      expect(_fds(path), isEmpty);
    },
  );

  test(
    // Adaptation (B2-2 fix round 1): a stop no longer kills mid-SQL (immediate kill leaked an open file,
    // .team/evidence/opus-dbunavail/b22r3/immediate-kill-leak.log); it ends after the worker's own close.
    '14: an explicit stop of a running raw lookup waits for its own close, then its exit; no file open',
    () async {
      final d = await _engine(path, 'w-stop', start: true, holdMs: 3000);
      final sw = Stopwatch()..start();
      final state = await _helper('w-stop')
          .handle(FfiMethodCall('srRawStop', {'workerId': d.workerId}))
          .timeout(const Duration(seconds: 10));
      expect(state, 'closed');
      expect(sw.elapsed, lessThan(const Duration(seconds: 10)));
      expect(
        _fds(path),
        isEmpty,
        reason: 'the worker closed its raw connection itself',
      );
      final settled =
          await _helper('w-stop').handle(
                FfiMethodCall('srRawSettle', {
                  'workerIds': [d.workerId, 999],
                }),
              )
              as Map;
      expect((settled['status'] as Map)['${d.workerId}'], 'closed');
      expect((settled['status'] as Map)['999'], 'unknown');
    },
  );

  test(
    '14: managed lookups give the same rows and leave no worker, record or file behind (5 engines)',
    () async {
      for (var round = 0; round < 5; round++) {
        final done = ReceivePort(), exited = ReceivePort();
        await Isolate.spawn(_liveEngine, [
          done.sendPort,
          path,
          'w-live-$round',
        ], onExit: exited.sendPort);
        final r = await done.first as List;
        await exited.first;
        done.close();
        exited.close();
        expect(r[0], r[1], reason: 'managed == unmanaged rows');
        expect(r[2], {'records': 0, 'running': 0});
        expect(_fds(path), isEmpty, reason: 'round $round: nothing left open');
      }
    },
  );
}

Future<void> _stopWhileSpawnIsPending(
  (String, String, SendPort) args,
) async {
  final (path, unexpectedEntry, reply) = args;
  try {
    sqfliteFfiInit();
    final worker = await const FfiMethodCall('srRawRegister').handleImpl() as Map;
    final spec = {'workerId': worker['workerId']};
    // Dispatch both through the real helper handler in one isolate turn.
    // srRawStart runs up to its await of Isolate.spawn before stop runs.
    final start = FfiMethodCall('srRawStart', {
      ...spec,
      'path': path,
      'entry': _recordUnexpectedWorkerEntry,
      'args': (path, unexpectedEntry),
    }).handleImpl().then<String>(
      (_) => 'returned',
      onError: (Object error) => error.toString(),
    );
    final accepted = const FfiMethodCall('srRawStats').handleImpl();
    final stop = FfiMethodCall('srRawStop', spec).handleImpl();
    final acceptedValue = await accepted;
    final stopped = await stop;
    final started = await start;
    await FfiMethodCall('srRawForget', spec).handleImpl();
    final retired = await const FfiMethodCall('srRawStats').handleImpl();
    Isolate.exit(reply, {
      'accepted': acceptedValue,
      'stop': stopped,
      'start': started,
      'retired': retired,
    });
  } catch (error, stack) {
    Isolate.exit(reply, {'error': '$error\n$stack'});
  }
}

Map<String, Object?> _recordUnexpectedWorkerEntry(Object? argument) {
  final (path, marker) = argument as (String, String);
  File(marker).writeAsStringSync('entered');
  final db = sqlite.sqlite3.open(path, mode: sqlite.OpenMode.readOnly);
  try {
    final count = db.select('SELECT COUNT(*) AS n FROM sync_meta').single['n'];
    return {
      'rows': [{'n': count}],
      'closed': true,
    };
  } finally {
    db.close();
  }
}

/// A live engine: its own helper (registered), three managed lookups, the same three unmanaged; closes and ends.
Future<void> _liveEngine(List<Object> a) async {
  final done = a[0] as SendPort, path = a[1] as String, owner = a[2] as String;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer(owner),
  );
  final db = await factory.openDatabase(
    path,
  ); // creates and registers this engine's helper
  const sql = 'SELECT normalize_plate(?) AS k';
  final plates = ['12가3456', ' 서울12가 3456 ', 'abc'];
  final managed = [
    for (final p in plates) await PlateGroupSql.selectAsync(path, sql, [p]),
  ];
  final port = OwnerHelperPortServer.currentPort;
  OwnerHelperPortServer.currentPort = null;
  final unmanaged = [
    for (final p in plates) await PlateGroupSql.selectAsync(path, sql, [p]),
  ];
  OwnerHelperPortServer.currentPort = port;
  final stats = await SqfliteIsolate(
    sendPort: port!,
  ).handle(const FfiMethodCall('srRawStats'));
  await db.close();
  done.send([managed, unmanaged, stats]);
}

Future<void> _stressEngine(List<Object> a) async {
  final done = a[0] as SendPort, path = a[1] as String;
  try {
    configureDarwinHostForTest();
    sqfliteFfiInit();
    final f = createDatabaseFactoryFfi(
      isolatePortServer: OwnerHelperPortServer(
        a.length > 2 ? a[2] as String : 'review-fast',
      ),
    );
    final db = await f.openDatabase(path);
    final h = SqfliteIsolate(sendPort: OwnerHelperPortServer.currentPort!);
    for (var i = 0; i < 150; i++) {
      final rows = await PlateGroupSql.selectAsync(
        path,
        'SELECT normalize_plate(?) AS k',
        ['12가3456'],
      );
      if (rows.length != 1 || rows.single['k'] != '12가3456')
        throw StateError('wrong rows $rows');
    }
    final stats = await h.handle(const FfiMethodCall('srRawStats'));
    await db.close();
    done.send(stats);
  } catch (e, st) {
    done.send('$e $st');
  }
}

Map<String, Object?> _failedRawEntry(Object? a) {
  final args = a as List;
  Isolate.current.addOnExitListener(args[1] as SendPort);
  // The failure report is delivered before native finalizers run on the actual isolate exit.
  final linger = ReceivePort();
  Timer(const Duration(milliseconds: 100), linger.close);
  final db = sqlite.sqlite3.open(
    args[0] as String,
    mode: sqlite.OpenMode.readOnly,
  );
  db.select('SELECT * FROM definitely_missing_review_table');
  return {'rows': const [], 'closed': false};
}

Map<String, Object?> _heldFailedEntry(Object? a) {
  final args = a as List;
  Isolate.current.addOnExitListener(args[1] as SendPort);
  final db = sqlite.sqlite3.open(
    args[0] as String,
    mode: sqlite.OpenMode.readOnly,
  );
  final linger = ReceivePort();
  // Models a close failure: connection stays alive until the worker's actual normal exit.
  Timer(const Duration(seconds: 2), () {
    db.select('SELECT 1');
    linger.close();
  });
  return {'error': 'injected close failure', 'closed': false};
}
