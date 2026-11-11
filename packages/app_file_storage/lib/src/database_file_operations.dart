import 'dart:io';

/// Byte operations only. Path admission and family leases belong to the storage
/// platform; implementing this interface does not authorize a SQLite open.
abstract interface class DatabaseFileOperations {
  Future<void> sync(File file);
  Future<void> ensureDirectory(Directory directory);
  Future<void> remove(FileSystemEntity entity, {bool recursive = false});
  Future<void> removeFamily(String path);
  Future<void> rename(File source, File target);
  Future<String> hash(File file);
  Future<void> copy(
    File source,
    File target, {
    bool replace = true,
    String? stagingPath,
  });
  Future<void> writeBytes(File file, List<int> bytes);
  Future<void> writeJournal(File file, Map<String, Object?> value);
  Future<void> removeSidecars(String path);
  Future<void> atomicPublish(File prepared, File target);
}
