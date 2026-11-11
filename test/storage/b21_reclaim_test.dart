// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2-1 (Astra astra-orphandb.md "구현 방식 결정"): reclaim through the dead engine's own SQLite helper, with
// the patched pinned sqflite_common_ffi (third_party/sqflite_common_ffi/SR_PATCHES.md). Real FFI helpers whose
// parent isolate has exited; real files checked through /proc/self/fd.
import '../support/darwin_host_storage.dart';
import '../support/open_fd_probe.dart';
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common/src/mixin/factory.dart'
    show SqfliteInvokeHandler;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

import '../community/fake_account.dart';

/// Models native DatabaseBridge: lists the dead owner's (host, id) handles and records what a receipt proved.
class _Receipts implements ReceiptLeaseSource {
  _Receipts(this.rows);
  List<Map<String, Object?>> rows;
  final finished = <(String, String, List<int>, String)>[];
  bool failFinish = false;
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
    if (failFinish) throw StateError('claimant gone before finish');
    finished.add((owner, hostId, closedIds, claim.operationId));
    rows = [];
    return closedIds.length * 2;
  }
}

/// Fixed operation id, as a native takeover would hand over.
class _FixedClaims implements ReclaimClaims {
  _FixedClaims(this.operationId);
  final String operationId;
  @override
  Future<ReclaimClaim?> acquire(String family) async =>
      ReclaimClaim('c-$family', operationId);
  @override
  Future<void> release(ReclaimClaim claim, int released) async {}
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

/// What the dead engine left: its helper's host id and the handle ids it had open.
typedef _Dead = ({String host, int id, int? communityId});

Future<_Dead> _engine(
  String path,
  String owner, {
  String mode = 'writer',
  String? community,
}) async {
  final ready = ReceivePort(), exited = ReceivePort();
  await Isolate.spawn(_deadEngine, [
    ready.sendPort,
    path,
    owner,
    mode,
    community ?? '',
  ], onExit: exited.sendPort);
  final r = await ready.first as List;
  await exited.first; // the root is gone; its helper (and handles) live on
  ready.close();
  exited.close();
  final port = OrphanDbRecovery.lookupHelper(owner)!;
  final host =
      (await SqfliteIsolate(
                sendPort: port,
              ).handle(const FfiMethodCall('srHost'))
              as Map)['hostId']
          as String;
  return (host: host, id: r[0] as int, communityId: r[1] as int?);
}

Future<void> _deadEngine(List<Object> a) async {
  final ready = a[0] as SendPort, path = a[1] as String, owner = a[2] as String;
  final mode = a[3] as String, community = a[4] as String;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer(owner),
  );
  final port = factory as SqfliteInvokeHandler;
  final db = await factory.openDatabase(path);
  final id = (db as SqfliteDatabase).id!;
  int? communityId;
  if (community.isNotEmpty) {
    final c = await factory.openDatabase(community);
    await c.execute('CREATE TABLE IF NOT EXISTS k(v INTEGER)');
    communityId = (c as SqfliteDatabase).id;
  }
  switch (mode) {
    case 'writer':
      await db.execute('BEGIN IMMEDIATE');
      await db.insert('sync_meta', {'key': 'engine_uncommitted', 'value': 'x'});
    case 'cursor_lost':
      // The parent never receives the cursor reply: send straight to the helper and drop the answer.
      final helper = SqfliteIsolate(
        sendPort: IsolateNameServer.lookupPortByName(
          '$sqliteHelperPortPrefix$owner',
        )!,
      );
      unawaited(
        helper.handle(
          FfiMethodCall('query', {
            'id': id,
            'sql': 'SELECT key FROM sync_meta',
            'arguments': <Object>[],
            'cursorPageSize': 1,
          }),
        ),
      );
      unawaited(
        helper.handle(
          FfiMethodCall('query', {
            'id': id,
            'sql': 'SELECT value FROM sync_meta',
            'arguments': <Object>[],
            'cursorPageSize': 1,
          }),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
    case 'cursor_in_txn':
      await db.execute('BEGIN');
      await port.invokeMethod<dynamic>('query', {
        'id': id,
        'sql': 'SELECT key FROM sync_meta',
        'arguments': <Object>[],
        'cursorPageSize': 1,
        'transactionId': -1,
      });
    case 'queued_behind_txn':
      final helper = SqfliteIsolate(
        sendPort: IsolateNameServer.lookupPortByName(
          '$sqliteHelperPortPrefix$owner',
        )!,
      );
      final txn = await helper.handle(
        FfiMethodCall('execute', {
          'id': id,
          'sql': 'BEGIN IMMEDIATE',
          'inTransaction': true,
          'transactionId': null,
        }),
      );
      // A plain statement now waits forever behind that abandoned transaction.
      unawaited(
        helper
            .handle(
              FfiMethodCall('execute', {
                'id': id,
                'sql':
                    "INSERT INTO sync_meta(key, value) VALUES('queued', 'x')",
              }),
            )
            .catchError((_) => null),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      assert(txn == null || txn is Map);
  }
  ready.send([id, communityId]);
  Isolate.exit();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String path;
  final lines = <String>[];
  late OrphanLeaseSource originalSource;
  late ReclaimClaims originalClaims;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('b21-');
    configureDarwinHostForTest();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(root.path);
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    path = await LocalDbService.getDbPath();
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
    await LocalDbService.setMeta('committed_before', 'kept');
    await LocalDbService.closeDb();
    lines.clear();
    OrphanDbRecovery.sink = lines.add;
    originalSource = OrphanDbRecovery.source;
    originalClaims = OrphanDbRecovery.claims;
  });

  tearDown(() async {
    DatabaseStorage.reclaimOrphans = null;
    OrphanDbRecovery.sink = null;
    OrphanDbRecovery.source = originalSource;
    OrphanDbRecovery.claims = originalClaims;
    await LocalDbService.closeDb();
    await root.delete(recursive: true);
  });

  Map<String, Object?> row(String owner, _Dead d) => {
    'owner': owner,
    'handles': [
      {'host': d.host, 'id': d.id},
    ],
    'provable': true,
  };

  test(
    'a cursor whose reply never reached the parent is finalized: no fd left',
    () async {
      final d = await _engine(path, 'o-cursor-lost', mode: 'cursor_lost');
      expect(_fds(path), isNotEmpty);
      final src = _Receipts([row('o-cursor-lost', d)]);
      OrphanDbRecovery.source = src;
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(
        _fds(path),
        isEmpty,
        reason: 'the dead helper really closed the file',
      );
      expect(src.finished.single.$3, [d.id]);
    },
  );

  test(
    'a cursor inside a transaction is finalized and the transaction rolled back',
    () async {
      final d = await _engine(path, 'o-cursor-txn', mode: 'cursor_in_txn');
      OrphanDbRecovery.source = _Receipts([row('o-cursor-txn', d)]);
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(_fds(path), isEmpty);
    },
  );

  test(
    'a normal close with an open cursor also finalizes it (shared close path)',
    () async {
      configureDarwinHostForTest();
      sqfliteFfiInit();
      final factory = createDatabaseFactoryFfi();
      final db = await factory.openDatabase(path);
      final id = (db as SqfliteDatabase).id!;
      final page =
          await (factory as SqfliteInvokeHandler)
                  .invokeMethod<dynamic>('query', {
                    'id': id,
                    'sql': 'SELECT key FROM sync_meta',
                    'arguments': <Object>[],
                    'cursorPageSize': 1,
                  })
              as Map;
      expect(page['cursorId'], isNotNull);
      await db.close();
      expect(_fds(path), isEmpty);
    },
  );

  test(
    'a lost close reply: the same operation id gets the same stored receipt',
    () async {
      final d = await _engine(path, 'o-lost-reply');
      final helper = SqfliteIsolate(
        sendPort: OrphanDbRecovery.lookupHelper('o-lost-reply')!,
      );
      final args = {
        'operationId': 'op-1',
        'family': path,
        'ids': [d.id, 999],
      };
      final first =
          await helper.handle(FfiMethodCall('srQuiesceClose', args)) as Map;
      final again =
          await helper.handle(FfiMethodCall('srQuiesceClose', args)) as Map;
      expect(again, first);
      expect((first['status'] as Map)['${d.id}'], 'closed');
      expect(
        (first['status'] as Map)['999'],
        'unknown',
        reason: 'never seen here is not evidence',
      );
      final other =
          await helper.handle(
                FfiMethodCall('srQuiesceClose', {
                  ...args,
                  'operationId': 'op-2',
                }),
              )
              as Map;
      expect((other['status'] as Map)['${d.id}'], 'closed_before');
      expect(_fds(path), isEmpty);
    },
  );

  test(
    'after quiesce, late opens of the family and SQL on its handles are refused',
    () async {
      final d = await _engine(path, 'o-late', mode: 'none');
      final helper = SqfliteIsolate(
        sendPort: OrphanDbRecovery.lookupHelper('o-late')!,
      );
      await helper.handle(
        FfiMethodCall('srQuiesceClose', {
          'operationId': 'op-late',
          'family': path,
          'ids': [d.id],
        }),
      );
      Future<void> refused(FfiMethodCall call) async {
        try {
          await helper.handle(call);
          fail('${call.method} must be refused');
        } catch (e) {
          expect('$e', contains('sr_quiesced'));
        }
      }

      await refused(
        FfiMethodCall('openDatabase', {'path': path, 'singleInstance': true}),
      );
      await refused(
        FfiMethodCall('openDatabase', {
          'path': '$path.copy',
          'singleInstance': false,
        }),
      );
      await refused(
        FfiMethodCall('query', {
          'id': d.id,
          'sql': 'SELECT 1',
          'arguments': <Object>[],
        }),
      );
      expect(_fds(path), isEmpty);
    },
  );

  test(
    'a statement queued behind an abandoned transaction does not block the close',
    () async {
      final d = await _engine(path, 'o-queued', mode: 'queued_behind_txn');
      OrphanDbRecovery.source = _Receipts([row('o-queued', d)]);
      final sw = Stopwatch()..start();
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
      expect(_fds(path), isEmpty);
      expect(
        await LocalDbService.getMeta('queued'),
        isNull,
        reason: 'queued SQL is cancelled, never run',
      );
    },
  );

  test(
    'the reclaimer dies before finish: the next attempt (same operation) finishes from the receipt',
    () async {
      final d = await _engine(path, 'o-retry');
      final src = _Receipts([row('o-retry', d)])..failFinish = true;
      OrphanDbRecovery.source = src;
      OrphanDbRecovery.claims = _FixedClaims('handed-over-op');
      expect(
        await OrphanDbRecovery.reclaim(path),
        isFalse,
        reason: 'no finish, nothing released',
      );
      expect(lines.last, contains('"stage":"orphan_kept"'));
      src.failFinish = false;
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(src.finished.single.$3, [d.id]);
      expect(src.finished.single.$4, 'handed-over-op');
    },
  );

  test(
    'another DB of the dead helper and a live engine are left alone; a foreign host is not closed',
    () async {
      final community = '${root.path}/community.db';
      final d = await _engine(path, 'o-mixed', community: community);
      final live = await openAppDatabase(path, singleInstance: false);
      addTearDown(live.close);
      // A row for another helper (host) of the same owner: this helper must not close it.
      final src = _Receipts([
        {
          'owner': 'o-mixed',
          'handles': [
            {'host': d.host, 'id': d.id},
            {'host': 'f' * 32, 'id': d.communityId},
          ],
          'provable': false,
        },
      ]);
      OrphanDbRecovery.source = src;
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(src.finished.single.$3, [
        d.id,
      ], reason: 'only this host\'s handle');
      expect(
        _fds(community),
        isNotEmpty,
        reason: 'the dead helper\'s community.db is not this family',
      );
      expect(
        await live.rawQuery('SELECT COUNT(*) AS n FROM sync_meta'),
        isNotEmpty,
      );
    },
  );

  test(
    'gate + ordinary write recover; committed rows stay, the uncommitted one is gone',
    () async {
      final d = await _engine(path, 'o-writer');
      OrphanDbRecovery.source = _Receipts([row('o-writer', d)]);
      DatabaseStorage.reclaimOrphans = OrphanDbRecovery.reclaim;
      final gate = CommunityGate(
        config: testAuthConfig(),
        auth: StubAuthService()..setPhase(CommunityAccountPhase.connected),
        store: null,
        accountClient: FakeAccountServer().accountClient(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'User@Example.com',
      );
      addTearDown(gate.dispose);
      expect((await gate.refreshNow()).canEnter, isTrue);
      await LocalDbService.setMeta('new_write', 'v');
      expect(await LocalDbService.getMeta('new_write'), 'v');
      expect(await LocalDbService.getMeta('committed_before'), 'kept');
      expect(await LocalDbService.getMeta('engine_uncommitted'), isNull);
    },
  );

  test(
    'raw reader + helper writer of the same owner: only the writer is closed, writes recover, the raw reader stays',
    () async {
      final d = await _engine(path, 'o-mix-raw');
      // Models PlateGroupSql's raw sqlite3 worker (an activity guard natively): not this helper's handle.
      final raw = sqlite.sqlite3.open(path, mode: sqlite.OpenMode.readOnly);
      addTearDown(raw.close);
      final src = _Receipts([
        {
          'owner': 'o-mix-raw',
          'handles': [
            {'host': d.host, 'id': d.id},
          ],
          'remaining': {'activity': 2},
          'provable': false,
        },
      ]);
      OrphanDbRecovery.source = src;
      DatabaseStorage.reclaimOrphans = OrphanDbRecovery.reclaim;
      await LocalDbService.setMeta('after_mix', 'v');
      expect(await LocalDbService.getMeta('after_mix'), 'v');
      expect(src.finished.single.$3, [
        d.id,
      ], reason: 'native gets only the closed writer');
      expect(
        raw.select('SELECT COUNT(*) AS n FROM sync_meta').single['n'],
        greaterThan(0),
      );
    },
  );

  test(
    'onExit base: control registered before the first open; an observed termination closes cursor + transaction',
    () async {
      final d = await _engine(path, 'o-exit', mode: 'cursor_in_txn');
      expect(_fds(path), isNotEmpty);
      final helper = SqfliteIsolate(
        sendPort: OrphanDbRecovery.lookupHelper('o-exit')!,
      );
      final control =
          await helper.handle(const FfiMethodCall('srControl')) as List;
      final isolate = Isolate(
        control[0] as SendPort,
        terminateCapability: control[1] as Capability,
      );
      final exited = ReceivePort();
      isolate.addOnExitListener(
        exited.sendPort,
      ); // listener first: the exit is observed, not assumed
      isolate.kill(priority: Isolate.immediate);
      await exited.first.timeout(const Duration(seconds: 5));
      exited.close();
      expect(
        _fds(path),
        isEmpty,
        reason: 'its native finalizers closed the statement and the handle',
      );
      final other = await databaseFactoryFfiNoIsolate.openDatabase(
        path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      await other.insert('sync_meta', {'key': 'after_exit', 'value': 'v'});
      await other.close();
      expect(d.id, greaterThan(0));
    },
  );

  test(
    'a lock hit inside a transaction is not retried (no repeated writes); autocommit is, once',
    () async {
      await _engine(path, 'o-txn-guard');
      var reclaims = 0;
      DatabaseStorage.reclaimOrphans = (_) async {
        reclaims++;
        return false; // nothing could be reclaimed: the error must surface unchanged
      };
      final db = await openAppDatabase(path, singleInstance: false);
      addTearDown(db.close);
      await db.execute('PRAGMA busy_timeout=100');
      await expectLater(
        db.transaction((tx) async {
          await tx.rawQuery('SELECT 1');
          await tx.insert('sync_meta', {'key': 'in_txn', 'value': 'x'});
        }),
        throwsA(isA<DatabaseException>()),
      );
      expect(
        reclaims,
        1,
        reason: 'only the BEGIN (did nothing yet) may ask for a reclaim',
      );
      await expectLater(
        db.insert('sync_meta', {'key': 'autocommit', 'value': 'x'}),
        throwsA(isA<DatabaseException>()),
      );
      expect(
        reclaims,
        2,
        reason: 'one reclaim attempt per failed statement, no recursion',
      );
    },
  );
}
