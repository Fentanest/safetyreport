// Reviewer(sol) b23-0dcb5821 "재검수 c781de7c" test, brought in as a regression test (.team/reviews/b23-c781de7c-evidence/delayed_raw_review_test.dart).
// ignore_for_file: avoid_print, annotate_overrides, unnecessary_underscores, curly_braces_in_flow_control_structures, unused_import, duplicate_import, unnecessary_import
// ignore_for_file: implementation_imports, depend_on_referenced_packages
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
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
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
    List<int> closedReservations = const [],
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
  final db = sqlite.sqlite3.open(
    args[0] as String,
    mode: sqlite.OpenMode.readOnly,
  );
  final rows = db.select('SELECT COUNT(*) AS n FROM sync_meta');
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < (args[1] as int)) {}
  db.close();
  return {
    'rows': [
      {'n': rows.single['n']},
    ],
    'closed': true,
  };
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
}) async {
  final ready = ReceivePort(), exited = ReceivePort();
  await Isolate.spawn(_deadEngine, [
    ready.sendPort,
    path,
    owner,
    start,
    holdMs,
    writer,
  ], onExit: exited.sendPort);
  final r = await ready.first as List;
  await exited.first;
  ready.close();
  exited.close();
  return (host: r[0] as String, workerId: r[1] as int, writerId: r[2] as int?);
}

Future<void> _deadEngine(List<Object> a) async {
  final ready = a[0] as SendPort, path = a[1] as String, owner = a[2] as String;
  final start = a[3] as bool, holdMs = a[4] as int, writer = a[5] as bool;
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
              'args': [path, holdMs],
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

/// Fault injection (B2-2 fix round 2): rows come back with `closed: false` while the raw connection is still
/// open; the worker closes it 1500 ms later and only then exits.
Map<String, Object?> _rowsWithoutCloseEntry(Object? a) {
  final path = (a as List)[0] as String;
  final db = sqlite.sqlite3.open(path, mode: sqlite.OpenMode.readOnly);
  final rows = db.select('SELECT COUNT(*) AS n FROM sync_meta');
  Timer(const Duration(milliseconds: 1500), db.close);
  return {
    'rows': [
      {'n': rows.single['n']},
    ],
    'closed': false,
  };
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

  test(
    'review delayed reclaim retains the raw close proof beyond helper retirement',
    () async {
      final owner = 'review-finished-raw-retirement';
      final d = await _engine(path, owner, start: true, holdMs: 1200);
      final src = _Receipts([workerRow(owner, d)]);
      OrphanDbRecovery.source = src;
      // Leave it idle past the P9 grace; a user may reopen the app much later than two seconds.
      await Future<void>.delayed(const Duration(seconds: 5));
      final state = await HelperExitObserver.state(d.host);
      final recovered = await OrphanDbRecovery.reclaim(path);
      print(
        'REVIEW delayed raw reclaim: helper=$state portPresent=${OrphanDbRecovery.lookupHelper(owner) != null} fd=${_fds(path).length} recovered=$recovered workerProofs=${src.finished.map((f) => f.workers).toList()}',
      );
      expect(_fds(path), isEmpty);
      expect(
        recovered,
        isTrue,
        reason:
            'the worker closed, but helper retirement must not destroy its only durable close receipt',
      );
      expect(src.finished.last.workers, [d.workerId]);
    },
  );
  test(
    'a worker whose own close failed answers only after its observed exit (rows too): the caller never '
    'gets its result while the raw file is open',
    () async {
      final d = await _engine(path, 'w-rows-no-close', start: false);
      final sw = Stopwatch()..start();
      final rows =
          await _helper('w-rows-no-close').handle(
                FfiMethodCall('srRawStart', {
                  'workerId': d.workerId,
                  'path': path,
                  'entry': _rowsWithoutCloseEntry,
                  'args': [path],
                }),
              )
              as List;
      expect(rows, hasLength(1));
      expect(
        _fds(path),
        isEmpty,
        reason:
            'answered after the worker exited, never while its connection was open',
      );
      expect(sw.elapsed, greaterThan(const Duration(milliseconds: 1400)));
      final settled =
          await _helper('w-rows-no-close').handle(
                FfiMethodCall('srRawSettle', {
                  'workerIds': [d.workerId],
                }),
              )
              as Map;
      expect((settled['status'] as Map)['${d.workerId}'], 'exited');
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
    '14: an explicit stop of a running raw lookup waits for its own close (never killed mid-SQL), then its exit; no file open',
    () async {
      // B2-2 fix round 1: an immediate kill can land between an FFI open/prepare and its native finalizer
      // attach and leave the file open after the exit (.team/evidence/opus-dbunavail/b22r3/
      // immediate-kill-leak.log). The stop now takes effect after the worker's synchronous work.
      final d = await _engine(path, 'w-stop', start: true, holdMs: 3000);
      final sw = Stopwatch()..start();
      final state = await _helper('w-stop')
          .handle(FfiMethodCall('srRawStop', {'workerId': d.workerId}))
          .timeout(const Duration(seconds: 10));
      expect(state, 'closed', reason: 'its own close receipt, then its exit');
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
