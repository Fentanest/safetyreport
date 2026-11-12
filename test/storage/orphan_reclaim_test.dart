import '../support/darwin_host_storage.dart';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

import '../community/fake_account.dart';

/// B단계 (c'): a destroyed engine's SQLite helper outlives it with the handle and an uncommitted
/// transaction (Reviewer(sol) gatedb-3995fa40 P2). The next engine asks THAT helper to close its handles
/// and only then releases that engine's leases; the blocked write is retried and succeeds in the same
/// process. Native lease bookkeeping is replaced by [_FakeLeases] here (Kotlin tests cover it).
class _FakeLeases implements OrphanLeaseSource {
  _FakeLeases(this.rows);
  List<Map<String, Object?>> rows;
  final released = <String>[];
  @override
  Future<List<Map<String, Object?>>> detachedOwners(String family) async =>
      [for (final r in rows) if (!released.contains(r['owner'])) r];
  @override
  Future<int> releaseDetached(String owner, String family) async {
    released.add(owner);
    return 1;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String path;
  final lines = <String>[];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('orphan-reclaim-');
    configureDarwinHostForTest();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(root.path);
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    path = await LocalDbService.getDbPath();
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
    await LocalDbService.closeDb();
    lines.clear();
    OrphanDbRecovery.sink = lines.add;
  });

  tearDown(() async {
    DatabaseStorage.reclaimOrphans = null;
    OrphanDbRecovery.sink = null;
    await LocalDbService.closeDb();
    await root.delete(recursive: true);
  });

  Future<int> stopEngine(String owner, {required bool write}) async {
    final ready = ReceivePort(), exited = ReceivePort();
    await Isolate.spawn(_destroyedEngine, [
      ready.sendPort,
      path,
      owner,
      write,
    ], onExit: exited.sendPort);
    final id = await ready.first as int;
    await exited.first; // root gone; its SQLite helper (and the handle) live on
    ready.close();
    exited.close();
    return id;
  }

  test('control: without reclaim the orphan writer keeps ordinary writes locked (P2)', () async {
    await stopEngine('owner-control', write: true);
    expect(await LocalDbService.checkOwner('910001'), 'ok');
    await expectLater(
      LocalDbService.setMeta('new_write', 'v'),
      throwsA(isA<DatabaseException>()),
    );
  });

  test('reclaim: the gate passes and the ordinary write succeeds once the dead engine\'s own helper closed its handle', () async {
    final id = await stopEngine('owner-writer', write: true);
    final leases = _FakeLeases([
      {'owner': 'owner-writer', 'handles': [id], 'provable': true},
    ]);
    OrphanDbRecovery.source = leases;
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
    await LocalDbService.setMeta('new_write', 'v'); // waited out busy_timeout, reclaimed, retried
    expect(await LocalDbService.getMeta('new_write'), 'v');
    expect(await LocalDbService.getMeta('engine_uncommitted'), isNull, reason: '미완료 쓰기는 rollback');
    expect(leases.released, ['owner-writer']);
    expect(lines.single, contains('"stage":"orphan_closed"'));
    expect(lines.single, contains('"owners":1'));
    expect(lines.single, contains('"handles":1'));
    expect(lines.single, isNot(contains(root.path)));
    expect(lines.single, isNot(contains('owner-writer')));
  });

  test('two destroyed engines are closed by their own helpers; unreachable or unprovable owners stay held', () async {
    final writer = await stopEngine('owner-a', write: true);
    final reader = await stopEngine('owner-b', write: false);
    final leases = _FakeLeases([
      {'owner': 'owner-a', 'handles': [writer], 'provable': true},
      {'owner': 'owner-b', 'handles': [reader], 'provable': true},
      {'owner': 'owner-no-helper', 'handles': [1], 'provable': true},
      {'owner': 'owner-b', 'handles': <int>[], 'provable': false},
    ]);
    OrphanDbRecovery.source = leases;
    final other = await databaseFactoryFfiNoIsolate.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    addTearDown(other.close);
    await other.execute('PRAGMA busy_timeout=100');
    await expectLater(
      other.insert('sync_meta', {'key': 'k', 'value': 'v'}),
      throwsA(isA<DatabaseException>()),
    );
    expect(await OrphanDbRecovery.reclaim(path), isTrue);
    expect(leases.released, ['owner-a', 'owner-b']);
    expect(lines.single, contains('"owners":2'));
    expect(lines.single, contains('"skipped":2'));
    await other.insert('sync_meta', {'key': 'k', 'value': 'v'});
    expect(
      await other.query('sync_meta', where: 'key = ?', whereArgs: ['engine_uncommitted']),
      isEmpty,
    );
    // Nothing left: a second run releases nothing and reports no reclaim.
    lines.clear();
    leases.rows = [
      {'owner': 'owner-no-helper', 'handles': [1], 'provable': true},
    ];
    expect(await OrphanDbRecovery.reclaim(path), isFalse);
    expect(leases.released, ['owner-a', 'owner-b']);
    expect(lines.single, contains('"stage":"orphan_kept"'));
  });

  test('concurrent callers share one reclaim run', () async {
    final id = await stopEngine('owner-once', write: true);
    var listed = 0;
    final leases = _FakeLeases([
      {'owner': 'owner-once', 'handles': [id], 'provable': true},
    ]);
    OrphanDbRecovery.source = _Counting(leases, () => listed++);
    final results = await Future.wait([
      OrphanDbRecovery.reclaim(path),
      OrphanDbRecovery.reclaim(path),
      OrphanDbRecovery.reclaim(path),
    ]);
    expect(results, [true, true, true]);
    expect(listed, 1);
    expect(leases.released, ['owner-once']);
  });
}

class _Counting implements OrphanLeaseSource {
  _Counting(this.inner, this.onList);
  final OrphanLeaseSource inner;
  final void Function() onList;
  @override
  Future<List<Map<String, Object?>>> detachedOwners(String family) {
    onList();
    return inner.detachedOwners(family);
  }

  @override
  Future<int> releaseDetached(String owner, String family) =>
      inner.releaseDetached(owner, family);
}

/// An engine whose root isolate ends (destroy) while its SQLite helper — registered under the
/// engine's owner id exactly as BundledSqlite does — keeps the handle, optionally mid-transaction.
Future<void> _destroyedEngine(List<Object> args) async {
  final ready = args[0] as SendPort;
  final path = args[1] as String;
  final owner = args[2] as String;
  final write = args[3] as bool;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer(owner),
  );
  final db = await openAppDatabase(path, factory: factory);
  if (write) {
    await db.execute('BEGIN IMMEDIATE');
    await db.insert('sync_meta', {'key': 'engine_uncommitted', 'value': 'x'});
  } else {
    await db.rawQuery('SELECT COUNT(*) FROM sync_meta');
  }
  ready.send((db as SqfliteDatabase).id);
  Isolate.exit();
}
