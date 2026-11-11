import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'database_storage.dart' show DatabaseStorageBusy;
import 'posix_io.dart';
import 'database_file_kernel.dart';
import 'database_file_operations.dart';
import 'storage_platform.dart';

final class LinuxStoragePlatform implements StoragePlatform {
  @override
  bool get coordinated => false;
  @override
  Future<dynamic> invoke(String method, Map<String, Object?> arguments) =>
      storageChannel.invokeMethod<dynamic>(method, arguments);
  @override
  void listen(Future<void> Function(String) onDrain) {}
  @override
  int acquire(String path, int range, bool shared) =>
      _LinuxLocks.acquire(path, range, shared);
  @override
  void check(int token) => _LinuxLocks.check(token);
  @override
  void release(int token) => _LinuxLocks.release(token);
  @override
  Future<String> identity(String path) async => PosixIo.identity(path);
  @override
  Future<DatabaseFileOperations> kernel({
    required Future<File> Function(String path, {bool read}) path,
    required FutureOr<void> Function(String point, String path) fault,
    required Future<void> Function(Directory) recursiveRemove,
  }) async => DatabaseFileKernel(
    path: path,
    fault: fault,
    recursiveRemove: recursiveRemove,
  );
}

class _Slot {
  _Slot(this.fd, this.inode);
  final int fd;
  final String inode;
  final refs = <int, int>{};
  final shared = <int, bool>{};
}

class _LinuxLocks {
  static final slots = <String, _Slot>{},
      tokens = <int, ({String path, int range})>{};
  static int next = 0;
  static int acquire(String path, int range, bool shared) {
    final lock = '$path.file-storage-connection.lock';
    Directory(p.dirname(lock)).createSync(recursive: true);
    final slot = slots.putIfAbsent(
      lock,
      () => _Slot(PosixIo.open(lock, lockFile: true), PosixIo.identity(lock)),
    );
    if (PosixIo.identity(lock) != slot.inode) throw const DatabaseStorageBusy();
    final count = slot.refs[range] ?? 0;
    if (count > 0 && (!shared || slot.shared[range] != true)) {
      throw const DatabaseStorageBusy();
    }
    if (count == 0 && !PosixIo.range(slot.fd, range, shared: shared)) {
      if (slot.refs.isEmpty) {
        PosixIo.close(slot.fd);
        slots.remove(lock);
      }
      throw const DatabaseStorageBusy();
    }
    slot.refs[range] = count + 1;
    slot.shared[range] = shared;
    final id = ++next;
    tokens[id] = (path: lock, range: range);
    return id;
  }

  static void check(int id) {
    final token = tokens[id];
    if (token == null ||
        PosixIo.identity(token.path) != slots[token.path]!.inode) {
      throw const DatabaseStorageBusy();
    }
  }

  static void release(int id) {
    final token = tokens.remove(id);
    if (token == null) return;
    final slot = slots[token.path]!;
    final n = slot.refs[token.range]! - 1;
    if (n == 0) {
      if (!PosixIo.range(slot.fd, token.range, unlock: true)) {
        throw const DatabaseStorageBusy();
      }
      slot.refs.remove(token.range);
      slot.shared.remove(token.range);
    } else {
      slot.refs[token.range] = n;
    }
    if (slot.refs.isEmpty) {
      PosixIo.close(slot.fd);
      slots.remove(token.path);
    }
  }
}
