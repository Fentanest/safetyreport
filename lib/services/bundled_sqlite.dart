import 'dart:io';
import 'package:path_provider/path_provider.dart';
// Pinned creator-exit policy is set only by the separate iOS initializer.
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/isolate_io.dart'
    show srSelfCleanupOnCreatorExit;
import 'darwin_sqlite.dart';
import '../community/community_store.dart' show communityStoreFileName;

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
    if (Platform.isIOS) {
      return _initializing ??= _initializeDarwin().catchError((
        Object error,
        StackTrace stack,
      ) {
        _initializing = null;
        Error.throwWithStackTrace(error, stack);
      });
    }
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
        // ENGINE-ORPHAN 3.3: a destroyed engine's bootstrap body record (community family) is reclaimed on
        // its helper's scope/exit evidence, so a later engine's preparation is not blocked forever.
        p.join(dir, communityStoreFileName),
      ];
    };
  }

  static Future<void> _initializeDarwin() async {
    final owner = await DatabaseStorage.engineOwner();
    if (owner == null || owner.isEmpty) {
      throw StateError('ios_owner_registration_required');
    }
    final oldPath = await databaseFactorySqflitePlugin.getDatabasesPath();
    final roots = <(String, String)>[];
    for (final dir in [
      Directory(oldPath),
      await getTemporaryDirectory(),
      Directory.systemTemp,
      await getApplicationSupportDirectory(),
    ]) {
      roots.add((dir.path, await dir.resolveSymbolicLinks()));
    }
    srSelfCleanupOnCreatorExit = true;
    await install(
      platformFactory: databaseFactorySqflitePlugin,
      bundledFactory: createDatabaseFactoryFfi(
        ffiInit: darwinSqliteInitializer(roots, int.parse('0x$owner')),
        isolatePortServer: OwnerHelperPortServer(owner),
      ),
    );
    OrphanDbRecovery.configureDarwinCoordinator();
    DatabaseStorage.reclaimOrphans = OrphanDbRecovery.reclaim;
    OrphanDbRecovery.recoverExchange = (family) =>
        LocalDatabaseExchange.recover(family);
    OrphanDbRecovery.startupFamilies = () async => [
      p.join(oldPath, 'standalone_reports.db'),
      p.join(oldPath, LocalDbService.demoDbFileName),
    ];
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
