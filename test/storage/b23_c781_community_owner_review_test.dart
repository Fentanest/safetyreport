// Reviewer(sol) b23-0dcb5821 "재검수 c781de7c" test, brought in as a regression test (.team/reviews/b23-c781de7c-evidence/community_owner_review_test.dart).
// ignore_for_file: avoid_print, annotate_overrides, unnecessary_underscores, curly_braces_in_flow_control_structures, unused_import, duplicate_import, unnecessary_import
// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2-3 fix round 1 (Reviewer(sol) b23-0dcb5821): a refused exchange-record recovery keeps the handed-over
// scope and is retried under it; a helper whose creator is gone retires once it holds nothing, and its
// name goes with it. Real FFI helpers, real files; native leases modelled by [_Scope].
import '../support/darwin_host_storage.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart'
    show SqfliteIsolate, srRetireGrace, srSelfCleanupOnCreatorExit;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

import '../community/fake_account.dart';

class _Scope implements ReceiptLeaseSource, ExchangeAdoptingSource {
  _Scope(this.rows);
  final List<Map<String, Object?>> rows;
  final events = <String>[];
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
    events.add('finish');
    final row = rows.firstWhere((r) => r['owner'] == owner);
    row['handles'] = [
      for (final h in row['handles'] as List)
        if (!(h is Map && h['host'] == hostId && closedIds.contains(h['id'])))
          h,
    ];
    if (row['exchange'] != true && (row['handles'] as List).isEmpty) {
      rows.remove(row);
    }
    return closedIds.length * 2;
  }

  @override
  Future<Map<String, String>> adopt(
    ReclaimClaim claim,
    String owner,
    String family,
  ) async {
    events.add('adopt');
    rows.removeWhere((r) => r['owner'] == owner);
    return {'drain': 'd', 'exchange': 'e'};
  }
}

Future<bool> _admitted(String path) => Isolate.run(() async {
  configureDarwinHostForTest();
  sqfliteFfiInit();
  try {
    final db = await openAppDatabase(
      path,
      factory: databaseFactoryFfi,
      singleInstance: false,
    );
    try {
      await db.rawQuery('SELECT 1');
      return true;
    } finally {
      await db.close();
    }
  } catch (_) {
    return false;
  }
});

/// A root that opens the DB through its own helper and then exits; with [keepOpen] it leaves the handle open.
Future<({String host, int id})> _root(
  String path,
  String owner, {
  required bool keepOpen,
}) async {
  final ready = ReceivePort(), exited = ReceivePort();
  await Isolate.spawn(_rootMain, [
    ready.sendPort,
    path,
    owner,
    keepOpen,
  ], onExit: exited.sendPort);
  final r = await ready.first as List;
  await exited.first;
  ready.close();
  exited.close();
  return (host: r[0] as String, id: r[1] as int);
}

Future<void> _rootMain(List<Object> a) async {
  final ready = a[0] as SendPort, path = a[1] as String, owner = a[2] as String;
  final keepOpen = a[3] as bool;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer(owner),
  );
  final db = await factory.openDatabase(
    path,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  final id = (db as SqfliteDatabase).id!;
  final host =
      (await SqfliteIsolate(
                sendPort: OrphanDbRecovery.lookupHelper(owner)!,
              ).handle(const FfiMethodCall('srHost'))
              as Map)['hostId']
          as String;
  if (!keepOpen) await db.close();
  ready.send([host, id]);
  Isolate.exit();
}

Future<bool> _answers(String owner) async {
  final port = OrphanDbRecovery.lookupHelper(owner);
  if (port == null) return false;
  return SqfliteIsolate(
    sendPort: port,
  ).ping(timeout: const Duration(milliseconds: 500));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String path;
  late OrphanLeaseSource originalSource;
  late CommunityStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('b23-fix1-');
    configureDarwinHostForTest();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(root.path);
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    path = await LocalDbService.getDbPath();
    await LocalDbService.setMeta('committed_before', 'kept');
    await LocalDbService.closeDb();
    store = await CommunityStore.open(scopeRoot: '${'${root.path}/community.db'}.scope', 
      path: '${root.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('local_dataset_id', 'old-dataset');
    await store.setMeta('dataset_history', '[]');
    originalSource = OrphanDbRecovery.source;
    OrphanDbRecovery.sink = (_) {};
    OrphanDbRecovery.recoverExchange = (family) =>
        LocalDatabaseExchange.recover(family, store: store);
    OrphanDbRecovery.runAdopted = (family, tokens, body) =>
        DatabaseStorage.withExchange(family, body);
  });

  tearDown(() async {
    OrphanDbRecovery.source = originalSource;
    OrphanDbRecovery.sink = null;
    OrphanDbRecovery.recoverExchange = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await root.delete(recursive: true);
  });

  test(
    'review dead owner community writer is closed as well as its personal handle',
    () async {
      final communityPath = '${root.path}/dead-community.db';
      final ready = ReceivePort(), exit = ReceivePort();
      await Isolate.spawn(_communityOwner, [
        ready.sendPort,
        path,
        communityPath,
      ], onExit: exit.sendPort);
      final r = await ready.first as List;
      await exit.first;
      ready.close();
      exit.close();
      final host = r[0] as String,
          personalId = r[1] as int,
          communityId = r[2] as int;
      final source = _Scope([
        {
          'owner': 'review-community-owner',
          'handles': [
            {'host': host, 'id': personalId},
          ],
          'reservations': [],
          'provable': true,
        },
      ]);
      OrphanDbRecovery.source = source;
      final reclaimed = await OrphanDbRecovery.reclaim(path);
      await Future<void>.delayed(const Duration(seconds: 3));
      var writes = false;
      Object? writeError;
      final db = await openAppDatabase(
        communityPath,
        singleInstance: false,
        busyTimeoutMs: 100,
      );
      try {
        await db.insert('t', {'x': 2});
        writes = true;
      } catch (e) {
        writeError = e;
      } finally {
        await db.close();
      }
      final alive = await _answers('review-community-owner');
      print(
        'REVIEW dead community writer: personalReclaimed=$reclaimed helperAlive=$alive nextCommunityWrite=$writes error=$writeError',
      );
      try {
        expect(reclaimed, isTrue);
        expect(
          writes,
          isTrue,
          reason:
              'the dead root has no way to finish its community transaction; closing only the personal family leaves a permanent SQLite writer',
        );
      } finally {
        final port = OrphanDbRecovery.lookupHelper('review-community-owner');
        if (port != null)
          await SqfliteIsolate(sendPort: port).handle(
            FfiMethodCall('srQuiesceClose', {
              'operationId': 'review-community-cleanup',
              'family': communityPath,
              'ids': [communityId],
            }),
          );
        final after = await openAppDatabase(
          communityPath,
          singleInstance: false,
          busyTimeoutMs: 100,
        );
        try {
          await after.insert('t', {'x': 3});
          expect(await after.query('t', where: 'x=1'), isEmpty);
        } finally {
          await after.close();
        }
      }
    },
  );
  group('P2: a helper whose creator is gone', () {
    test(
      'and that holds nothing retires at once; the observer records it and its name is removed',
      () async {
        final d = await _root(path, 'h-clean', keepOpen: false);
        for (var i = 0; i < 20 && await _answers('h-clean'); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(await _answers('h-clean'), isFalse);
        expect(await HelperExitObserver.state(d.host), 'exited');
        expect(
          IsolateNameServer.lookupPortByName(
            '${sqliteHelperPortPrefix}h-clean',
          ),
          isNull,
          reason: 'no stale registration',
        );
      },
    );

    test(
      'that still holds an open handle stays (a reclaim needs it); after the reclaim it retires after the '
      'grace period',
      () async {
        final d = await _root(path, 'h-open', keepOpen: true);
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(
          await _answers('h-open'),
          isTrue,
          reason: 'it still holds a handle',
        );
        final src = _Scope([
          {
            'owner': 'h-open',
            'handles': [
              {'host': d.host, 'id': d.id},
            ],
            'reservations': <Object>[],
            'provable': true,
          },
        ]);
        OrphanDbRecovery.source = src;
        expect(await OrphanDbRecovery.reclaim(path), isTrue);
        expect(
          await _answers('h-open'),
          isTrue,
          reason:
              'only finished records left: kept for the grace period (a repeated close is still answered)',
        );
        await Future<void>.delayed(srRetireGrace + const Duration(seconds: 1));
        expect(await _answers('h-open'), isFalse);
        expect(await HelperExitObserver.state(d.host), 'exited');
        expect(
          IsolateNameServer.lookupPortByName('${sqliteHelperPortPrefix}h-open'),
          isNull,
        );
      },
    );
  });

  test(
    'P1-2: a refused recovery keeps the handed-over scope; once the record can be recovered the next reclaim '
    'finishes it under the same protection and admission resumes',
    () async {
      await File('$path.exchange.json').writeAsString('{"format_version":999}');
      final src = _Scope([
        {
          'owner': 'x-refused',
          'handles': <Object>[],
          'reservations': <Object>[],
          'exchange': true,
          'provable': false,
        },
      ]);
      OrphanDbRecovery.source = src;
      expect(await OrphanDbRecovery.reclaim(path), isFalse);
      expect(src.events, ['finish', 'adopt']);
      expect(await _admitted(path), isFalse, reason: 'record not recovered');
      expect(
        await OrphanDbRecovery.reclaim(path),
        isFalse,
        reason: 'retried, refused again',
      );
      expect(await _admitted(path), isFalse);
      expect(src.events, [
        'finish',
        'adopt',
      ], reason: 'no second handover: the same scope is retried');

      // The record becomes recoverable (a valid published marker): the next retry completes it.
      final backup = File('$path.exchange-good-fixture.db')
        ..writeAsStringSync('old-file');
      final prepared = File('${root.path}/prepared.db')
        ..writeAsStringSync('new-file');
      String digest(File f) => sha256.convert(f.readAsBytesSync()).toString();
      await File('$path.exchange.json').writeAsString(
        jsonEncode({
          'format_version': 1,
          'operation_id': 'fixture',
          'stage': 'published',
          'previous_good': backup.path,
          'previous_sha256': digest(backup),
          'previous_target_sha256': digest(backup),
          'prepared_sha256': digest(prepared),
          'previous_dataset': 'old-dataset',
          'previous_history': '[]',
          'next_dataset': 'new-dataset',
        }),
      );
      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(await File('$path.exchange.json').exists(), isFalse);
      expect(await store.localDatasetId(), 'new-dataset');
      expect(
        await _admitted(path),
        isTrue,
        reason: 'scope released after the recovery',
      );
    },
  );
}

Future<void> _communityOwner(List<Object> a) async {
  final ready = a[0] as SendPort, path = a[1] as String, comm = a[2] as String;
  // Adaptation (B2-4): this engine's helper uses the product (Android) default, self-cleanup on creator
  // exit (P10); host tests otherwise keep the P9 helper. Assertions unchanged.
  srSelfCleanupOnCreatorExit = true;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final f = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer('review-community-owner'),
  );
  final personal = await f.openDatabase(
    path,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  final db = await f.openDatabase(
    comm,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  await db.execute('CREATE TABLE t(x)');
  await db.rawQuery('PRAGMA journal_mode=WAL');
  await db.execute('BEGIN IMMEDIATE');
  await db.insert('t', {'x': 1});
  final host =
      (await SqfliteIsolate(
            sendPort: OrphanDbRecovery.lookupHelper('review-community-owner')!,
          ).handle(const FfiMethodCall('srHost'))
          as Map)['hostId'];
  ready.send([
    host,
    (personal as SqfliteDatabase).id,
    (db as SqfliteDatabase).id,
  ]);
  Isolate.exit();
}
