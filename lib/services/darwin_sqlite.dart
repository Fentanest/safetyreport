import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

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
sqlite.Database openDarwinSqlite(String path, {required bool readOnly}) {
  if (!Platform.isIOS) throw UnsupportedError('darwin_sqlite_initializer');
  if (path.contains('\x00') ||
      !p.isAbsolute(path) ||
      p.split(path).contains('..')) {
    throw ArgumentError('database_path');
  }
  final filename = path.toNativeUtf8(), out = calloc<Pointer<native.sqlite3>>();
  try {
    // SQLITE_OPEN_NOFOLLOW is a public SQLite flag (pinned amalgamation).
    final status = native.sqlite3_open_v2(
      filename.cast(),
      out,
      (readOnly ? 0x1 : 0x2 | 0x4) | 0x01000000,
      nullptr,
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
    calloc.free(filename);
    calloc.free(out);
  }
}

SqfliteFfiInit darwinSqliteInitializer(List<(String, String)> roots) => () {
  if (!Platform.isIOS) throw UnsupportedError('darwin_sqlite_initializer');
  transport.sqfliteFfiHandler = _DarwinHandler(
    transport.sqfliteFfiHandler,
    roots,
  );
};

final class _DarwinHandler implements transport.SqfliteFfiHandler {
  _DarwinHandler(this.delegate, this.roots);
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
    final io = await DarwinFileIo.openRoot(selected.$2);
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
      final parent = p.dirname(relative);
      if (parent != '.') {
        final h = await io.open(parent, DarwinFileIo.directory);
        await io.close(h);
      }
      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        await checked(relative + suffix, missing: true);
      }
      final db = openDarwinSqlite(
        canonical,
        readOnly: args['readOnly'] == true,
      );
      try {
        await checked(relative);
        return db;
      } catch (_) {
        db.close();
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
