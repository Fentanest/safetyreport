// Reviewer(sol) b21-c97b3db0 "재검수 fd01b2d3" test, brought in as a regression test (.team/reviews/b21-fd01b2d3-evidence/).
// ignore_for_file: avoid_print, annotate_overrides, curly_braces_in_flow_control_structures
// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2-1 fix round 1 (Reviewer(sol) b21-c97b3db0): the retry range, a waiter's claim, path aliases of a
// quiesced family, and the helper exit observer that outlives the engine root. Real FFI helpers and files.
import '../support/darwin_host_storage.dart';
import '../support/open_fd_probe.dart';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common/src/mixin/factory.dart'
    show SqfliteInvokeHandler;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

import '../community/fake_account.dart';

class _Receipts implements ReceiptLeaseSource {
  _Receipts(this.rows);
  List<Map<String, Object?>> rows;
  final finished = <(String, String, List<int>)>[];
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
    List<int> closedWorkers = const [], // adaptation (B2-2 signature)
    List<int> closedReservations = const [], // adaptation (B2-3 signature)
  }) async {
    finished.add((owner, hostId, closedIds));
    rows = [];
    return closedIds.length * 2;
  }
}

/// Busy first (someone alive holds the claim), then free after that caller finished normally — or, with
/// [inherited], handed over because that caller died mid-way.
class _WaitThenFree implements ReclaimClaims {
  _WaitThenFree({this.inherited = false});
  final bool inherited;
  int calls = 0;
  final released = <int>[];
  @override
  Future<ReclaimClaim?> acquire(String family) async => ++calls == 1
      ? null
      : ReclaimClaim('c$calls', 'op$calls', takeover: inherited);
  @override
  Future<void> release(ReclaimClaim claim, int count) async =>
      released.add(count);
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

typedef _Dead = ({String host, int id});

Future<_Dead> _engine(String path, String owner, {bool cursor = false}) async {
  final ready = ReceivePort(), exited = ReceivePort();
  await Isolate.spawn(_deadEngine, [
    ready.sendPort,
    path,
    owner,
    cursor,
  ], onExit: exited.sendPort);
  final id = await ready.first as int;
  await exited.first; // the root is gone; its helper lives on
  ready.close();
  exited.close();
  final host =
      (await SqfliteIsolate(
                sendPort: OrphanDbRecovery.lookupHelper(owner)!,
              ).handle(const FfiMethodCall('srHost'))
              as Map)['hostId']
          as String;
  return (host: host, id: id);
}

Future<void> _deadEngine(List<Object> a) async {
  final ready = a[0] as SendPort, path = a[1] as String, owner = a[2] as String;
  final cursor = a[3] as bool;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer(owner),
  );
  final db = await openAppDatabase(
    path,
    factory: factory,
    singleInstance: false,
  );
  final id = (db as SqfliteDatabase).id!;
  await db.execute('BEGIN IMMEDIATE');
  await db.insert('sync_meta', {'key': 'engine_uncommitted', 'value': 'x'});
  if (cursor) {
    await (factory as SqfliteInvokeHandler).invokeMethod<dynamic>('query', {
      'id': id,
      'sql': 'SELECT key FROM sync_meta',
      'arguments': <Object>[],
      'cursorPageSize': 1,
      'transactionId': -1,
    });
  }
  ready.send(id);
  Isolate.exit();
}

Future<void> _killHelper(String owner) async {
  final helper = SqfliteIsolate(
    sendPort: OrphanDbRecovery.lookupHelper(owner)!,
  );
  final control = await helper.handle(const FfiMethodCall('srControl')) as List;
  final isolate = Isolate(
    control[0] as SendPort,
    terminateCapability: control[1] as Capability,
  );
  final gone = ReceivePort();
  isolate.addOnExitListener(gone.sendPort);
  isolate.kill(priority: Isolate.immediate);
  await gone.first.timeout(const Duration(seconds: 5));
  gone.close();
}

class _PartialReceipts extends _Receipts {
  _PartialReceipts(super.rows);
  @override
  Future<int> finish(
    ReclaimClaim claim,
    String owner,
    String family,
    String host,
    List<int> ids, {
    List<int> closedWorkers = const [], // adaptation (B2-2 signature)
    List<int> closedReservations = const [], // adaptation (B2-3 signature)
  }) async {
    finished.add((owner, host, ids));
    rows = [
      for (final row in rows)
        {
          ...row,
          'handles': [
            for (final h in row['handles'] as List)
              if (!(h is Map && h['host'] == host && ids.contains(h['id']))) h,
          ],
        },
    ];
    return ids.length * 2;
  }
}

class _FinishDuringAcquire implements ReclaimClaims {
  bool completed = false;
  int calls = 0;
  final releases = <int>[];
  @override
  Future<ReclaimClaim?> acquire(String family) async {
    if (++calls == 1) {
      completed = true;
      return null;
    }
    return const ReclaimClaim('fresh', 'next-operation');
  }

  @override
  Future<void> release(ReclaimClaim c, int count) async {
    releases.add(count);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String path;
  late OrphanLeaseSource originalSource;
  late ReclaimClaims originalClaims;
  final lines = <String>[];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('b21-fix1-');
    configureDarwinHostForTest();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(root.path);
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    path = await LocalDbService.getDbPath();
    await LocalDbService.setMeta('committed_before', 'kept');
    await LocalDbService.closeDb();
    originalSource = OrphanDbRecovery.source;
    originalClaims = OrphanDbRecovery.claims;
    lines.clear();
    OrphanDbRecovery.sink = lines.add;
  });

  tearDown(() async {
    OrphanDbRecovery.source = originalSource;
    OrphanDbRecovery.claims = originalClaims;
    OrphanDbRecovery.sink = null;
    DatabaseStorage.reclaimOrphans = null;
    await LocalDbService.closeDb();
    await root.delete(recursive: true);
  });

  // Runs first: no observer exists yet, so the dead engine's isolate is the one that spawns it.
  test(
    'P2-3: the exit observer, spawned by an engine that is gone, records its helper\'s real exit; '
    'reclaim then releases exactly that host\'s handles',
    () async {
      expect(
        IsolateNameServer.lookupPortByName(HelperExitObserver.portName),
        isNull,
      );
      final d = await _engine(path, 'o-observed', cursor: true);
      expect(
        await HelperExitObserver.state(d.host),
        'watching',
        reason: 'registered before the first open, alive after its root left',
      );
      expect(_fds(path), isNotEmpty);
      final src = _Receipts([
        {
          'owner': 'o-observed',
          'handles': [
            {'host': d.host, 'id': d.id},
            {'host': 'a' * 32, 'id': 7}, // another helper, never observed
          ],
          'provable': false,
        },
      ]);
      OrphanDbRecovery.source = src;
      // The helper exits (test-only kill); the reclaim finds no answering helper, only the exit record.
      await _killHelper('o-observed');
      expect(await HelperExitObserver.state(d.host), 'exited');
      expect(await HelperExitObserver.state('a' * 32), 'unknown');
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(src.finished.single.$1, 'o-observed');
      expect(src.finished.single.$2, d.host);
      expect(src.finished.single.$3, [
        d.id,
      ], reason: 'the unobserved host stays held');
      expect(
        _fds(path),
        isEmpty,
        reason: 'the exit really closed cursor + handle',
      );
      final other = await openAppDatabase(path, singleInstance: false);
      await other.insert('sync_meta', {'key': 'after_exit', 'value': 'v'});
      expect(
        await other.query('sync_meta', where: "key = 'engine_uncommitted'"),
        isEmpty,
      );
      await other.close();
    },
  );

  test(
    'P2-3: a dead port without an observed exit is not evidence — nothing is released',
    () async {
      final src = _Receipts([
        {
          'owner': 'o-never-registered',
          'handles': [
            {'host': 'b' * 32, 'id': 3},
          ],
          'provable': true,
        },
      ]);
      OrphanDbRecovery.source = src;
      final dead = ReceivePort()..close();
      IsolateNameServer.registerPortWithName(
        dead.sendPort,
        '$sqliteHelperPortPrefix'
        'o-never-registered',
      );
      addTearDown(
        () => IsolateNameServer.removePortNameMapping(
          '${sqliteHelperPortPrefix}o-never-registered',
        ),
      );
      expect(await OrphanDbRecovery.reclaim(path), isFalse);
      expect(src.finished, isEmpty);
      expect(lines.last, contains('"stage":"orphan_kept"'));
    },
  );

  group('P1: only a call that provably did nothing is retried', () {
    test('statement counting', () {
      for (final one in [
        'INSERT INTO t VALUES(1)',
        'INSERT INTO t VALUES(1);',
        '  BEGIN IMMEDIATE ;  -- comment\n',
        "INSERT INTO t VALUES('a;b'); /* trailing; */",
        'SELECT "x;y", `z;`, [w;] FROM t',
        "INSERT INTO t VALUES('it''s; fine')",
      ]) {
        expect(isSingleSqlStatement(one), isTrue, reason: one);
      }
      for (final many in [
        'INSERT INTO t VALUES(1); INSERT INTO t VALUES(2)',
        'BEGIN; INSERT INTO t VALUES(1)',
        'CREATE TRIGGER x AFTER INSERT ON t BEGIN UPDATE t SET v=1; END',
        "INSERT INTO t VALUES('unterminated",
        'SELECT 1 /* unterminated',
        '',
        ' ; ',
      ]) {
        expect(isSingleSqlStatement(many), isFalse, reason: many);
      }
    });

    test(
      'a single autocommit statement blocked by an orphan is retried once and commits once',
      () async {
        final d = await _engine(path, 'o-single');
        final src = _Receipts([
          {
            'owner': 'o-single',
            'handles': [
              {'host': d.host, 'id': d.id},
            ],
            'provable': true,
          },
        ]);
        OrphanDbRecovery.source = src;
        DatabaseStorage.reclaimOrphans = OrphanDbRecovery.reclaim;
        final db = await openAppDatabase(path, singleInstance: false);
        addTearDown(db.close);
        await db.execute('PRAGMA busy_timeout=100');
        await db.execute(
          "INSERT INTO sync_meta(key, value) VALUES('once', '1');",
        );
        expect(
          await db.rawQuery(
            "SELECT COUNT(*) AS n FROM sync_meta WHERE key = 'once'",
          ),
          [
            {'n': 1},
          ],
        );
        expect(src.finished.single.$3, [d.id]);
      },
    );

    test(
      'a batch commit: its lone BEGIN is retried once, then each write commits exactly once',
      () async {
        final d = await _engine(path, 'o-batch');
        final src = _Receipts([
          {
            'owner': 'o-batch',
            'handles': [
              {'host': d.host, 'id': d.id},
            ],
            'provable': true,
          },
        ]);
        OrphanDbRecovery.source = src;
        DatabaseStorage.reclaimOrphans = OrphanDbRecovery.reclaim;
        final db = await openAppDatabase(path, singleInstance: false);
        addTearDown(db.close);
        await db.execute('PRAGMA busy_timeout=100');
        final batch = db.batch()
          ..insert('sync_meta', {'key': 'b1', 'value': '1'})
          ..insert('sync_meta', {'key': 'b2', 'value': '2'});
        await batch.commit();
        expect(
          await db.rawQuery(
            "SELECT key, COUNT(*) AS n FROM sync_meta WHERE key IN ('b1','b2') GROUP BY key ORDER BY key",
          ),
          [
            {'key': 'b1', 'n': 1},
            {'key': 'b2', 'n': 1},
          ],
        );
        expect(src.finished.single.$3, [d.id]);
      },
    );
  });

  group('P2-1: a waiter', () {
    test(
      'that finds nothing left reports what the caller it waited for released (native family result)',
      () async {
        OrphanDbRecovery.claims = _WaitThenFree();
        final src = _Receipts([]);
        OrphanDbRecovery.source = src;
        var calls = 0;
        final original = OrphanDbRecovery.familyResult;
        addTearDown(() => OrphanDbRecovery.familyResult = original);
        OrphanDbRecovery.familyResult = (_) async => ++calls == 1
            ? {'operationId': 'old', 'released': 3, 'at': 1}
            : {'operationId': 'other', 'released': 4, 'at': 2};
        expect(await OrphanDbRecovery.reclaim(path), isTrue);

        calls = 0;
        OrphanDbRecovery.claims = _WaitThenFree();
        OrphanDbRecovery.familyResult = (_) async => ++calls == 1
            ? {'operationId': 'old', 'released': 3, 'at': 1}
            : {'operationId': 'other', 'released': 0, 'at': 2};
        expect(
          await OrphanDbRecovery.reclaim(path),
          isFalse,
          reason: 'the other caller released nothing: no retry promised',
        );

        calls = 0;
        OrphanDbRecovery.claims = _WaitThenFree();
        OrphanDbRecovery.familyResult = (_) async => {
          'operationId': 'old',
          'released': 3,
          'at': 1,
        };
        expect(
          await OrphanDbRecovery.reclaim(path),
          isFalse,
          reason: 'an old result from before the wait is not this round',
        );

        // An inherited claim runs the reclaim even though a newer result exists.
        final d = await _engine(path, 'o-inherited');
        final src2 = _Receipts([
          {
            'owner': 'o-inherited',
            'handles': [
              {'host': d.host, 'id': d.id},
            ],
            'provable': true,
          },
        ]);
        OrphanDbRecovery.source = src2;
        calls = 0;
        final inherited = _WaitThenFree(inherited: true);
        OrphanDbRecovery.claims = inherited;
        OrphanDbRecovery.familyResult = (_) async => ++calls == 1
            ? {'operationId': 'old', 'released': 3, 'at': 1}
            : {'operationId': 'other', 'released': 4, 'at': 2};
        expect(await OrphanDbRecovery.reclaim(path), isTrue);
        expect(src2.finished.single.$3, [d.id]);
        expect(inherited.released, [2]);
      },
    );
  });

  test(
    'P2-2: quiescing a family closes a handle opened through a symlinked file, and refuses late opens through it',
    () async {
      final aliasFile = '${root.path}/alias.db';
      await Link(aliasFile).create(path);
      final factory = createDatabaseFactoryFfi();
      final port = factory as SqfliteInvokeHandler;
      final viaAlias = await factory.openDatabase(
        aliasFile,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      final id = (viaAlias as SqfliteDatabase).id!;
      final receipt =
          await port.invokeMethod<dynamic>('srQuiesceClose', {
                'operationId': 'alias-file',
                'family': path,
                'ids':
                    <
                      int
                    >[], // not listed: found as the same family by its real file
              })
              as Map;
      expect(receipt['closedIds'], contains(id));
      await expectLater(
        port.invokeMethod<dynamic>('openDatabase', {
          'path': aliasFile,
          'singleInstance': false,
        }),
        throwsA(predicate((e) => '$e'.contains('sr_quiesced'))),
      );
    },
  );

  for (final withUnknown in [false, true]) {
    test(
      'review mixed hosts $withUnknown: an observed exited host is released even when the current helper answers',
      () async {
        final owner = 'review-same-owner-$withUnknown';
        final old = await _engine(path, owner, cursor: true);
        await _killHelper(owner);
        expect(await HelperExitObserver.state(old.host), 'exited');
        final current = await _engine(path, owner);
        expect(current.host, isNot(old.host));
        expect(await HelperExitObserver.state(current.host), 'watching');
        final source = _PartialReceipts([
          {
            'owner': owner,
            'handles': [
              {'host': old.host, 'id': old.id},
              {'host': current.host, 'id': current.id},
              if (withUnknown) {'host': 'f' * 32, 'id': 7},
            ],
            'provable': true,
          },
        ]);
        OrphanDbRecovery.source = source;
        expect(await OrphanDbRecovery.reclaim(path), isTrue);
        final second = await OrphanDbRecovery.reclaim(path);
        expect(await HelperExitObserver.state(old.host), 'exited');
        expect(await HelperExitObserver.state('f' * 32), 'unknown');
        print(
          'REPRO mixed hosts: finished host count=${source.finished.map((x) => x.$2).toSet().length}, remaining handle count=${(source.rows.single['handles'] as List).length}, fd count=${_fds(path).length}, second reclaim=$second',
        );
        expect(
          source.finished.map((x) => x.$2).toSet(),
          {old.host, current.host},
          reason:
              'the exited host has durable proof; the responding different helper must not hide it',
        );
        expect(
          (source.rows.single['handles'] as List),
          withUnknown
              ? [
                  {'host': 'f' * 32, 'id': 7},
                ]
              : [],
          reason: 'the unknown host must stay protected',
        );
      },
    );
  }

  test(
    'review result race: completion after Busy but before result lookup must remain visible',
    () async {
      final claims = _FinishDuringAcquire();
      OrphanDbRecovery.claims = claims;
      final original = OrphanDbRecovery.familyResult;
      addTearDown(() => OrphanDbRecovery.familyResult = original);
      OrphanDbRecovery.familyResult = (_) async => claims.completed
          ? {'operationId': 'just-completed', 'released': 2, 'at': 2}
          : {'operationId': 'old', 'released': 0, 'at': 1};
      OrphanDbRecovery.source = _Receipts([]);
      final result = await OrphanDbRecovery.reclaim(path);
      print(
        'REPRO result race: other caller completed after Busy, return=$result, release counts=${claims.releases}',
      );
      expect(
        result,
        isTrue,
        reason:
            'the family was recovered between the Busy response and reading the before snapshot',
      );
      expect(
        claims.releases,
        [-1],
        reason:
            'the successful family result must not be overwritten with an empty run',
      );
    },
  );
}
