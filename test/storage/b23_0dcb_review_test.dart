// ignore_for_file: implementation_imports, depend_on_referenced_packages
// Reviewer(sol) b23-0dcb5821 test (superset of b23_scope_test, which it replaces), brought in as a regression test.
// Cleanup adapted (B2 기기 보완): helpers that already retired are skipped instead of awaited forever (under full-suite
// load their names were still registered when looked up; the assertions are unchanged).
// ignore_for_file: avoid_print, annotate_overrides, unnecessary_underscores, curly_braces_in_flow_control_structures, unused_import
// B2-3 (Astra astra-orphandb.md 구현 방식 결정 4, 4.5, 7절 시험 6·10·11·13): open reservations tie every open to
// the helper's ledger before any lease or open exists; a destroyed engine's opens in flight, borrowed handles
// and exchange are proven closed, the exchange is handed over and its record recovered in that protected
// scope, and late events from the dead engine cannot touch the recovered DB. Real FFI helpers and files;
// native leases are modelled by [_Scope] (Kotlin OrphanReclaimBridgeTest covers the native side).
import '../support/darwin_host_storage.dart';
import '../support/open_fd_probe.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/src/mixin/factory.dart'
    show SqfliteInvokeHandler;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

import '../community/fake_account.dart';

/// Native DatabaseBridge model: what each finish proved is removed from the owner's row; the exchange is
/// handed over only when nothing borrowed of that owner is left (dbExchangeAdopt).
class _Scope implements ReceiptLeaseSource, ExchangeAdoptingSource {
  _Scope(this.rows);
  final List<Map<String, Object?>> rows;
  final finished = <({String host, List<int> ids, List<int> reservations})>[];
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
    finished.add((
      host: hostId,
      ids: closedIds,
      reservations: closedReservations,
    ));
    events.add('finish');
    final row = rows.firstWhere((r) => r['owner'] == owner);
    bool proven(Object? e, List<int> ids) =>
        e is Map && e['host'] == hostId && ids.contains(e['id']);
    row['handles'] = [
      for (final h in row['handles'] as List)
        if (!proven(h, closedIds)) h,
    ];
    row['reservations'] = [
      for (final r in row['reservations'] as List)
        if (!proven(r, closedReservations)) r,
    ];
    final released = closedIds.length * 2 + closedReservations.length;
    if (row['exchange'] != true &&
        (row['handles'] as List).isEmpty &&
        (row['reservations'] as List).isEmpty) {
      rows.remove(row);
    }
    return released;
  }

  @override
  Future<Map<String, String>> adopt(
    ReclaimClaim claim,
    String owner,
    String family,
  ) async {
    final row = rows.firstWhere((r) => r['owner'] == owner);
    if ((row['handles'] as List).isNotEmpty ||
        (row['reservations'] as List).isNotEmpty) {
      events.add('adopt_refused');
      throw StateError('database_borrowed_open');
    }
    events.add('adopt');
    rows.remove(row);
    return {'drain': 'd', 'exchange': 'e'};
  }
}

List<String> _fds(String path) {
  if (Platform.isMacOS) {
    return OpenFdProbe.family(path);
  }
  final out = <String>[];
  for (final e in Directory('/proc/self/fd').listSync(followLinks: false)) {
    try {
      final t = Link(e.path).targetSync();
      if (t == path || t == '$path-wal' || t == '$path-shm') out.add(t);
    } catch (_) {}
  }
  return out;
}

typedef _Dead = ({String host, int reservation, int? id});

/// A destroyed engine: its root reserved an open and then [mode] — `reserved` (died before the open),
/// `reply_lost` (the open ran in the helper, the reply never reached the root) or `borrowed_txn` (an open of an
/// exchange scope, left mid-transaction).
Future<_Dead> _engine(String path, String owner, String mode) async {
  final ready = ReceivePort(), exited = ReceivePort();
  await Isolate.spawn(_deadEngine, [
    ready.sendPort,
    path,
    owner,
    mode,
  ], onExit: exited.sendPort);
  final r = await ready.first as List;
  await exited.first;
  ready.close();
  exited.close();
  return (host: r[0] as String, reservation: r[1] as int, id: r[2] as int?);
}

Future<void> _deadEngine(List<Object> a) async {
  final ready = a[0] as SendPort, path = a[1] as String, owner = a[2] as String;
  final mode = a[3] as String;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer(owner),
  );
  final port = factory as SqfliteInvokeHandler;
  final r =
      await port.invokeMethod<dynamic>('srOpenReserve', {'path': path}) as Map;
  final rid = r['reservation'] as int;
  int? id;
  final open = {'path': path, 'singleInstance': false, 'srReservation': rid};
  switch (mode) {
    case 'reply_lost':
      final helper = SqfliteIsolate(
        sendPort: OrphanDbRecovery.lookupHelper(owner)!,
      );
      final openBefore = _fds(path).length;
      unawaited(
        helper
            .handle(FfiMethodCall('openDatabase', open))
            .catchError((_) => null),
      );
      // Wait for the helper's own open rather than sleeping a fixed 300 ms.
      while (_fds(path).length <= openBefore) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    case 'borrowed_txn':
      id =
          (await port.invokeMethod<dynamic>('openDatabase', open) as Map)['id']
              as int;
      await port.invokeMethod<dynamic>('execute', {
        'id': id,
        'sql': 'BEGIN IMMEDIATE',
        'inTransaction': true,
        'transactionId': null,
      });
      await port.invokeMethod<dynamic>('execute', {
        'id': id,
        'sql':
            "INSERT INTO sync_meta(key, value) VALUES('engine_uncommitted', 'x')",
        'transactionId': -1,
      });
  }
  ready.send([r['hostId'], rid, id]);
  Isolate.exit();
}

/// A live engine (its own isolate, so its helper is registered under [owner]): [count] ordinary coordinated
/// opens and one scope open sharing a reservation (the `_openOrdinary` shape). Reports the scope open's
/// settled state and the helper's reservation count afterwards.
Future<void> _liveEngine(List<Object> a) async {
  final ready = a[0] as SendPort, path = a[1] as String, owner = a[2] as String;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final factory = createDatabaseFactoryFfi(
    isolatePortServer: OwnerHelperPortServer(owner),
  );
  final port = factory as SqfliteInvokeHandler;
  for (var i = 0; i < 5; i++) {
    final db = await openAppDatabase(
      path,
      factory: factory,
      singleInstance: false,
    );
    await db.rawQuery('SELECT COUNT(*) FROM sync_meta');
    await db.close();
  }
  final afterOrdinary =
      (await port.invokeMethod<dynamic>('srOpenStats') as Map)['reservations'];
  final r =
      await port.invokeMethod<dynamic>('srOpenReserve', {'path': path}) as Map;
  final rid = r['reservation'] as int;
  Map? state;
  await DatabaseStorage.readActivity(
    path,
    scopeHost: r['hostId'] as String,
    scopeReservation: rid,
    () async {
      final db = await openAppDatabase(
        path,
        factory: factory,
        singleInstance: false,
      );
      final settled =
          await port.invokeMethod<dynamic>('srSettleOpens', {
                'reservations': [rid],
              })
              as Map;
      state = (settled['status'] as Map)['$rid'] as Map;
      await db.close();
    },
  );
  final whileScoped =
      (await port.invokeMethod<dynamic>('srOpenStats') as Map)['reservations'];
  await port.invokeMethod<dynamic>('srForgetReservation', {'reservation': rid});
  final afterScope =
      (await port.invokeMethod<dynamic>('srOpenStats') as Map)['reservations'];
  ready.send([afterOrdinary, state?['state'], whileScoped, afterScope]);
  Isolate.exit();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String path;
  late OrphanLeaseSource originalSource;
  late CommunityStore store;
  final lines = <String>[];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('b23-');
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
    lines.clear();
    OrphanDbRecovery.sink = lines.add;
    OrphanDbRecovery.recoverExchange = (family) =>
        LocalDatabaseExchange.recover(family, store: store);
    // Host stand-in for the handed-over native scope: the same protected exchange scope.
    OrphanDbRecovery.runAdopted = (family, tokens, body) =>
        DatabaseStorage.withExchange(family, body);
  });

  tearDown(() async {
    OrphanDbRecovery.source = originalSource;
    OrphanDbRecovery.sink = null;
    OrphanDbRecovery.recoverExchange = null;
    DatabaseStorage.reclaimOrphans = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await root.delete(recursive: true);
  });

  Map<String, Object?> row(
    String owner,
    _Dead d, {
    bool handle = false,
    bool exchange = false,
  }) => {
    'owner': owner,
    'handles': [
      if (handle) {'host': d.host, 'id': d.id},
    ],
    'reservations': [
      {'host': d.host, 'id': d.reservation},
    ],
    'exchange': exchange,
    'provable': !exchange,
  };

  Future<void> refusedLate(String owner, Map<String, Object?> args) async {
    final helper = SqfliteIsolate(
      sendPort: OrphanDbRecovery.lookupHelper(owner)!,
    );
    await expectLater(
      helper.handle(FfiMethodCall('openDatabase', args)),
      throwsA(predicate((e) => '$e'.contains('sr_quiesced'))),
    );
  }

  test('review failed adopted recovery keeps admission closed', () async {
    await File('$path.exchange.json').writeAsString('{"format_version":999}');
    final src = _Scope([
      {
        'owner': 'review-journal-failure',
        'handles': <Object>[],
        'reservations': <Object>[],
        'exchange': true,
        'provable': false,
      },
    ]);
    OrphanDbRecovery.source = src;
    bool protectedDuring = false;
    OrphanDbRecovery.recoverExchange = (family) async {
      protectedDuring = await DatabaseStorage.isExclusive(family);
      await LocalDatabaseExchange.recover(family, store: store);
    };
    final result = await OrphanDbRecovery.reclaim(path);
    final admitted = await Isolate.run(() async {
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
    print(
      'REVIEW recovery failure: reclaim=$result protectedDuring=$protectedDuring journal=${await File("$path.exchange.json").exists()} admitted=$admitted events=${src.events}',
    );
    expect(result, isFalse);
    expect(protectedDuring, isTrue);
    expect(await File('$path.exchange.json').exists(), isTrue);
    expect(
      admitted,
      isFalse,
      reason:
          'unrecognized recovery record is not completed: ordinary admission must remain blocked',
    );
  });

  test(
    'review five ended roots with all handles closed do not accumulate live helpers',
    () async {
      final helpers = <SqfliteIsolate>[], counts = <int>[];
      try {
        for (var round = 0; round < 5; round++) {
          final owner = 'review-ended-root-$round';
          final ready = ReceivePort(), exited = ReceivePort();
          await Isolate.spawn(_liveEngine, [
            ready.sendPort,
            path,
            owner,
          ], onExit: exited.sendPort);
          final r = await ready.first.timeout(const Duration(seconds: 10));
          await exited.first.timeout(const Duration(seconds: 3));
          ready.close();
          exited.close();
          expect(r, [0, 'opened', 1, 0]);
          expect(_fds(path), isEmpty);
          final p = OrphanDbRecovery.lookupHelper(owner);
          if (p != null) helpers.add(SqfliteIsolate(sendPort: p));
          var n = 0;
          for (final h in helpers) {
            if (await h.ping()) n++;
          }
          counts.add(n);
        }
        print(
          'REVIEW ended roots: live helper counts=$counts fd=${_fds(path).length}',
        );
        expect(
          counts.last,
          lessThanOrEqualTo(counts.first),
          reason:
              'all roots ended and no resource remains; helper isolates/ports must not grow every cycle',
        );
      } finally {
        // All DBs and reservations were already closed; only fixture helpers are stopped for cleanup.
        for (final h in helpers) {
          try {
            // A helper that already retired (P9) answers nothing: skip it instead of waiting forever.
            if (!await h.ping(timeout: const Duration(milliseconds: 500))) {
              continue;
            }
            final c =
                await h
                        .handle(const FfiMethodCall('srControl'))
                        .timeout(const Duration(seconds: 2))
                    as List;
            final exit = ReceivePort();
            final iso = Isolate(
              c[0] as SendPort,
              terminateCapability: c[1] as Capability,
            );
            iso.addOnExitListener(exit.sendPort);
            iso.kill(priority: Isolate.beforeNextEvent);
            await exit.first.timeout(const Duration(seconds: 3));
            exit.close();
          } catch (_) {}
        }
      }
    },
  );
  group('시험 6 — open 등록 경계', () {
    test(
      'reserved, root gone before the open: settling cancels it, its lease comes back, a late open is refused',
      () async {
        final d = await _engine(path, 'o-reserved', 'reserved');
        final src = _Scope([row('o-reserved', d)]);
        OrphanDbRecovery.source = src;
        expect(await OrphanDbRecovery.reclaim(path), isTrue);
        expect(src.finished.single.reservations, [d.reservation]);
        expect(src.finished.single.ids, isEmpty);
        await refusedLate('o-reserved', {
          'path': path,
          'singleInstance': false,
          'srReservation': d.reservation,
        });
        expect(_fds(path), isEmpty, reason: 'no unregistered open handle');
      },
    );

    test(
      'opened in the helper, reply lost: the reservation names the handle, which is closed (fd 0) and proven',
      () async {
        final d = await _engine(path, 'o-reply-lost', 'reply_lost');
        expect(_fds(path), isNotEmpty);
        final src = _Scope([row('o-reply-lost', d)]);
        OrphanDbRecovery.source = src;
        expect(await OrphanDbRecovery.reclaim(path), isTrue);
        final f = src.finished.single;
        expect(f.ids, hasLength(1), reason: 'the open the root never heard of');
        expect(f.reservations, [d.reservation]);
        expect(_fds(path), isEmpty);
        await refusedLate('o-reply-lost', {
          'path': path,
          'singleInstance': false,
        });
      },
    );

    test(
      'a reservation of another helper is not settled here; it stays held',
      () async {
        final d = await _engine(path, 'o-foreign', 'reserved');
        final src = _Scope([
          {
            'owner': 'o-foreign',
            'handles': <Object>[],
            'reservations': [
              {'host': 'c' * 32, 'id': d.reservation},
            ],
            'provable': true,
          },
        ]);
        OrphanDbRecovery.source = src;
        expect(await OrphanDbRecovery.reclaim(path), isFalse);
        expect(src.finished.where((f) => f.reservations.isNotEmpty), isEmpty);
      },
    );

    test(
      'live engine: ordinary opens and the scope open leave no reservation behind; the scope open uses the scope reservation',
      () async {
        final ready = ReceivePort();
        await Isolate.spawn(_liveEngine, [ready.sendPort, path, 'o-live']);
        final r = await ready.first as List;
        ready.close();
        expect(r[0], 0, reason: 'each ordinary open forgets its reservation');
        expect(r[1], 'opened', reason: 'the one open inside the scope');
        expect(r[2], 1, reason: 'kept until the scope is over');
        expect(r[3], 0);
      },
    );
  });

  group('시험 10·11 — borrowed/exchange 중단, 늦은 정리 무결성', () {
    Future<void> publishedJournal() async {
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
    }

    test('an engine dies inside its exchange (borrowed handle mid-transaction, record published): the borrowed '
        'handle is closed first, then the exchange is handed over and its record recovered; admission resumes; '
        'late events from the dead engine change nothing', () async {
      await publishedJournal();
      final d = await _engine(path, 'o-exchange', 'borrowed_txn');
      // The test deliberately sends late requests to the *same live helper*.
      // Darwin FULL sync under host-suite load can exceed its normal 2s idle
      // retirement grace. Ordinary pings keep this synthetic endpoint alive
      // until those assertions run; no lease/receipt or retire policy changes.
      final latePort = OrphanDbRecovery.lookupHelper('o-exchange')!;
      final lateHelper = SqfliteIsolate(sendPort: latePort);
      final keepLateEndpoint =
          Platform.isMacOS && Platform.environment['IOS_S1_DARWIN_HOST'] == '1'
          ? Timer.periodic(const Duration(milliseconds: 100), (_) {
              unawaited(lateHelper.ping());
            })
          : null;
      addTearDown(() => keepLateEndpoint?.cancel());
      final src = _Scope([row('o-exchange', d, handle: true, exchange: true)]);
      OrphanDbRecovery.source = src;
      DatabaseStorage.reclaimOrphans = OrphanDbRecovery.reclaim;

      expect(await OrphanDbRecovery.reclaim(path), isTrue);
      expect(src.events, [
        'finish',
        'adopt',
      ], reason: 'handover only after the borrowed handle is proven closed');
      expect(src.finished.single.ids, [d.id]);
      expect(src.finished.single.reservations, [d.reservation]);
      expect(
        await File('$path.exchange.json').exists(),
        isFalse,
        reason: 'the record was recovered in the handed-over scope',
      );
      expect(await store.localDatasetId(), 'new-dataset');
      expect(_fds(path), isEmpty);

      // Admission resumes: ordinary writes through the app, WAL included.
      for (var i = 0; i < 20; i++) {
        await LocalDbService.setMeta('after_$i', 'v$i');
      }
      expect(await LocalDbService.getMeta('engine_uncommitted'), isNull);
      expect(await LocalDbService.getMeta('committed_before'), 'kept');
      await LocalDbService.closeDb(); // fds below are only what the dead engine could still hold
      Future<String> state() async {
        final db = await openAppDatabase(path, singleInstance: false);
        try {
          final rows = await db.rawQuery(
            'SELECT key, value FROM sync_meta ORDER BY key',
          );
          final check = await db.rawQuery('PRAGMA integrity_check');
          expect(check.single.values.single, 'ok');
          return sha256.convert(utf8.encode(jsonEncode(rows))).toString();
        } finally {
          await db.close();
        }
      }

      final before = await state();

      // 시험 11: the dead engine's late events — a late open with its old reservation, SQL on its old handle,
      // a repeated close of the same operation.
      final helper = SqfliteIsolate(
        sendPort: OrphanDbRecovery.lookupHelper('o-exchange')!,
      );
      await refusedLate('o-exchange', {
        'path': path,
        'singleInstance': false,
        'srReservation': d.reservation,
      });
      await expectLater(
        helper.handle(
          FfiMethodCall('execute', {
            'id': d.id,
            'sql': "INSERT INTO sync_meta(key, value) VALUES('late', 'x')",
          }),
        ),
        throwsA(anything),
      );
      await expectLater(
        helper.handle(FfiMethodCall('execute', {'id': d.id, 'sql': 'COMMIT'})),
        throwsA(anything),
      );
      final again =
          await helper.handle(
                FfiMethodCall('srSettleOpens', {
                  'reservations': [d.reservation],
                }),
              )
              as Map;
      expect(
        ((again['status'] as Map)['${d.reservation}'] as Map)['state'],
        'opened',
      );
      expect(_fds(path), isEmpty);
      expect(await state(), before, reason: 'values and integrity unchanged');
      keepLateEndpoint?.cancel();
      expect(await LocalDbService.getMeta('late'), isNull);
      await LocalDbService.closeDb();

      // 시험 13 (사용자 기능): a backup after the recovery is complete and readable.
      final backup = '${root.path}/after-recovery-backup.db';
      await LocalDbService.exportBackup(backup);
      final copy = await openAppDatabase(backup, singleInstance: false);
      expect(
        (await copy.rawQuery('PRAGMA integrity_check')).single.values.single,
        'ok',
      );
      expect(
        await copy.query('sync_meta', where: "key = 'after_19'"),
        hasLength(1),
      );
      await copy.close();
    });

    test(
      'a borrowed handle that cannot be proven closed keeps the exchange held: no handover, the record stays',
      () async {
        await publishedJournal();
        final d = await _engine(path, 'o-unproven', 'borrowed_txn');
        final src = _Scope([
          {
            'owner': 'o-unproven',
            'handles': [
              {'host': d.host, 'id': d.id},
              {
                'host': 'e' * 32,
                'id': 4,
              }, // a borrowed handle of a helper that is gone, exit unrecorded
            ],
            'reservations': <Object>[],
            'exchange': true,
            'provable': false,
          },
        ]);
        OrphanDbRecovery.source = src;
        await OrphanDbRecovery.reclaim(path);
        expect(src.events, ['finish', 'adopt_refused']);
        expect(await File('$path.exchange.json').exists(), isTrue);
        expect(await store.localDatasetId(), 'old-dataset');
      },
    );
  });
}
