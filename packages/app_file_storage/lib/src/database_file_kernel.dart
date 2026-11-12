import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'posix_io.dart';
import 'database_file_operations.dart';

/// One production byte-IO implementation; also executable in an independent
/// Dart VM for actual process-death tests. Path/lease policy is injected by the
/// Android-aware facade, not replaced in app runtime.
class DatabaseFileKernel implements DatabaseFileOperations {
  DatabaseFileKernel({
    required this.path,
    required this.fault,
    required this.recursiveRemove,
  });
  final Future<File> Function(String path, {bool read}) path;
  final FutureOr<void> Function(String point, String path) fault;
  final Future<void> Function(Directory) recursiveRemove;
  @override
  Future<void> sync(File file) async {
    final checked = await path(file.path, read: true);
    if (!await checked.exists()) throw StateError('database_missing');
    final fd = await checked.open(mode: FileMode.read);
    try {
      await fault('file_sync', file.path);
      await fd.flush();
    } finally {
      await fd.close();
    }
    PosixIo.syncDirectory(checked.parent.path);
  }

  @override
  Future<void> ensureDirectory(Directory directory) async {
    final checked = await path(directory.path);
    await Directory(checked.path).create(recursive: true);
    PosixIo.syncDirectory(checked.parent.path);
  }

  @override
  Future<void> remove(FileSystemEntity entity, {bool recursive = false}) async {
    final checked = await path(entity.path);
    if (await FileSystemEntity.type(checked.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return;
    }
    await fault('remove', checked.path);
    if (recursive) {
      await recursiveRemove(Directory(checked.path));
    } else {
      await checked.delete();
    }
    PosixIo.syncDirectory(checked.parent.path);
  }

  @override
  Future<void> removeFamily(String path) async {
    for (final suffix in ['', '-wal', '-shm', '-journal']) {
      await remove(File(path + suffix));
    }
  }

  @override
  Future<void> rename(File source, File target) async {
    final from = await path(source.path);
    final to = await path(target.path);
    await fault('rename', target.path);
    PosixIo.rename(from.path, to.path);
    PosixIo.syncDirectory(to.parent.path);
  }

  @override
  Future<String> hash(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();
  @override
  Future<void> copy(
    File source,
    File target, {
    bool replace = true,
    String? stagingPath,
  }) async {
    final input = await path(source.path, read: true);
    final output = await path(target.path);
    if (p.equals(input.path, output.path)) {
      throw ArgumentError('same_database_path');
    }
    await output.parent.create(recursive: true);
    final temporary = await path(
      stagingPath ?? '${output.path}.file-storage-part',
    );
    if (!replace && await output.exists()) throw StateError('파일 이름이 이미 있어요.');
    try {
      final fd = await temporary.open(mode: FileMode.write);
      try {
        await for (final chunk in input.openRead()) {
          await fd.writeFrom(chunk);
          await fault('copy_chunk', target.path);
        }
        await fault('file_sync', target.path);
        await fd.flush();
      } finally {
        await fd.close();
      }
      if (await temporary.length() != await input.length() ||
          await hash(temporary) != await hash(input)) {
        throw StateError('사본 내용이 달라 저장하지 않았어요.');
      }
      if (!replace && await output.exists()) throw StateError('파일 이름이 이미 있어요.');
      await rename(temporary, output);
      await fault('published', target.path);
    } finally {
      if (await temporary.exists()) await remove(temporary);
    }
  }

  /// Existing exchange v1 keeps its exact .tmp/final names and caller JSON bytes.
  @override
  Future<void> writeBytes(File file, List<int> bytes) async {
    final target = await path(file.path);
    final fd = await target.open(mode: FileMode.write);
    try {
      await fd.writeFrom(bytes);
      await fault('file_sync', file.path);
      await fd.flush();
    } finally {
      await fd.close();
    }
    PosixIo.syncDirectory(target.parent.path);
  }

  @override
  Future<void> writeJournal(File file, Map<String, Object?> value) async {
    final target = await path(file.path);
    final temporary = await path('${file.path}.tmp');
    final bytes = utf8.encode(jsonEncode(value));
    try {
      final fd = await temporary.open(mode: FileMode.write);
      try {
        await fd.writeFrom(bytes);
        await fault('journal_sync', file.path);
        await fd.flush();
      } finally {
        await fd.close();
      }
      await rename(temporary, target);
      await fault('journal_committed', file.path);
    } finally {
      if (await temporary.exists()) await remove(temporary);
    }
  }

  /// Strict sidecar cleanup only for an already closed, exclusively owned target.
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
