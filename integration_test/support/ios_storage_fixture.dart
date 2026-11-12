import 'dart:io';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
// Fixture factory must retain sqflite's concrete factory mixin contract.
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/factory_mixin.dart';
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/mixin/factory.dart';
import 'package:safetyreport/services/bundled_sqlite.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/community/community_store.dart';

/// Fixture-only routing for unchanged storage scenario assertions. Every real
/// SQLite open uses the product bundled initializer/coordinated transport.
/// Cleanup requests normal SQL close ACK and proven-owned tree removal; it
/// never releases a native lease or synthesizes a helper receipt.
final class IosStorageFixture {
  static DatabaseFactory? _raw, _factory;
  static final _opened = <String, Set<Database>>{};
  static final _roots = <String>{};
  static Future<void> initialize() async {
    if (!Platform.isIOS) throw StateError('product iOS fixture required');
    if (_factory == null) {
      await BundledSqlite.initialize();
      _raw = databaseFactory;
      _factory = DatabaseStorage.decorateFactory(
        _raw!,
        (_) => _FixtureFactory(_raw!),
      );
    }
    databaseFactory = _factory!;
  }

  static DatabaseFactory get factory =>
      _factory ?? (throw StateError('iOS fixture not initialized'));
  static Future<Directory> temporary(String prefix) async {
    final root = await DatabaseFiles.temporary(prefix);
    _roots.add(root.path);
    return root;
  }

  static Future<void> _closePath(String path) async {
    await CommunityStore.closeForTest(path);
    for (final db in (_opened.remove(path) ?? <Database>{})) {
      if (db.isOpen) await db.close();
    }
  }

  static Future<void> closeRoot(Directory root) async {
    await LocalDbService.closeDb();
    for (final path
        in _opened.keys.where((name) => p.isWithin(root.path, name)).toList()) {
      await _closePath(path);
    }
  }

  static Future<void> removeOwned(Directory root) async {
    await closeRoot(root);
    await DatabaseFiles.remove(root, recursive: true);
    _roots.remove(root.path);
  }

  static Future<void> deleteDatabase(String path) async {
    if (p.basename(path).startsWith('standalone_reports')) {
      await LocalDbService.closeDb();
    }
    await _closePath(path);
    if (!_roots.any((root) => p.isWithin(root, path))) {
      throw StateError('fixture reset outside a proven-owned test root');
    }
    // Explicitly reset this synthetic fixture family, including archives left
    // by a previous successful replacement inside the same test. Production
    // first-creation/unknown-evidence checks remain enabled and unchanged.
    await DatabaseStorage.withExchange(path, () async {
      await DatabaseFiles.removeFamily(path);
      for (final entry in File(path).parent.listSync(followLinks: false)) {
        if (entry is File &&
            entry.path.startsWith('$path.') &&
            !entry.path.endsWith('.file-storage-connection.lock')) {
          await DatabaseFiles.remove(entry);
        }
      }
    });
  }
}

final class _FixtureFactory with SqfliteDatabaseFactoryMixin {
  _FixtureFactory(this.raw);
  final DatabaseFactory raw;
  @override
  Future<T> invokeMethod<T>(String method, [Object? arguments]) =>
      (raw as SqfliteInvokeHandler).invokeMethod<T>(method, arguments);
  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    final db = await DatabaseStorage.open(raw, path, options: options);
    IosStorageFixture._opened.putIfAbsent(path, () => {}).add(db);
    return db;
  }

  @override
  Future<void> deleteDatabase(String path) =>
      IosStorageFixture.deleteDatabase(path);
  @override
  Future<bool> databaseExists(String path) => raw.databaseExists(path);
  @override
  Future<String> getDatabasesPath() => raw.getDatabasesPath();
  @override
  Future<void> setDatabasesPath(String? path) async {
    if (path != null) await raw.setDatabasesPath(path);
  }

  @override
  Future<Uint8List> readDatabaseBytes(String path) async =>
      Uint8List.fromList(await DatabaseFiles.readBytes(File(path)));
  @override
  Future<void> writeDatabaseBytes(String path, Uint8List bytes) =>
      DatabaseStorage.withExchange(
        path,
        () => DatabaseFiles.writeBytes(File(path), bytes),
      );
}
