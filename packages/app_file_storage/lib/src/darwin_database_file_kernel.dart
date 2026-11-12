import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'darwin_file_io.dart';
import 'database_file_operations.dart';
import 'durable_file_io.dart';

/// A kernel bound to one pinned private root. The platform must supply lease
/// admission for every path and hold that lease until the operation completes.
/// This is intentionally not selected for DB use before the owner coordinator
/// exists. It never reopens a checked path with dart:io, including for hashing.
final class DarwinDatabaseFileKernel implements DatabaseFileOperations {
  DarwinDatabaseFileKernel({
    required this.root,
    required this.files,
    required this.admit,
    required this.fault,
  });

  /// Canonical spelling returned at the trusted-root boundary, not resolved for
  /// each descendant. The C worker independently pins and validates that root.
  final String root;
  final DurableFileIo files;
  final Future<void> Function(String path, {required bool read}) admit;
  final FutureOr<void> Function(String point, String path) fault;

  Future<String> _path(String path, {bool read = false}) async {
    // Reject traversal before normalization: normalizing a/../b can conceal a
    // symlink in a. Aliases are resolved only when the trusted root is acquired.
    if (!p.isAbsolute(path) ||
        path.contains('\x00') ||
        p.split(path).any((part) => part == '..' || part == '.')) {
      throw ArgumentError('invalid_file_path');
    }
    if (!p.isWithin(root, path)) throw StateError('outside_storage_root');
    await admit(path, read: read);
    return p.relative(path, from: root);
  }

  Future<T> _opened<T>(
    String relative,
    int purpose,
    Future<T> Function(int) body,
  ) async {
    final h = await files.open(relative, purpose);
    try {
      return await body(h);
    } finally {
      await files.close(h);
    }
  }

  Future<void> _syncParent(String relative) async {
    final parent = p.dirname(relative);
    if (parent == '.') {
      await files.syncRoot();
    } else {
      await _opened(parent, DarwinFileIo.directory, files.sync);
    }
  }

  Future<bool> _exists(String relative) async {
    try {
      await _opened(relative, DarwinFileIo.readOnly, (_) async {});
      return true;
    } on DarwinStorageException catch (error) {
      if (error.errno == 2) {
        return false;
      } // ENOENT only; policy errors propagate.
      rethrow;
    }
  }

  @override
  Future<void> sync(File file) async {
    final name = await _path(file.path, read: true);
    await _opened(name, DarwinFileIo.readOnly, (h) async {
      await fault('file_sync', file.path);
      await files.sync(h);
      await files.matches(name, h);
    });
    await _syncParent(name);
  }

  @override
  Future<void> ensureDirectory(Directory directory) async {
    if (directory.path == root) {
      await admit(root, read: false);
      await files.syncRoot();
      return;
    }
    final relative = await _path(directory.path);
    var current = '';
    for (final part in p.split(relative)) {
      current = current.isEmpty ? part : '$current/$part';
      try {
        await files.mkdir(current);
      } on DarwinStorageException catch (error) {
        if (error.errno != 17) rethrow; // EEXIST must still be a checked dir.
        await _opened(current, DarwinFileIo.directory, (_) async {});
      }
    }
  }

  @override
  Future<void> remove(FileSystemEntity entity, {bool recursive = false}) async {
    final name = await _path(entity.path);
    // No generic recursive GC may cross a DB family. Directory deletion needs
    // the separate owned-tree policy, never PrivateFiles' pathname recursion.
    if (recursive) throw UnsupportedError('owned_tree_removal_required');
    if (!await _exists(name)) return;
    await fault('remove', entity.path);
    await files.unlink(name);
  }

  @override
  Future<void> removeFamily(String path) async {
    for (final suffix in ['', '-wal', '-shm', '-journal']) {
      await remove(File(path + suffix));
    }
  }

  @override
  Future<void> rename(File source, File target) async {
    final from = await _path(source.path), to = await _path(target.path);
    await fault('rename', target.path);
    // C checks both parents and syncs both after rename; EXDEV is an error.
    await files.rename(from, to);
  }

  Stream<List<int>> _chunks(int h) async* {
    while (true) {
      final bytes = await files.read(h);
      if (bytes.isEmpty) break;
      yield bytes;
    }
  }

  Future<String> _hash(String name) =>
      _opened(name, DarwinFileIo.readOnly, (h) async {
        final digest = await sha256.bind(_chunks(h)).single;
        await files.matches(name, h);
        return digest.toString();
      });

  @override
  Future<String> hash(File file) async =>
      _hash(await _path(file.path, read: true));

  @override
  Future<void> copy(
    File source,
    File target, {
    bool replace = true,
    String? stagingPath,
  }) => copyFrom(
    this,
    source,
    target,
    replace: replace,
    stagingPath: stagingPath,
  );

  /// Checked source and target may have different pinned private roots. Only
  /// the target's sibling stage is renamed; source reads keep their own FD and
  /// identity checks. Never reopen a source pathname through Dart File IO.
  Future<void> copyFrom(
    DarwinDatabaseFileKernel sourceKernel,
    File source,
    File target, {
    bool replace = true,
    String? stagingPath,
  }) async {
    final input = await sourceKernel._path(source.path, read: true);
    final output = await _path(target.path);
    final stageFile = File(stagingPath ?? '${target.path}.file-storage-part');
    final stage = await _path(stageFile.path);
    if (source.path == target.path ||
        source.path == stageFile.path ||
        output == stage) {
      throw ArgumentError('same_database_path');
    }
    if (p.dirname(output) != p.dirname(stage)) {
      throw ArgumentError('sibling_staging_required');
    }
    await ensureDirectory(target.parent);
    if (!replace && await _exists(output)) throw StateError('파일 이름이 이미 있어요.');
    await sourceKernel._opened(input, DarwinFileIo.readOnly, (reader) async {
      final original = await sourceKernel.files.identity(reader);
      final originalHash = await sourceKernel._hash(input);
      await sourceKernel.files.matches(input, reader);
      await _opened(stage, DarwinFileIo.createExclusive, (writer) async {
        try {
          await for (final bytes in sourceKernel._chunks(reader)) {
            await files.write(writer, Uint8List.fromList(bytes));
            await fault('copy_chunk', target.path);
          }
          await fault('file_sync', target.path);
          await files.sync(writer);
          if ((await files.identity(writer)).size != original.size) {
            throw StateError('사본 내용이 달라 저장하지 않았어요.');
          }
          await files.matches(stage, writer);
          if (await _hash(stage) != originalHash ||
              await sourceKernel._hash(input) != originalHash) {
            throw StateError('사본 내용이 달라 저장하지 않았어요.');
          }
          await sourceKernel.files.matches(input, reader);
          if (!replace && await _exists(output)) {
            throw StateError('파일 이름이 이미 있어요.');
          }
          await rename(stageFile, target);
          await fault('published', target.path);
        } catch (_) {
          // Retire only this call's exclusively created, still-open stage, and
          // only while the original input inode/size/full hash is still intact.
          // A pre-existing stage never reaches this block; an unproven source,
          // uncertain close or a process kill preserves the recovery evidence.
          try {
            await files.matches(stage, writer);
            await sourceKernel.files.matches(input, reader);
            if ((await sourceKernel.files.identity(reader)).size ==
                    original.size &&
                await sourceKernel._hash(input) == originalHash) {
              await files.matches(stage, writer);
              await files.unlink(stage);
            }
          } catch (_) {
            /* No proof: keep the stage for recovery. */
          }
          rethrow;
        }
      });
    });
  }

  @override
  Future<void> writeBytes(File file, List<int> bytes) async {
    final name = await _path(file.path);
    if (!await _exists(name)) {
      await _writeNew(name, bytes, 'file_sync', file.path);
      await _syncParent(name);
      return;
    }
    final stageFile = File('${file.path}.file-storage-write');
    final stage = await _path(stageFile.path),
        expected = Uint8List.fromList(bytes);
    await _opened(name, DarwinFileIo.readOnly, (original) async {
      // Never truncate the only acknowledged target. An existing stage belongs
      // to interrupted recovery and is deliberately preserved, not reused.
      await _writeNew(stage, expected, 'file_sync', file.path);
      if (await _hash(stage) != sha256.convert(expected).toString()) {
        throw StateError('write_bytes_hash_mismatch');
      }
      await files.matches(name, original);
      await rename(stageFile, file);
      await fault('published', file.path);
    });
  }

  Future<void> _writeNew(
    String name,
    List<int> bytes,
    String point,
    String target,
  ) => _opened(name, DarwinFileIo.createExclusive, (h) async {
    await files.write(h, Uint8List.fromList(bytes));
    await fault(point, target);
    await files.sync(h);
    await files.matches(name, h);
  });

  @override
  Future<void> writeJournal(File file, Map<String, Object?> value) async {
    await _path(file.path);
    final temporary = File('${file.path}.tmp');
    final name = await _path(temporary.path);
    await _writeNew(
      name,
      utf8.encode(jsonEncode(value)),
      'journal_sync',
      file.path,
    );
    await rename(temporary, file);
    await fault('journal_committed', file.path);
  }

  @override
  Future<void> removeSidecars(String path) async {
    for (final suffix in ['-wal', '-shm', '-journal']) {
      await remove(File(path + suffix));
    }
  }

  @override
  Future<void> atomicPublish(File prepared, File target) async {
    await removeSidecars(target.path);
    await copy(prepared, target);
  }
}
