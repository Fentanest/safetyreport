import 'dart:async';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import 'database_storage.dart';
import 'storage_platform.dart';
import 'database_file_operations.dart';
import 'private_files.dart';
import 'darwin_storage_platform.dart';

/// Database-root file IO has a separate domain from generic PrivateFiles/GC.
/// SQLite row/schema serialization and journal state decisions stay in callers.
class DatabaseFiles {
  static FutureOr<void> Function(String point, String path)? faultForTest;
  static Future<void> step(String point, String path) async =>
      faultForTest?.call(point, path);
  static Future<File> _path(String path, {bool read = false}) async =>
      File(await DatabaseStorage.validateFile(path, read: read));
  static Future<void> validateTarget(String path) async {
    if (Platform.isIOS) {
      return (storagePlatform() as DarwinStoragePlatform).validateSqliteTarget(
        path,
      );
    }
    await DatabaseStorage.validateFile(path);
  }

  static Future<String> identity(File file) =>
      storagePlatform().identity(file.path);
  static Future<DatabaseFileOperations> get _io => storagePlatform().kernel(
    path: _path,
    fault: step,
    recursiveRemove: (dir) => PrivateFiles.remove(dir, recursive: true),
  );
  static Future<List<int>> readBytes(File file) async {
    if (Platform.isIOS) {
      return (storagePlatform() as DarwinStoragePlatform).readBytes(file.path);
    }
    return file.readAsBytes();
  }

  static Future<void> sync(File file) async => (await _io).sync(file);
  static Future<void> ensureDirectory(Directory directory) async =>
      (await _io).ensureDirectory(directory);
  static Future<Directory> temporary(String prefix) async => Platform.isIOS
      ? (storagePlatform() as DarwinStoragePlatform).createTemporary(
          Directory.systemTemp,
          prefix,
          database: true,
        )
      : PrivateFiles.createTemp(
          Platform.isAndroid
              ? await getTemporaryDirectory()
              : Directory.systemTemp,
          prefix,
        );
  static Future<void> remove(
    FileSystemEntity entity, {
    bool recursive = false,
  }) async => (await _io).remove(entity, recursive: recursive);
  static Future<void> removeFamily(String path) async =>
      (await _io).removeFamily(path);
  static Future<void> rename(File from, File to) async =>
      (await _io).rename(from, to);
  static Future<String> hash(File file) async => (await _io).hash(file);
  static Future<void> copy(
    File from,
    File to, {
    bool replace = true,
    String? stagingPath,
  }) async =>
      (await _io).copy(from, to, replace: replace, stagingPath: stagingPath);
  static Future<void> writeBytes(File file, List<int> bytes) async =>
      (await _io).writeBytes(file, bytes);
  static Future<void> writeJournal(
    File file,
    Map<String, Object?> value,
  ) async => (await _io).writeJournal(file, value);
  static Future<void> removeSidecars(String path) async =>
      (await _io).removeSidecars(path);
  static Future<void> atomicPublish(File from, File to) async {
    await DatabaseStorage.requireClosedExchange(to.path);
    await (await _io).atomicPublish(from, to);
  }

  /// A byte-only main-file snapshot must never omit a live WAL/hot journal.
  /// Actual managed SQLite handles must have acknowledged close as well.
  static Future<void> requireCheckpointedClosed(String path) async {
    await DatabaseStorage.requireClosedExchange(path);
    await requireStandaloneFile(path);
  }

  /// Prepared input is an immutable, closed private snapshot supplied by the
  /// caller. Reject an obvious WAL/hot-journal dependency rather than omit it.
  static Future<void> requireStandaloneFile(String path) async {
    if (Platform.isIOS) {
      return (storagePlatform() as DarwinStoragePlatform).requireStandalone(
        path,
      );
    }
    for (final suffix in ['-wal', '-shm', '-journal']) {
      final side = File(await DatabaseStorage.validateFile(path + suffix));
      if (await side.exists() && await side.length() != 0) {
        throw StateError('자료 저장이 끝난 뒤 다시 시도해 주세요.');
      }
    }
  }

  /// Process-life legacy Dart reference lock. Same append mode and OS lock, no
  /// TTL/detach release. Failed acquisition closes its FD; native IO stays C4.
  static Future<RandomAccessFile?> processLifeLock(String path) async {
    RandomAccessFile? fd;
    try {
      fd = await File(path).open(mode: FileMode.append);
      await fd.lock(FileLock.exclusive);
      return fd;
    } catch (_) {
      await fd?.close();
      return null;
    }
  }
}
