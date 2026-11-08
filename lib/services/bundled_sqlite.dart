import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:path/path.dart' as p;

import 'file_storage.dart';
import 'local_db_service.dart' show LocalDbService;
import 'local_database_exchange.dart';
import 'orphan_db_recovery.dart';

/// One factory per Flutter engine/isolate. Capture the Android plugin's existing
/// directory before replacing its factory: FFI's default directory is different.
/// sqlite3 3.x supplies the native asset to the worker isolate as well.
class BundledSqlite {
  BundledSqlite._();

  static Future<void>? _initializing;

  static Future<void> initialize() {
    if (!Platform.isAndroid) return Future<void>.value();
    return _initializing ??= _initializeAndroid().catchError((
      Object error,
      StackTrace stack,
    ) {
      _initializing = null;
      Error.throwWithStackTrace(error, stack);
    });
  }

  /// Same per-engine SQLite helper as before, but its port is published under this engine's lease
  /// owner id so a later engine can ask it to close what a destroyed engine left open
  /// ([OrphanDbRecovery], file-storage-c2.md "engine 종료와 lease").
  static Future<void> _initializeAndroid() async {
    String? owner;
    try {
      owner = await DatabaseStorage.engineOwner();
    } catch (_) {}
    await install(
      platformFactory: databaseFactorySqflitePlugin,
      bundledFactory: owner == null
          ? databaseFactoryFfi
          : createDatabaseFactoryFfi(
              isolatePortServer: OwnerHelperPortServer(owner),
            ),
    );
    DatabaseStorage.reclaimOrphans = OrphanDbRecovery.reclaim;
    OrphanDbRecovery.recoverExchange = (family) =>
        LocalDatabaseExchange.recover(family);
    OrphanDbRecovery.startupFamilies = () async {
      final dir = await databaseFactory.getDatabasesPath();
      return [
        p.join(dir, 'standalone_reports.db'),
        p.join(dir, LocalDbService.demoDbFileName),
      ];
    };
  }

  @visibleForTesting
  static Future<void> install({
    required DatabaseFactory platformFactory,
    required DatabaseFactory bundledFactory,
  }) async {
    final existingPath = await platformFactory.getDatabasesPath();
    sqfliteFfiInit();
    await bundledFactory.setDatabasesPath(existingPath);
    databaseFactory = bundledFactory;
  }
}
