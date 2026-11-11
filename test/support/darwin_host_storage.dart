import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:app_file_storage/src/storage_platform.dart';
import 'package:app_file_storage/src/database_storage.dart';
import 'package:app_file_storage/src/database_file_operations.dart';
import 'package:app_file_storage/src/darwin_database_file_kernel.dart';
import 'package:app_file_storage/src/darwin_file_io.dart';

/// Explicit Mac counterpart of the existing non-native host fixture. SQL and
/// fake-ledger scenarios stay the same; file bytes/fsync/OFD use Darwin C. This
/// does not stand in for the product process coordinator/two-engine suite.
void configureDarwinHostForTest() {
  if (Platform.isMacOS && Platform.environment['IOS_S1_DARWIN_HOST'] == '1') {
    storagePlatformForTest ??= DarwinHostStorage();
  }
}

final class _Slot {
  _Slot(this.root, this.relative, this.handle);
  final int root, handle;
  final String relative;
  final refs = <int, int>{};
  final shared = <int, bool>{};
}

final class DarwinHostStorage implements StoragePlatform {
  static final library =
      Platform.environment['IOS_S1_HOST_CORE'] ??
      '${Directory.current.path}/.agent-runs/ios-s1/libsr_host_fixture.dylib';
  final lib = DynamicLibrary.open(library);
  final roots = <String, int>{};
  final workers = <String, Future<DarwinFileIo>>{};
  final slots = <String, _Slot>{};
  final tokens = <int, (_Slot, int)>{};
  int next = 0;
  @override
  bool get coordinated => false;
  @override
  Future<dynamic> invoke(String method, Map<String, Object?> args) =>
      storageChannel.invokeMethod<dynamic>(method, args);
  @override
  void listen(Future<void> Function(String) onDrain) {}
  void checkError(int error) {
    if (error != 0) throw FileSystemException('Darwin host IO:$error');
  }

  late final closeHandle = lib
      .lookupFunction<Int32 Function(Uint64), int Function(int)>('sr_close');
  T nativePath<T>(String value, T Function(Pointer<Uint8>, int) body) {
    final name = value.toNativeUtf8();
    try {
      return body(name.cast(), utf8.encode(value).length);
    } finally {
      calloc.free(name);
    }
  }

  (String, String, String) resolve(String name) {
    final path = p.normalize(p.absolute(name));
    for (final dir in [
      Directory.systemTemp,
      Directory('/tmp'),
      Directory.current,
    ]) {
      final canonical = dir.resolveSymbolicLinksSync();
      for (final spelling in [dir.path, canonical]) {
        if (p.equals(path, spelling) || p.isWithin(spelling, path)) {
          return (
            canonical,
            p.join(canonical, p.relative(path, from: spelling)),
            spelling,
          );
        }
      }
    }
    throw StateError('host fixture outside explicit roots:$path');
  }

  int root(String path) => roots.putIfAbsent(path, () {
    final out = calloc<Uint64>();
    try {
      nativePath(
        path,
        (p, n) => checkError(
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
  int open(int root, String relative, int purpose) {
    final out = calloc<Uint64>();
    try {
      nativePath(
        relative,
        (p, n) => checkError(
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
        ),
      );
      return out.value;
    } finally {
      calloc.free(out);
    }
  }

  void _matches(_Slot slot) {
    final error = nativePath(
      slot.relative,
      (p, n) =>
          lib.lookupFunction<
            Int32 Function(Uint64, Pointer<Uint8>, Uint64, Uint64),
            int Function(int, Pointer<Uint8>, int, int)
          >('sr_matches')(slot.root, p, n, slot.handle),
    );
    if (error == 70) {
      throw const DatabaseStorageBusy();
    } // ESTALE / inode replacement
    checkError(error);
  }

  late final range = lib
      .lookupFunction<
        Int32 Function(Uint64, Uint32, Uint32),
        int Function(int, int, int)
      >('sr_range');
  @override
  int acquire(String path, int offset, bool shared) {
    Directory(p.dirname(path)).createSync(recursive: true);
    final resolved = resolve('$path.file-storage-connection.lock');
    final slot = slots.putIfAbsent(
      resolved.$2,
      () => _Slot(
        root(resolved.$1),
        p.relative(resolved.$2, from: resolved.$1),
        open(
          root(resolved.$1),
          p.relative(resolved.$2, from: resolved.$1),
          DarwinFileIo.lockFile,
        ),
      ),
    );
    _matches(slot);
    final count = slot.refs[offset] ?? 0;
    if (count > 0 && (!shared || slot.shared[offset] != true)) {
      throw const DatabaseStorageBusy();
    }
    if (count == 0) {
      final error = range(slot.handle, offset, shared ? 1 : 2);
      if (error != 0) {
        if (slot.refs.isEmpty) {
          slots.remove(resolved.$2);
          checkError(closeHandle(slot.handle));
        }
        if (error == 35 || error == 13 || error == 16) {
          throw const DatabaseStorageBusy();
        }
        checkError(error);
      }
      slot.shared[offset] = shared;
    }
    slot.refs[offset] = count + 1;
    final id = ++next;
    tokens[id] = (slot, offset);
    return id;
  }

  @override
  void check(int token) {
    final entry = tokens[token];
    if (entry == null) throw const DatabaseStorageBusy();
    _matches(entry.$1);
  }

  @override
  void release(int token) {
    final entry = tokens[token];
    if (entry == null) return;
    final slot = entry.$1, offset = entry.$2, count = slot.refs[offset]!;
    if (count == 1) {
      checkError(range(slot.handle, offset, 0));
      slot.refs.remove(offset);
      slot.shared.remove(offset);
    } else {
      slot.refs[offset] = count - 1;
    }
    tokens.remove(token);
    if (slot.refs.isEmpty) {
      slots.removeWhere((_, s) => identical(s, slot));
      checkError(closeHandle(slot.handle));
    }
  }

  @override
  Future<String> identity(String path) async {
    final resolved = resolve(path),
        io = await worker(resolved.$1),
        name = p.relative(resolved.$2, from: resolved.$1);
    final h = await io.open(name, DarwinFileIo.readOnly);
    try {
      final id = await io.identity(h);
      await io.matches(name, h);
      return '${id.device}:${id.inode}';
    } finally {
      await io.close(h);
    }
  }

  Future<DarwinFileIo> worker(String root) => workers.putIfAbsent(
    root,
    () => DarwinFileIo.openRoot(root, hostLibraryPath: library),
  );
  @override
  Future<DatabaseFileOperations> kernel({
    required Future<File> Function(String path, {bool read}) path,
    required FutureOr<void> Function(String, String) fault,
    required Future<void> Function(Directory) recursiveRemove,
  }) async => _HostFiles(this, path, fault, recursiveRemove);
  static int releaseDeadLegacyLocks(String path) {
    final lib = DynamicLibrary.open(library),
        count = calloc<Uint64>(),
        name = Directory(path).resolveSymbolicLinksSync().toNativeUtf8();
    try {
      final error = lib
          .lookupFunction<
            Int32 Function(Pointer<Utf8>, Pointer<Uint64>),
            int Function(Pointer<Utf8>, Pointer<Uint64>)
          >('sr_test_release_legacy_locks')(name, count);
      if (error != 0) throw StateError('legacy fixture lock cleanup:$error');
      return count.value;
    } finally {
      calloc.free(name);
      calloc.free(count);
    }
  }
}

final class _HostFiles implements DatabaseFileOperations {
  _HostFiles(this.platform, this.validate, this.fault, this.recursiveRemove);
  final DarwinHostStorage platform;
  final Future<File> Function(String, {bool read}) validate;
  final FutureOr<void> Function(String, String) fault;
  final Future<void> Function(Directory) recursiveRemove;
  Future<(DarwinDatabaseFileKernel, File)> one(
    String path, {
    bool read = false,
  }) async {
    final checked = await validate(path, read: read),
        r = platform.resolve(checked.path);
    final k = DarwinDatabaseFileKernel(
      root: r.$1,
      files: await platform.worker(r.$1),
      admit: (path, {required read}) async {
        await validate(path, read: read);
      },
      fault: (point, path) =>
          fault(point, p.join(r.$3, p.relative(path, from: r.$1))),
    );
    return (k, File(r.$2));
  }

  @override
  Future<void> sync(File file) async {
    final (k, f) = await one(file.path, read: true);
    await k.sync(f);
  }

  @override
  Future<void> ensureDirectory(Directory dir) async {
    final (k, f) = await one(dir.path);
    await k.ensureDirectory(Directory(f.path));
  }

  @override
  Future<void> remove(FileSystemEntity entity, {bool recursive = false}) async {
    if (recursive) {
      await recursiveRemove(Directory(entity.path));
      return;
    }
    final (k, f) = await one(entity.path);
    await k.remove(f);
  }

  @override
  Future<void> removeFamily(String path) async {
    final (k, f) = await one(path);
    await k.removeFamily(f.path);
  }

  @override
  Future<void> rename(File from, File to) async {
    final (k, t) = await one(to.path);
    final (_, f) = await one(from.path);
    await k.rename(f, t);
  }

  @override
  Future<String> hash(File file) async {
    final (k, f) = await one(file.path, read: true);
    return k.hash(f);
  }

  @override
  Future<void> copy(
    File from,
    File to, {
    bool replace = true,
    String? stagingPath,
  }) async {
    final (k, t) = await one(to.path);
    final (input, f) = await one(from.path, read: true);
    await k.copyFrom(
      input,
      f,
      t,
      replace: replace,
      stagingPath: stagingPath == null
          ? null
          : platform.resolve(stagingPath).$2,
    );
  }

  @override
  Future<void> writeBytes(File file, List<int> bytes) async {
    final (k, f) = await one(file.path);
    await k.writeBytes(f, bytes);
  }

  @override
  Future<void> writeJournal(File file, Map<String, Object?> value) async {
    final (k, f) = await one(file.path);
    await k.writeJournal(f, value);
  }

  @override
  Future<void> removeSidecars(String path) async {
    final (k, f) = await one(path);
    await k.removeSidecars(f.path);
  }

  @override
  Future<void> atomicPublish(File from, File to) async {
    await removeSidecars(to.path);
    await copy(from, to);
  }
}
