import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
// The same pinned SQLite native asset as the helper connection.
// ignore: implementation_imports
import 'package:sqlite3/src/ffi/libsqlite3.g.dart' as native;

@Native<Pointer<native.sqlite3_vfs> Function(Pointer<Char>)>(
  symbol: 'sqlite3_vfs_find',
  assetId: 'package:sqlite3/src/ffi/libsqlite3.g.dart',
)
external Pointer<native.sqlite3_vfs> _find(Pointer<Char> name);
@Native<Int Function(Pointer<native.sqlite3_vfs>)>(
  symbol: 'sqlite3_vfs_unregister',
  assetId: 'package:sqlite3/src/ffi/libsqlite3.g.dart',
)
external int _unregister(Pointer<native.sqlite3_vfs> vfs);

typedef _Open =
    Int Function(
      Pointer<native.sqlite3_vfs>,
      Pointer<Char>,
      Pointer<native.sqlite3_file>,
      Int,
      Pointer<Int>,
    );
typedef _Delete = Int Function(Pointer<native.sqlite3_vfs>, Pointer<Char>, Int);
typedef _Close = Int Function(Pointer<native.sqlite3_file>);

final class _Family {
  _Family(this.lease);
  final int lease;
  int files = 0;
}

/// A per-connection wrapper around the bundled default VFS. It retains its
/// original IO methods, including FULL sync, locking and shared memory. Only
/// checked path admission and actual file-close lifetime are added. ATTACH
/// names are observed after SQLite has evaluated SQL and bound parameters.
final class DarwinSqliteVfs {
  DarwinSqliteVfs(this.roots, this.owner, this.mainLease, String mainPath)
    : mainFamily = _family(mainPath) {
    base = _find(nullptr);
    if (base == nullptr) throw StateError('sqlite_vfs_missing');
    vfs = calloc<native.sqlite3_vfs>();
    vfs
        .cast<Uint8>()
        .asTypedList(sizeOf<native.sqlite3_vfs>())
        .setAll(
          0,
          base.cast<Uint8>().asTypedList(sizeOf<native.sqlite3_vfs>()),
        );
    name = 'sr-ios-$owner-$mainLease-${vfs.address}';
    namePointer = name.toNativeUtf8();
    vfs.ref.zName = namePointer.cast();
    vfs.ref.pNext = nullptr;
    _openCallback = NativeCallable<_Open>.isolateLocal(
      _open,
      exceptionalReturn: 14,
    );
    _deleteCallback = NativeCallable<_Delete>.isolateLocal(
      _delete,
      exceptionalReturn: 2570,
    );
    vfs.ref.xOpen = _openCallback.nativeFunction;
    vfs.ref.xDelete = _deleteCallback.nativeFunction;
    final result = native.sqlite3_vfs_register(vfs, 0);
    if (result != 0) throw StateError('sqlite_vfs_register:$result');
  }
  final List<(String, String)> roots;
  final int owner, mainLease;
  final String mainFamily;
  final lib = DynamicLibrary.process();
  late final Pointer<native.sqlite3_vfs> base, vfs;
  late final String name;
  late final Pointer<Utf8> namePointer;
  late final NativeCallable<_Open> _openCallback;
  late final NativeCallable<_Delete> _deleteCallback;
  final rootHandles = <String, int>{};
  final families = <String, _Family>{};
  final files = <int>{};
  bool disposed = false;
  Object? failure;

  static String _family(String path) {
    final plain = path.replaceFirst(RegExp(r'-(wal|shm|journal)$'), '');
    final match = RegExp(
      r'^(.+?\.db)(?:[.].*|-(?:wal|shm|journal)(?:[.].*)?)?$',
    ).firstMatch(p.basename(plain));
    return match == null ? plain : p.join(p.dirname(plain), match[1]!);
  }

  late final _health = lib.lookupFunction<Int32 Function(), int Function()>(
    'sr_storage_health',
  );
  late final _uncertain = lib.lookupFunction<Void Function(), void Function()>(
    'sr_storage_uncertain',
  );
  late final _closeHandle = lib
      .lookupFunction<Int32 Function(Uint64), int Function(int)>('sr_close');
  late final _release = lib
      .lookupFunction<Int32 Function(Uint64, Uint64), int Function(int, int)>(
        'sr_lease_release',
      );
  void _check(int result) {
    if (result == 0) result = _health();
    if (result != 0) throw StateError('sqlite_checked_io:$result');
  }

  T _path<T>(String path, T Function(Pointer<Uint8>, int) action) {
    final bytes = utf8.encode(path), pointer = path.toNativeUtf8();
    try {
      return action(pointer.cast(), bytes.length);
    } finally {
      calloc.free(pointer);
    }
  }

  (String, int, String) _resolve(String name) {
    if (!p.isAbsolute(name) ||
        name.contains('\x00') ||
        p.split(name).any((v) => v == '..' || v == '.')) {
      throw StateError('sqlite_vfs_path');
    }
    for (final root in roots) {
      for (final spelling in [root.$1, root.$2]) {
        if (!p.isWithin(spelling, name)) continue;
        final canonical = p.join(root.$2, p.relative(name, from: spelling));
        final handle = rootHandles.putIfAbsent(root.$2, () {
          final out = calloc<Uint64>();
          try {
            _path(
              root.$2,
              (p, n) => _check(
                lib.lookupFunction<
                  Int32 Function(Pointer<Uint8>, Uint64, Pointer<Uint64>),
                  int Function(Pointer<Uint8>, int, Pointer<Uint64>)
                >('sr_root_open')(p, n, out),
              ),
            );
            return out.value;
          } finally {
            calloc.free(out);
          }
        });
        return (canonical, handle, p.relative(canonical, from: root.$2));
      }
    }
    throw StateError('sqlite_vfs_private_root');
  }

  void _opened(int root, String relative, int purpose, {bool missing = false}) {
    final out = calloc<Uint64>();
    try {
      final result = _path(
        relative,
        (p, n) =>
            lib.lookupFunction<
              Int32 Function(
                Uint64,
                Pointer<Uint8>,
                Uint64,
                Uint32,
                Pointer<Uint64>,
              ),
              int Function(int, Pointer<Uint8>, int, int, Pointer<Uint64>)
            >('sr_open')(root, p, n, purpose, out),
      );
      if (result == 2 && missing) return;
      _check(result);
    } finally {
      if (out.value != 0) _check(_closeHandle(out.value));
      calloc.free(out);
    }
  }

  void _checked(int root, String relative, {required bool missing}) {
    final parent = p.dirname(relative);
    if (parent != '.') _opened(root, parent, 4);
    _opened(root, relative, 1, missing: missing);
  }

  int _acquire(int root, String relative) {
    final out = calloc<Uint64>();
    try {
      _path(
        '$relative.file-storage-connection.lock',
        (p, n) => _check(
          lib.lookupFunction<
            Int32 Function(
              Uint64,
              Uint64,
              Pointer<Uint8>,
              Uint64,
              Uint64,
              Pointer<Uint64>,
            ),
            int Function(int, int, Pointer<Uint8>, int, int, Pointer<Uint64>)
          >('sr_sqlite_child_acquire')(owner, root, p, n, mainLease, out),
        ),
      );
      return out.value;
    } finally {
      calloc.free(out);
    }
  }

  int _open(
    Pointer<native.sqlite3_vfs> _,
    Pointer<Char> name,
    Pointer<native.sqlite3_file> file,
    int flags,
    Pointer<Int> outFlags,
  ) {
    _Family? group;
    String? key;
    var wrapped = false;
    try {
      if (name != nullptr) {
        final resolved = _resolve(name.cast<Utf8>().toDartString());
        _checked(resolved.$2, resolved.$3, missing: true);
        key = _family(resolved.$1);
        group = families[key];
        if (group == null && flags & 0x100 != 0) {
          // SQLITE_OPEN_MAIN_DB includes ATTACH
          group = _Family(
            key == mainFamily
                ? 0
                : _acquire(
                    resolved.$2,
                    p.relative(
                      key,
                      from: roots
                          .firstWhere((r) => p.isWithin(r.$2, resolved.$1))
                          .$2,
                    ),
                  ),
          );
          families[key] = group;
        }
        // Journal/WAL files must belong to an admitted main connection.
        if (group == null && flags & (0x800 | 0x80000) != 0) {
          throw StateError('sqlite_vfs_unadmitted_sidecar');
        }
      }
      final result = base.ref.xOpen
          .asFunction<
            int Function(
              Pointer<native.sqlite3_vfs>,
              Pointer<Char>,
              Pointer<native.sqlite3_file>,
              int,
              Pointer<Int>,
            )
          >()(base, name, file, flags | 0x01000000, outFlags);
      if (file.ref.pMethods != nullptr) {
        _wrap(file, group, key);
        wrapped = true;
      }
      if (result == 0 && name != nullptr) {
        final resolved = _resolve(name.cast<Utf8>().toDartString());
        _checked(resolved.$2, resolved.$3, missing: false);
      }
      return result;
    } catch (error) {
      // SQLite does not own a failed xOpen. Close our successful base open
      // through the wrapper so its FD and family lease receive real receipts.
      if (file.ref.pMethods != nullptr) {
        final closed = file.ref.pMethods.ref.xClose
            .asFunction<int Function(Pointer<native.sqlite3_file>)>()(file);
        file.ref.pMethods = nullptr;
        if (closed != 0) _uncertain();
      }
      failure = error;
      return 14;
    } finally {
      if (!wrapped && group != null && group.files == 0 && key != null) {
        families.remove(key);
        if (group.lease != 0) {
          final error = _release(owner, group.lease);
          if (error != 0) {
            failure = StateError('sqlite_child_release:$error');
            _uncertain();
          }
        }
      }
    }
  }

  void _wrap(Pointer<native.sqlite3_file> file, _Family? group, String? key) {
    final original = file.ref.pMethods,
        copy = calloc<native.sqlite3_io_methods>();
    copy
        .cast<Uint8>()
        .asTypedList(sizeOf<native.sqlite3_io_methods>())
        .setAll(
          0,
          original.cast<Uint8>().asTypedList(
            sizeOf<native.sqlite3_io_methods>(),
          ),
        );
    group?.files++;
    files.add(file.address);
    late final NativeCallable<_Close> callback;
    callback = NativeCallable<_Close>.isolateLocal((
      Pointer<native.sqlite3_file> file,
    ) {
      file.ref.pMethods = original;
      final result = original.ref.xClose
          .asFunction<int Function(Pointer<native.sqlite3_file>)>()(file);
      if (result != 0) {
        _uncertain();
        failure = StateError('sqlite_vfs_close:$result');
        return result;
      }
      files.remove(file.address);
      if (group != null && --group.files == 0 && key != null) {
        families.remove(key);
        if (group.lease != 0) {
          final released = _release(owner, group.lease);
          if (released != 0) {
            _uncertain();
            failure = StateError('sqlite_child_close:$released');
          }
        }
      }
      scheduleMicrotask(() {
        callback.close();
        calloc.free(copy);
      });
      return 0;
    }, exceptionalReturn: 4106);
    copy.ref.xClose = callback.nativeFunction;
    file.ref.pMethods = copy;
  }

  int _delete(Pointer<native.sqlite3_vfs> _, Pointer<Char> name, int syncDir) {
    try {
      final resolved = _resolve(name.cast<Utf8>().toDartString());
      _checked(resolved.$2, resolved.$3, missing: true);
      final result = base.ref.xDelete
          .asFunction<
            int Function(Pointer<native.sqlite3_vfs>, Pointer<Char>, int)
          >()(base, name, syncDir);
      if (result == 0 && syncDir != 0) {
        final out = calloc<Uint64>();
        try {
          _path(p.dirname(resolved.$3), (path, n) {
            if (p.dirname(resolved.$3) == '.') {
              _check(
                lib.lookupFunction<Int32 Function(Uint64), int Function(int)>(
                  'sr_sync',
                )(resolved.$2),
              );
            } else {
              _check(
                lib.lookupFunction<
                  Int32 Function(
                    Uint64,
                    Pointer<Uint8>,
                    Uint64,
                    Uint32,
                    Pointer<Uint64>,
                  ),
                  int Function(int, Pointer<Uint8>, int, int, Pointer<Uint64>)
                >('sr_open')(resolved.$2, path, n, 4, out),
              );
              _check(
                lib.lookupFunction<Int32 Function(Uint64), int Function(int)>(
                  'sr_sync',
                )(out.value),
              );
            }
          });
        } finally {
          if (out.value != 0) _check(_closeHandle(out.value));
          calloc.free(out);
        }
      }
      return result;
    } catch (error) {
      failure = error;
      return 2570;
    }
  }

  void close() {
    if (disposed) return;
    if (files.isNotEmpty ||
        families.values.any((g) => g.files != 0 || g.lease != 0)) {
      throw StateError('sqlite_vfs_file_close_unproven');
    }
    _check(_health());
    _check(_unregister(vfs));
    for (final handle in rootHandles.values) {
      _check(_closeHandle(handle));
    }
    _openCallback.close();
    _deleteCallback.close();
    calloc.free(namePointer);
    calloc.free(vfs);
    disposed = true;
  }
}
