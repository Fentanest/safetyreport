// ENGINE-ORPHAN 3.4 (helper patch P11) on the REAL sqflite_common_ffi helper isolate: a sealed control
// body scope rolls back only the uncommitted transaction it exclusively owns, refuses that body's later
// SQL/COMMIT, leaves other scopes' transactions alone, and is never `quiescent` while any work on its
// reserved family is unattributable. No state is injected; every value is read from SQLite.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// ignore: implementation_imports
import 'package:sqflite_common/src/mixin/factory.dart'
    show SqfliteInvokeHandler;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart'
    show srControlScopeZoneKey;

void main() {
  late Directory root;
  late DatabaseFactory factory;
  late SqfliteInvokeHandler port;

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    root = await Directory.systemTemp.createTemp('helper-body-scope-');
    factory = createDatabaseFactoryFfi();
    port = factory as SqfliteInvokeHandler;
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  Future<int> reserve(String path) async =>
      ((await port.invokeMethod<dynamic>('srOpenReserve', {'path': path}))
              as Map)['reservation']
          as int;
  Future<String> settle(int rid) async =>
      (((await port.invokeMethod<dynamic>('srSettleScope', {
                    'scopes': [rid],
                  }))
                  as Map)['status']
              as Map)['$rid']
          as String;
  Future<int> rows(String path) async {
    final reader = await factory.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      return (await reader.rawQuery('SELECT COUNT(*) AS n FROM t')).first['n']
          as int;
    } finally {
      await reader.close();
    }
  }

  Future<Database> prepared(String path) async {
    final db = await factory.openDatabase(path);
    await db.execute('CREATE TABLE IF NOT EXISTS t(v INTEGER)');
    return db;
  }

  test(
    'cached connection: sealed scope rolls back its own open transaction, refuses its late COMMIT',
    () async {
      final path = '${root.path}/community.db';
      final shared = await prepared(path); // cached BEFORE the body (borrowed)
      final rid = await reserve(path);
      final latch = Completer<void>();
      final inTxn = Completer<void>();
      final body = runZoned(
        () => shared.transaction((txn) async {
          await txn.insert('t', {'v': 1});
          inTxn.complete();
          await latch
              .future; // body alive but its scope will be revoked (plugin-only detach)
          await txn.insert('t', {'v': 2});
        }),
        zoneValues: {srControlScopeZoneKey: rid},
      );
      await inTxn.future;
      expect(await settle(rid), 'quiescent');
      latch.complete();
      await expectLater(body, throwsA(anything)); // late SQL / COMMIT refused
      expect(
        await rows(path),
        0,
        reason: 'uncommitted body work was rolled back',
      );
      // The borrowed connection itself stays usable for unrelated (untagged) work.
      await shared.insert('t', {'v': 9});
      expect(await rows(path), 1);
      // A sealed scope never admits again, even a fresh request naming it.
      await expectLater(
        runZoned(
          () => shared.insert('t', {'v': 3}),
          zoneValues: {srControlScopeZoneKey: rid},
        ),
        throwsA(anything),
      );
      await shared.close();
    },
  );

  test('another scope\'s transaction is untouched', () async {
    final a = '${root.path}/community.db', b = '${root.path}/other.db';
    final dbA = await prepared(a), dbB = await prepared(b);
    final ridA = await reserve(a), ridB = await reserve(b);
    final latch = Completer<void>(), started = Completer<void>();
    final other = runZoned(
      () => dbB.transaction((txn) async {
        await txn.insert('t', {'v': 1});
        started.complete();
        await latch.future;
        await txn.insert('t', {'v': 2});
      }),
      zoneValues: {srControlScopeZoneKey: ridB},
    );
    await started.future;
    expect(await settle(ridA), 'quiescent');
    latch.complete();
    await other;
    expect(await rows(b), 2, reason: 'scope B committed normally');
    await dbA.close();
    await dbB.close();
  });

  test(
    'untagged open transaction on the reserved family keeps the scope busy (no false quiescent)',
    () async {
      final path = '${root.path}/community.db';
      final shared = await prepared(path);
      final rid = await reserve(path);
      final latch = Completer<void>(), started = Completer<void>();
      // A body request that lost its zone tag cannot be attributed: it must block the evidence.
      final untagged = shared.transaction((txn) async {
        await txn.insert('t', {'v': 1});
        started.complete();
        await latch.future;
      });
      await started.future;
      expect(await settle(rid), 'busy');
      latch.complete();
      await untagged;
      expect(await rows(path), 1, reason: 'untagged work is never rolled back');
      expect(await settle(rid), 'quiescent');
      await shared.close();
    },
  );

  test(
    'review P3-3: busy only because of family work → the idle waiter completes when that work ends (no polling)',
    () async {
      final path = '${root.path}/community.db';
      final shared = await prepared(path);
      final rid = await reserve(path);
      final latch = Completer<void>(), started = Completer<void>();
      final untagged = shared.transaction((txn) async {
        await txn.insert('t', {'v': 1});
        started.complete();
        await latch.future;
      });
      await started.future;
      expect(await settle(rid), 'busy');
      var woke = false;
      final idle = port
          .invokeMethod<dynamic>('srWhenScopeFamilyIdle', {'scope': rid})
          .then((r) {
            woke = true;
            return (r as Map)['idle'];
          });
      // No wake while the transaction is open (its own COMMIT below is the completion that wakes it).
      await pumpEventQueue();
      expect(woke, isFalse);
      latch.complete();
      await untagged;
      expect(await idle, 'idle');
      expect(await settle(rid), 'quiescent');
      expect(
        (await port.invokeMethod<dynamic>('srWhenScopeFamilyIdle', {
              'scope': 424242,
            })
            as Map)['idle'],
        'unknown',
      );
      await shared.close();
    },
  );

  test(
    'round-2 P3-C: a request queued behind the open transaction is part of the family work — wake only after it',
    () async {
      final path = '${root.path}/community.db';
      final shared = await prepared(path);
      final rid = await reserve(path);
      final latch = Completer<void>(), started = Completer<void>();
      final order = <String>[];
      final untagged = shared.transaction((txn) async {
        await txn.insert('t', {'v': 1});
        started.complete();
        await latch.future;
      });
      await started.future;
      // Queued behind the transaction (non-transaction handler queue), not yet run.
      final queued = shared
          .rawQuery('SELECT COUNT(*) AS n FROM t')
          .then((_) => order.add('queued'));
      await pumpEventQueue();
      expect(await settle(rid), 'busy');
      // At the moment the helper wakes us, the family must really be idle (queued work included):
      // settling right then is quiescent.
      final idle = port
          .invokeMethod<dynamic>('srWhenScopeFamilyIdle', {'scope': rid})
          .then(
            (r) async =>
                order.add('idle:${(r as Map)['idle']}:${await settle(rid)}'),
          );
      await pumpEventQueue();
      expect(order, isEmpty);
      latch.complete();
      await untagged;
      await queued;
      await idle;
      expect(order, containsAll(['queued', 'idle:idle:quiescent']));
      await shared.close();
    },
  );

  test('unknown rid is unknown, never quiescent', () async {
    expect(await settle(987654), 'unknown');
  });

  test('open cursor owned by the scope is closed by settle', () async {
    final path = '${root.path}/community.db';
    final shared = await prepared(path);
    for (var i = 0; i < 5; i++) {
      await shared.insert('t', {'v': i});
    }
    final rid = await reserve(path);
    final cursor = await runZoned(
      () => shared.rawQueryCursor('SELECT v FROM t', null, bufferSize: 1),
      zoneValues: {srControlScopeZoneKey: rid},
    );
    expect(await cursor.moveNext(), isTrue);
    expect(await settle(rid), 'quiescent');
    await expectLater(cursor.moveNext(), throwsA(anything));
    await shared.close();
  });
}
