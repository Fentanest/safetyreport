// ignore_for_file: implementation_imports, depend_on_referenced_packages
// Astra 7절 7 (B2 release gate): the engine that took a dead engine's exchange over dies before its
// recovery completed; another engine takes it over again and finishes the recovery. Two real engine
// isolates (each with its own OrphanDbRecovery state) talk to one model of the native ledger kept in the
// test isolate: adopt moves the drain/exchange to the claimant, a live claimant is never listed, and a
// claimant that dies is listed again (Kotlin OrphanReclaimBridgeTest covers the real bridge).
import '../support/darwin_host_storage.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';

/// Native ledger model: who holds the dead exchange, who is attached.
class _Ledger {
  String holder = 'x'; // the engine whose drain/exchange it is
  final attached = <String>{};
  final events = <String>[];

  Object? handle(String me, List<Object?> call) {
    switch (call[0]) {
      case 'list':
        return attached.contains(holder)
            ? <Map<String, Object?>>[]
            : [
                {
                  'owner': holder,
                  'handles': <Object>[],
                  'reservations': <Object>[],
                  'exchange': true,
                  'provable': false,
                },
              ];
      case 'finish':
        events.add('finish:$me');
        return 0;
      case 'adopt':
        final target = call[1] as String;
        if (attached.contains(target) || target != holder) {
          events.add('adopt_refused:$me');
          return 'refused';
        }
        events.add('adopt:$target->$me');
        holder = me;
        return {'drain': 'd', 'exchange': 'e'};
    }
    return null;
  }
}

class _RemoteSource implements ReceiptLeaseSource, ExchangeAdoptingSource {
  _RemoteSource(this.ledger, this.me);
  final SendPort ledger;
  final String me;
  Future<Object?> _ask(List<Object?> call) async {
    final reply = ReceivePort();
    ledger.send([me, call, reply.sendPort]);
    final r = await reply.first;
    reply.close();
    return r;
  }

  @override
  Future<List<Map<String, Object?>>> detachedOwners(String family) async => [
    for (final r in await _ask(['list']) as List)
      Map<String, Object?>.from(r as Map),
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
  }) async => await _ask(['finish']) as int;
  @override
  Future<Map<String, String>> adopt(
    ReclaimClaim claim,
    String owner,
    String family,
  ) async {
    final r = await _ask(['adopt', owner]);
    if (r is! Map) throw StateError('database_owner_attached');
    return Map<String, String>.from(r);
  }
}

/// An engine: runs reclaim(path) [rounds] times when asked, reporting each result; ends when told to.
Future<void> _engine(List<Object> a) async {
  final control = a[0] as SendPort, ledger = a[1] as SendPort;
  final me = a[2] as String, path = a[3] as String, storePath = a[4] as String;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  final store = await CommunityStore.open(scopeRoot: '$storePath.scope', 
    path: storePath,
    factory: databaseFactoryFfi,
  );
  OrphanDbRecovery.sink = (_) {};
  OrphanDbRecovery.source = _RemoteSource(ledger, me);
  OrphanDbRecovery.recoverExchange = (family) =>
      LocalDatabaseExchange.recover(family, store: store);
  // The protection is the native ledger's (modelled); the body runs as the adopted scope would run it.
  OrphanDbRecovery.runAdopted = (family, tokens, body) => body();
  final inbox = ReceivePort();
  control.send(inbox.sendPort);
  await for (final m in inbox) {
    if (m == 'reclaim') {
      control.send(await OrphanDbRecovery.reclaim(path));
    } else {
      inbox.close();
    }
  }
  // The root ends with whatever it still holds (an unfinished recovery is simply abandoned with it).
  Isolate.exit();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    '7: the claimant dies holding the handed-over exchange; another engine takes it over again and recovers',
    () async {
      final root = await Directory.systemTemp.createTemp('b2-gate7-');
      addTearDown(() => root.delete(recursive: true));
      configureDarwinHostForTest();
      sqfliteFfiInit();
      final path = '${root.path}/standalone_reports.db';
      final storePath = '${root.path}/community.db';
      final seed = await databaseFactoryFfi.openDatabase(path);
      await seed.close();
      final store = await CommunityStore.open(scopeRoot: '$storePath.scope', 
        path: storePath,
        factory: databaseFactoryFfi,
      );
      await store.setMeta('local_dataset_id', 'old-dataset');
      await store.setMeta('dataset_history', '[]');
      await CommunityStore.closeForTest(storePath);
      // A record no engine can recover yet.
      await File('$path.exchange.json').writeAsString('{"format_version":999}');

      final model = _Ledger();
      final ledger = ReceivePort()
        ..listen((m) {
          final me = (m as List)[0] as String;
          (m[2] as SendPort).send(model.handle(me, (m[1] as List).cast()));
        });
      addTearDown(ledger.close);

      Future<(SendPort, ReceivePort, ReceivePort)> start(String me) async {
        final control = ReceivePort(), exited = ReceivePort();
        model.attached.add(me);
        await Isolate.spawn(_engine, [
          control.sendPort,
          ledger.sendPort,
          me,
          path,
          storePath,
        ], onExit: exited.sendPort);
        final bc = control.asBroadcastStream();
        final inbox = await bc.first as SendPort;
        final results = ReceivePort();
        bc.listen(results.sendPort.send);
        return (inbox, results, exited);
      }

      final a = await start('a');
      final aResults = StreamIterator(a.$2);
      a.$1.send('reclaim');
      await aResults.moveNext();
      expect(
        aResults.current,
        isFalse,
        reason: 'recovery refused: a keeps the scope',
      );
      expect(model.events, ['finish:a', 'adopt:x->a']);
      expect(model.holder, 'a');

      final b = await start('b');
      final bResults = StreamIterator(b.$2);
      b.$1.send('reclaim');
      await bResults.moveNext();
      expect(
        bResults.current,
        isFalse,
        reason: 'a is alive: nothing is listed for b',
      );
      expect(model.holder, 'a');

      // a's engine is destroyed: its root ends; natively it becomes a detached owner.
      a.$1.send('end');
      await a.$3.first;
      model.attached.remove('a');

      // The record becomes recoverable (a valid published marker).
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
      b.$1.send('reclaim');
      await bResults.moveNext();
      expect(bResults.current, isTrue);
      expect(
        model.events,
        ['finish:a', 'adopt:x->a', 'finish:b', 'adopt:a->b'],
        reason: 'the same leases handed over again, never released in between',
      );
      expect(await File('$path.exchange.json').exists(), isFalse);
      final check = await CommunityStore.open(scopeRoot: '$storePath.scope', 
        path: storePath,
        factory: databaseFactoryFfi,
      );
      expect(await check.localDatasetId(), 'new-dataset');
      await CommunityStore.closeForTest(storePath);
      b.$1.send('end');
      await b.$3.first;
    },
  );
}
