// XCTest-only host. No fault/control method is registered by the product app.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:safetyreport/services/bundled_sqlite.dart';
import 'package:safetyreport/services/darwin_sqlite.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/sqlite_connection.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:safetyreport/community/community_store.dart';
// Test-only fast exchange probe; product callers use DatabaseStorage.
// ignore: implementation_imports
import 'package:app_file_storage/src/storage_platform.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(home: Scaffold(body: Text('IOS-S1 XCTest storage host'))),
  );
}

Map<String, Object?> _rawHold(Object? arguments) {
  final args = (arguments! as List).cast<Object?>();
  final db = openDarwinSqlite(args[0]! as String, readOnly: true);
  try {
    db.select('SELECT * FROM engine_proof');
    File('${args[0]}.raw-started').writeAsStringSync('opened');
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!File('${args[0]}.raw-release').existsSync()) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('raw_release_not_received');
      }
      sleep(const Duration(milliseconds: 10));
    }
    return {'closed': true};
  } finally {
    db.close();
  }
}

@pragma('vm:entry-point')
void iosOwnerEngineMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('sr.storage.engine-test');
  Database? db;
  final txnGate = Completer<void>(), txnStarted = Completer<void>();
  Future<void>? transaction, raw;
  Object? rawError;
  dynamic cursor;
  var preserveOnDrain = false;
  try {
    await BundledSqlite.initialize();
    DatabaseStorage.onDrain = (family) async {
      if (!preserveOnDrain) {
        await db?.close();
        db = null;
      }
    };
    channel.setMethodCallHandler((call) async {
      try {
        final args = (call.arguments as Map?)?.cast<String, Object?>() ?? {};
        switch (call.method) {
          case 'open':
            final path = args['path']! as String;
            db = await openAppDatabase(
              path,
              singleInstance: false,
              version: 1,
              onConfigure: (db) async {
                await db.rawQuery('PRAGMA journal_mode=WAL');
              },
              onCreate: (db, _) async {
                await db.execute(
                  'CREATE TABLE engine_proof(id INTEGER PRIMARY KEY,value TEXT)',
                );
              },
            );
            await db!.rawInsert(
              'INSERT OR IGNORE INTO engine_proof VALUES(1,?)',
              ['committed 한글'],
            );
            return {'owner': await DatabaseStorage.engineOwner(), 'path': path};
          case 'holdExchange':
            final path = db!.path;
            await db!.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
            await db!.rawQuery('PRAGMA journal_mode=DELETE');
            await db!.close();
            db = null;
            final prepared = '$path.prepared.db';
            await DatabaseStorage.withExchange(
              prepared,
              () => DatabaseFiles.copy(File(path), File(prepared)),
            );
            final next = await openAppDatabase(prepared, singleInstance: false);
            await next.rawUpdate('UPDATE engine_proof SET value=? WHERE id=1', [
              'published 한글',
            ]);
            await next.close();
            final store = await CommunityStore.open(
              path: '${File(path).parent.path}/community.db',
            );
            await store.setMeta('local_dataset_id', 'engine-old-dataset');
            await store.setMeta('dataset_history', '[]');
            preserveOnDrain = true;
            final reached = Completer<Map<String, Object?>>();
            DatabaseFiles.faultForTest = (point, name) async {
              if (point != 'journal_committed' ||
                  name != '$path.exchange.json') {
                return;
              }
              final record =
                  jsonDecode(
                        utf8.decode(await DatabaseFiles.readBytes(File(name))),
                      )
                      as Map;
              if (record['stage'] != 'published') return;
              db = await openAppDatabase(path, singleInstance: false);
              transaction = db!.transaction((tx) async {
                await tx.rawInsert('INSERT INTO engine_proof VALUES(2,?)', [
                  'borrowed must rollback',
                ]);
                reached.complete({'next_dataset': record['next_dataset']});
                await txnGate.future;
              });
              await Completer<void>().future;
            };
            unawaited(
              LocalDatabaseExchange.publish(
                destination: path,
                prepared: prepared,
                store: store,
                reason: 'ios_s1_real_engine_exchange',
                commit: () => DatabaseFiles.copy(File(prepared), File(path)),
              ).catchError((Object error, StackTrace stack) {
                if (!reached.isCompleted) reached.completeError(error, stack);
              }),
            );
            return await reached.future;
          case 'recoverExchange':
            final path = args['path']! as String;
            final store = await CommunityStore.open(
              path: '${File(path).parent.path}/community.db',
            );
            var adopted = false;
            OrphanDbRecovery.recoverExchange = (family) async {
              if (!await DatabaseStorage.isExclusive(family)) {
                throw StateError('adopted_exchange_not_exclusive');
              }
              adopted = true;
              await LocalDatabaseExchange.recover(family, store: store);
            };
            final deadline = DateTime.now().add(const Duration(seconds: 15));
            while ((await DatabaseStorage.detachedOwners(path)).isNotEmpty) {
              await OrphanDbRecovery.reclaim(path);
              if (DateTime.now().isAfter(deadline)) {
                throw StateError('borrowed_exchange_receipt_not_ready');
              }
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            if (!adopted) throw StateError('exchange_not_adopted');
            final read = await openAppDatabase(path, singleInstance: false);
            try {
              final values = await read.rawQuery(
                'SELECT * FROM engine_proof ORDER BY id',
              );
              if (values.length != 1 ||
                  values.single['value'] != 'published 한글') {
                throw StateError('borrowed_transaction_not_rolled_back');
              }
              if ((await read.rawQuery(
                    'PRAGMA integrity_check',
                  )).single.values.single !=
                  'ok') {
                throw StateError('exchange_integrity');
              }
            } finally {
              await read.close();
            }
            final dataset = await store.localDatasetId();
            await LocalDatabaseExchange.recover(path, store: store);
            if (await store.localDatasetId() != dataset ||
                await File('$path.exchange.json').exists()) {
              throw StateError('exchange_recovery_not_idempotent');
            }
            await CommunityStore.closeForTest(store.path);
            return {
              'adopted': adopted,
              'dataset': dataset,
              'detached': await DatabaseStorage.detachedOwners(path),
            };
          case 'hold':
            preserveOnDrain = true;
            transaction = db!.transaction((tx) async {
              await tx.rawInsert('INSERT INTO engine_proof VALUES(2,?)', [
                'must rollback',
              ]);
              txnStarted.complete();
              await txnGate.future;
            });
            await txnStarted.future;
            // The cursor belongs to a separate connection, so it does not wait
            // behind this transaction's executor admission.
            final read = await openAppDatabase(
              db!.path,
              readOnly: true,
              singleInstance: false,
            );
            cursor = await read.rawQueryCursor(
              'SELECT * FROM engine_proof',
              [],
              bufferSize: 1,
            );
            await cursor.moveNext();
            final port = await OwnerHelperPortServer.ensureCurrent(
              databaseFactory,
              db!.path,
            );
            final helper = SqfliteIsolate(sendPort: port!);
            final reg =
                await helper.handle(const FfiMethodCall('srRawRegister'))
                    as Map;
            raw = DatabaseStorage.readActivity(
              db!.path,
              () async {
                await helper.handle(
                  FfiMethodCall('srRawStart', {
                    'workerId': reg['workerId'],
                    'path': db!.path,
                    'entry': _rawHold,
                    'args': [db!.path],
                  }),
                );
              },
              workerHost: reg['hostId'] as String,
              workerId: reg['workerId'] as int,
            );
            raw = raw!.catchError((Object e, StackTrace st) {
              rawError = '$e\n$st';
            });
            // Parent returns while txn/cursor/raw are deliberately live. Its
            // engine is then destroyed by XCTest, never synthetically detached.
            final deadline = DateTime.now().add(const Duration(seconds: 10));
            while (!await File('${db!.path}.raw-started').exists()) {
              if (rawError != null) {
                throw StateError('raw_worker_failed:$rawError');
              }
              if (DateTime.now().isAfter(deadline)) {
                throw StateError('raw_worker_not_started');
              }
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            return {'held': true};
          case 'partial':
            final path = args['path']! as String;
            final reclaimed = await OrphanDbRecovery.reclaim(path);
            final platform = storagePlatform();
            final drain = await platform.invoke('dbDrain', {'path': path});
            var busy = false;
            try {
              final ex = await platform.invoke('dbExchange', {'token': drain});
              await platform.invoke('dbRelease', {'token': ex});
            } on PlatformException catch (e) {
              if (e.code != 'DATABASE_BUSY') rethrow;
              busy = true;
            } finally {
              await platform.invoke('dbRelease', {'token': drain});
            }
            return {
              'reclaimed': reclaimed,
              'busy': busy,
              'remaining': await DatabaseStorage.detachedOwners(path),
            };
          case 'releaseRaw':
            await File(
              '${args['path']}.raw-release',
            ).writeAsString('finish normally');
            return true;
          case 'recover':
            final path = args['path']! as String;
            var reclaimed = false;
            final deadline = DateTime.now().add(const Duration(seconds: 15));
            while ((await DatabaseStorage.detachedOwners(path)).isNotEmpty) {
              reclaimed = await OrphanDbRecovery.reclaim(path) || reclaimed;
              if (DateTime.now().isAfter(deadline)) {
                throw StateError('helper_receipt_not_ready');
              }
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            await DatabaseStorage.withExchange(path, () async {
              final read = await openAppDatabase(
                path,
                readOnly: true,
                singleInstance: false,
              );
              try {
                final rows = await read.rawQuery(
                  'SELECT * FROM engine_proof ORDER BY id',
                );
                if (rows.length != 1 ||
                    rows.single['value'] != 'committed 한글') {
                  throw StateError('mixed_or_uncommitted_dataset');
                }
              } finally {
                await read.close();
              }
            });
            return {
              'reclaimed': reclaimed,
              'detached': await DatabaseStorage.detachedOwners(path),
            };
          case 'close':
            if (!txnGate.isCompleted) txnGate.complete();
            await transaction;
            await raw;
            await cursor?.close();
            await db?.close();
            db = null;
            return true;
          case 'temporary':
            return (await (await getApplicationSupportDirectory()).createTemp(
              'engine-receipt-',
            )).path;
          default:
            throw UnsupportedError(call.method);
        }
      } catch (e, st) {
        throw PlatformException(
          code: call.method,
          message: '$e',
          details: '$st',
        );
      }
    });
    await channel.invokeMethod<void>('ready', {
      'owner': await DatabaseStorage.engineOwner(),
    });
  } catch (e, st) {
    await channel.invokeMethod<void>('failed', {'error': '$e', 'stack': '$st'});
  }
}
