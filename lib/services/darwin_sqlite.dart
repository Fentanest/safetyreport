import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'darwin_sqlite_vfs.dart';

// Internal checked worker, shared with the iOS storage adapter.
// ignore: implementation_imports
import 'package:app_file_storage/src/darwin_file_io.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// Pinned transport hook; only this iOS initializer replaces its IO handler.
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/sqflite_ffi_impl.dart' as transport;
import 'package:sqlite3/sqlite3.dart' as sqlite;
// Use the SAME native asset as sqlite3.fromPointer, never a system SQLite copy.
// ignore: implementation_imports
import 'package:sqlite3/src/ffi/libsqlite3.g.dart' as native;

/// No fallback when the bundled VFS cannot honor NOFOLLOW. This API is also
/// used by the registered read-only raw worker; it never creates parent dirs.
sqlite.Database openDarwinSqlite(
  String path, {
  required bool readOnly,
  String? vfs,
}) {
  if (!Platform.isIOS) throw UnsupportedError('darwin_sqlite_initializer');
  if (path.contains('\x00') ||
      !p.isAbsolute(path) ||
      p.split(path).contains('..')) {
    throw ArgumentError('database_path');
  }
  final filename = path.toNativeUtf8(),
      out = calloc<Pointer<native.sqlite3>>(),
      vfsName = vfs?.toNativeUtf8();
  try {
    // SQLITE_OPEN_NOFOLLOW is a public SQLite flag (pinned amalgamation).
    final status = native.sqlite3_open_v2(
      filename.cast(),
      out,
      (readOnly ? 0x1 : 0x2 | 0x4) | 0x01000000,
      vfsName?.cast() ?? nullptr,
    );
    if (status != 0) {
      final handle = out.value;
      if (handle != nullptr) {
        final closed = native.sqlite3_close_v2(handle);
        if (closed != 0) throw StateError('sqlite_failed_open_close:$closed');
      }
      throw StateError('sqlite_nofollow_open:$status');
    }
    final db = sqlite.sqlite3.fromPointer(out.value.cast());
    try {
      for (final entry in {
        'synchronous': 2,
        'fullfsync': 1,
        'checkpoint_fullfsync': 1,
      }.entries) {
        db.execute('PRAGMA ${entry.key}=${entry.value}');
        final value = db.select('PRAGMA ${entry.key}').single.values.single;
        if (value != entry.value) {
          throw StateError('sqlite_durability_readback:${entry.key}');
        }
      }
      return db;
    } catch (_) {
      db.close();
      rethrow;
    }
  } finally {
    if (vfsName != null) calloc.free(vfsName);
    calloc.free(filename);
    calloc.free(out);
  }
}

SqfliteFfiInit darwinSqliteInitializer(
  List<(String, String)> roots,
  int owner,
) => () {
  if (!Platform.isIOS) throw UnsupportedError('darwin_sqlite_initializer');
  final guards = <sqlite.Database, DarwinSqliteVfs>{};
  transport.srAfterDatabaseClose = (db) {
    final guard = guards[db];
    if (guard != null) {
      guard.close();
      guards.remove(db);
    }
  };
  transport.sqfliteFfiHandler = _DarwinHandler(
    transport.sqfliteFfiHandler,
    roots,
    owner,
    guards,
  );
};

final class _DarwinHandler implements transport.SqfliteFfiHandler {
  _DarwinHandler(this.delegate, this.roots, this.owner, this.guards);
  final Map<sqlite.Database, DarwinSqliteVfs> guards;
  final int owner;
  final transport.SqfliteFfiHandler delegate;
  final List<(String, String)> roots;
  @override
  Future<sqlite.Database> openPlatform(Map args) async {
    final path = args['path']! as String;
    if (path == ':memory:') return sqlite.sqlite3.openInMemory();
    if (path.startsWith('file:') ||
        path.contains('\x00') ||
        p.split(path).contains('..')) {
      throw ArgumentError('database_path');
    }
    (String, String)? selected;
    String? canonical;
    for (final root in roots) {
      for (final spelling in [root.$1, root.$2]) {
        if (p.isWithin(spelling, path)) {
          selected = root;
          canonical = p.join(root.$2, p.relative(path, from: spelling));
          break;
        }
      }
      if (selected != null) break;
    }
    if (selected == null) throw StateError('sqlite_private_root');
    final io = await DarwinFileIo.openRoot(selected.$2, owner: owner);
    final relative = p.relative(canonical!, from: selected.$2);
    Future<void> checked(String name, {bool missing = false}) async {
      try {
        final h = await io.open(name, DarwinFileIo.readOnly);
        try {
          await io.matches(name, h);
          if (await io.protectionClass(h) != 3) {
            throw StateError('sqlite_family_protection');
          }
        } finally {
          await io.close(h);
        }
      } on DarwinStorageException catch (e) {
        if (!missing || e.errno != 2) rethrow;
      }
    }

    try {
      final reservation = args['srReservation'];
      if (reservation is! int) {
        throw StateError('sqlite_helper_reservation_required');
      }
      final match = RegExp(
        r'^(.+?\.db)(?:[.].*|-(?:wal|shm|journal)(?:[.].*)?)?$',
      ).firstMatch(p.basename(canonical));
      late final int mainLease;
      {
        final identity = await io.rootIdentity();
        // A database directly in Documents has dirname '.'. The coordinator
        // stores normalized root-relative paths, so './name' is a different
        // key even though it names the same file. Keep the exact identity and
        // owner/host/resource checks; normalize only this derived lock key.
        final lock = p.normalize(
          p.join(
            p.dirname(relative),
            '${match?[1] ?? p.basename(canonical)}.file-storage-connection.lock',
          ),
        );
        final snapshot = (await io.coordinate(owner, 'snapshot', {}))! as Map;
        final ownerName =
            ((owner >> 32) & 0xffffffff).toRadixString(16).padLeft(8, '0') +
            (owner & 0xffffffff).toRadixString(16).padLeft(8, '0');
        final records = (snapshot['rows']! as List)
            .cast<Map>()
            .where(
              (r) =>
                  r['owner'] == ownerName &&
                  r['rootDevice'] == identity[0] &&
                  r['rootInode'] == identity[1] &&
                  r['path'] == lock &&
                  r['host'] == transport.srHostId &&
                  r['resource'] == reservation &&
                  (r['role'] == 2 || r['role'] == 4) &&
                  (r['kind'] == 1 || r['kind'] == 7),
            )
            .toList();
        if (records.isEmpty) {
          throw StateError('sqlite_reservation_root_identity');
        }
        await io.coordinate(owner, 'dbCheck', {'token': records.first['id']});
        mainLease = int.parse(records.first['id'] as String);
      }
      final parent = p.dirname(relative);
      if (parent != '.') {
        final h = await io.open(parent, DarwinFileIo.directory);
        await io.close(h);
      }
      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        await checked(relative + suffix, missing: true);
      }
      final guard = DarwinSqliteVfs(roots, owner, mainLease, canonical);
      late final sqlite.Database db;
      try {
        db = openDarwinSqlite(
          canonical,
          readOnly: args['readOnly'] == true,
          vfs: guard.name,
        );
      } catch (_) {
        guard.close();
        rethrow;
      }
      try {
        await checked(relative);
        guards[db] = guard;
        return db;
      } catch (_) {
        db.close();
        guard.close();
        rethrow;
      }
    } finally {
      await io.dispose();
    }
  }

  @override
  Future<void> deleteDatabasePlatform(String path) =>
      throw StateError('database_exchange_required');
  @override
  Future<void> writeDatabaseBytesPlatform(String path, Uint8List bytes) =>
      throw StateError('database_exchange_required');
  @override
  Future<Uint8List> readDatabaseBytesPlatform(String path) =>
      throw StateError('database_checked_snapshot_required');
  @override
  Future<bool> handleDatabaseExistsPlatform(String path) =>
      delegate.handleDatabaseExistsPlatform(path);
  @override
  String getDatabasesPathPlatform() => delegate.getDatabasesPathPlatform();
  @override
  Future<void> handleOptionsPlatform(Map args) =>
      delegate.handleOptionsPlatform(args);
}
