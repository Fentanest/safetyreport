// Reviewer(sol) b21-c97b3db0 test, brought in as a regression test (dart format; one adaptation marked below) (.team/reviews/b21-c97b3db0-evidence/).
// ignore_for_file: depend_on_referenced_packages, implementation_imports, avoid_print, annotate_overrides, unnecessary_underscores, unnecessary_import, unnecessary_non_null_assertion
import '../support/darwin_host_storage.dart';
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

class Receipts implements ReceiptLeaseSource {
  Receipts(this.row);
  final Map<String, Object?> row;
  int lists = 0, finishes = 0;
  Future<List<Map<String, Object?>>> detachedOwners(String _) async {
    lists++;
    return [row];
  }

  Future<int> releaseDetached(String _, String __) =>
      throw UnsupportedError('receipt_required');
  Future<int> finish(
    ReclaimClaim c,
    String o,
    String f,
    String h,
    List<int> ids, {
    List<int> closedWorkers = const [], // adaptation (B2-2 signature)
    List<int> closedReservations = const [], // adaptation (B2-3 signature)
  }) async {
    finishes++;
    return ids.length * 2;
  }
}

class WaitThenTakeover implements ReclaimClaims {
  int calls = 0;
  final done = <int>[];
  Future<ReclaimClaim?> acquire(String _) async => ++calls == 1
      ? null
      : const ReclaimClaim('new-claim', 'inherited-operation');
  Future<void> release(ReclaimClaim _, int n) async {
    done.add(n);
  }
}

Future<void> orphan(List<Object> a) async {
  configureDarwinHostForTest();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer(a[2] as String),
  );
  final db = await openAppDatabase(
    a[1] as String,
    factory: factory,
    singleInstance: false,
  );
  await db.execute('BEGIN IMMEDIATE');
  await db.execute('INSERT INTO t VALUES(99)');
  (a[0] as SendPort).send((db as SqfliteDatabase).id!);
  Isolate.exit();
}

Future<({int id, String host})> dead(String path, String owner) async {
  final ready = ReceivePort(), exited = ReceivePort();
  await Isolate.spawn(orphan, [
    ready.sendPort,
    path,
    owner,
  ], onExit: exited.sendPort);
  final id = await ready.first as int;
  await exited.first;
  ready.close();
  exited.close();
  final host =
      (await SqfliteIsolate(
                sendPort: OrphanDbRecovery.lookupHelper(owner)!,
              ).handle(const FfiMethodCall('srHost'))
              as Map)['hostId']
          as String;
  return (id: id, host: host);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  configureDarwinHostForTest();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  test(
    'one execute containing two autocommit statements must not replay an already committed prefix',
    () async {
      final root = await Directory.systemTemp.createTemp('b21-multi-review-');
      final path = '${root.path}/standalone_reports.db', aux = '$path.aux';
      final seed = await databaseFactoryFfiNoIsolate.openDatabase(aux);
      await seed.execute('CREATE TABLE t(v INTEGER)');
      await seed.close();
      const owner = 'review-multi';
      final d = await dead(aux, owner);
      final original = OrphanDbRecovery.source;
      final source = Receipts({
        'owner': owner,
        'handles': [
          {'host': d.host, 'id': d.id},
        ],
        'provable': true,
      });
      OrphanDbRecovery.source = source;
      DatabaseStorage.reclaimOrphans = OrphanDbRecovery.reclaim;
      final db = await openAppDatabase(path, singleInstance: false);
      await db.execute('CREATE TABLE counter(v INTEGER)');
      await db.execute("ATTACH DATABASE '$aux' AS aux");
      await db.execute('PRAGMA busy_timeout=100');
      try {
        // Adaptation (b21 fix round 1): the review's required behaviour is that a call with several
        // statements is not replayed and its failure goes back to the caller.
        await expectLater(
          db.execute(
            'INSERT INTO counter VALUES(1); INSERT INTO aux.t VALUES(2);',
          ),
          throwsA(isA<DatabaseException>()),
        );
        final rows = await db.rawQuery('SELECT COUNT(*) AS n FROM counter');
        final n = rows.single['n'];
        print(
          'REPRO multi-statement execute: committed prefix count=$n, reclaim finishes=${source.finishes}',
        );
        expect(
          n,
          1,
          reason: 'the first autocommit statement must not be repeated',
        );
      } finally {
        DatabaseStorage.reclaimOrphans = null;
        OrphanDbRecovery.source = original;
        await db.close();
        await root.delete(recursive: true);
      }
    },
  );
  test(
    'a waiter that takes over a dead claimant must resume recovery instead of dropping the claim',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'b21-takeover-review-',
      );
      final path = '${root.path}/standalone_reports.db';
      final seed = await databaseFactoryFfiNoIsolate.openDatabase(path);
      await seed.execute('CREATE TABLE t(v INTEGER)');
      await seed.close();
      const owner = 'review-waiter';
      final d = await dead(path, owner);
      final originalSource = OrphanDbRecovery.source,
          originalClaims = OrphanDbRecovery.claims;
      final source = Receipts({
        'owner': owner,
        'handles': [
          {'host': d.host, 'id': d.id},
        ],
        'provable': true,
      });
      final claims = WaitThenTakeover();
      OrphanDbRecovery.source = source;
      OrphanDbRecovery.claims = claims;
      try {
        final result = await OrphanDbRecovery.reclaim(path);
        final other = await databaseFactoryFfiNoIsolate.openDatabase(
          path,
          options: OpenDatabaseOptions(singleInstance: false),
        );
        await other.execute('PRAGMA busy_timeout=100');
        Object? retryError;
        try {
          await other.execute('INSERT INTO t VALUES(2)');
        } catch (e) {
          retryError = e;
        }
        await other.close();
        print(
          'REPRO takeover after wait: result=$result, lists=${source.lists}, finishes=${source.finishes}, done=${claims.done}, retryStillLocked=${retryError is DatabaseException}',
        );
        expect(
          retryError,
          isNull,
          reason:
              'the operation handed over during wait must actually recover the writer',
        );
        expect(
          source.finishes,
          1,
          reason:
              'native handed over the same operation, but the waiter must execute it',
        );
      } finally {
        OrphanDbRecovery.source = originalSource;
        OrphanDbRecovery.claims = originalClaims;
        try {
          await SqfliteIsolate(
            sendPort: OrphanDbRecovery.lookupHelper(owner)!,
          ).handle(FfiMethodCall('closeDatabase', {'id': d.id}));
        } catch (_) {}
        await root.delete(recursive: true);
      }
    },
  );
}
