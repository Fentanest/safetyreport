part of 'darwin_storage_platform.dart';

/// Private writes and GC use the same pinned workers and process coordinator
/// as DB IO. Async callbacks never leave a dart:io sink behind a close receipt.
final class DarwinPrivateFiles {
  DarwinPrivateFiles(this.platform);
  final DarwinStoragePlatform platform;

  Future<Directory> ensureDirectory(Directory directory) =>
      platform.admitted(() async {
        final (root, canonical) = await platform._resolve(
          directory.absolute.path,
        );
        final io = await platform._worker(root);
        if (p.equals(canonical, root.canonical)) {
          await io.syncRoot();
          return directory;
        }
        var current = '';
        for (final component in p.split(
          p.relative(canonical, from: root.canonical),
        )) {
          current = current.isEmpty ? component : '$current/$component';
          try {
            await io.mkdir(current);
          } on DarwinStorageException catch (error) {
            if (error.errno != 17) rethrow;
            final h = await io.open(current, DarwinFileIo.directory);
            await io.close(h);
          }
        }
        return Directory(canonical);
      });

  Future<void> _validate(String path, {bool read = false}) async {
    final (root, canonical) = await platform._resolve(path);
    if (!read) {
      await platform._coordinate(root, await platform._owner(), 'treeCheck', {
        'path': p.relative(canonical, from: root.canonical),
        'held': darwinTreePermits,
        'private': true,
      });
    }
    await platform._checkedPath(root, canonical, missing: !read);
  }

  Future<(DarwinDatabaseFileKernel, File)> _one(
    String path, {
    bool read = false,
  }) async {
    final (root, canonical) = await platform._resolve(path);
    await _validate(canonical, read: read);
    return (
      DarwinDatabaseFileKernel(
        root: root.canonical,
        files: await platform._worker(root),
        admit: (path, {required read}) async {
          // Directory creation belongs only to this already authorized target.
          if (!read && p.isWithin(path, canonical)) {
            await _validate(canonical);
          } else {
            await _validate(path, read: read);
          }
        },
        fault: (_, _) {},
      ),
      File(canonical),
    );
  }

  Future<T> _mutate<T>(String path, Future<T> Function() action) =>
      platform.admitted(
        () => platform._treeOperation(path, 4, (_, _, _, _) => action()),
      );

  Future<File> writeBytes(
    File target,
    List<int> bytes, {
    bool recoverRawTmp = false,
  }) => _mutate(target.absolute.path, () async {
    final (k, file) = await _one(target.absolute.path);
    await k.ensureDirectory(file.parent);
    if (recoverRawTmp) {
      // The legacy recovery copy is retired only after the final JSON object
      // is complete. All opens/unlinks still use the checked worker.
      bool complete = false;
      try {
        complete =
            jsonDecode(utf8.decode(await platform.readBytes(file.path))) is Map;
      } on FormatException {
        /* preserve legacy evidence */
      } on DarwinStorageException catch (error) {
        if (error.errno != 2) rethrow;
      }
      if (complete) {
        await k.remove(File('${file.path}.tmp'));
      }
    }
    await k.writeBytes(file, bytes);
    return target;
  });

  Future<File> copy(File source, File target) =>
      _mutate(target.absolute.path, () async {
        final (k, to) = await _one(target.absolute.path);
        final (input, from) = await _one(source.absolute.path, read: true);
        await k.copyFrom(input, from, to);
        return target;
      });

  Future<File> move(File source, File target) => _mutate(
    target.absolute.path,
    () => _mutate(source.absolute.path, () async {
      final (k, to) = await _one(target.absolute.path);
      final (input, from) = await _one(source.absolute.path);
      if (from.path == to.path) throw ArgumentError('same_private_file');
      if (k.root != input.root) {
        throw UnsupportedError('checked_cross_root_rename_required');
      }
      await k.ensureDirectory(to.parent);
      await input.sync(from);
      await k.rename(from, to);
      return target;
    }),
  );

  Future<int> writeStream(
    File target,
    Stream<List<int>> stream, {
    void Function(List<int>)? onChunk,
    void Function()? check,
  }) => _mutate(target.absolute.path, () async {
    final (k, file) = await _one(target.absolute.path);
    await k.ensureDirectory(file.parent);
    final io = k.files, relative = p.relative(file.path, from: k.root);
    final h = await io.open(relative, DarwinFileIo.createExclusive);
    var count = 0;
    try {
      await for (final chunk in stream) {
        check?.call();
        await io.write(h, Uint8List.fromList(chunk));
        count += chunk.length;
        onChunk?.call(chunk);
      }
      check?.call();
      await io.sync(h);
      await io.matches(relative, h);
    } finally {
      await io.close(h);
    }
    // Also sync the new directory entry after the writer is physically closed.
    await k.sync(file);
    return count;
  });

  Future<Future<void> Function()> holdActivity(String path) async {
    final (root, canonical) = await platform._resolve(path);
    final owner = await platform._owner();
    final token =
        await platform.admitted(
              () => platform._coordinate(root, owner, 'activityBegin', {
                'path': p.equals(canonical, root.canonical)
                    ? ''
                    : p.relative(canonical, from: root.canonical),
              }),
            )
            as int;
    return () => platform.admitted(() async {
      await platform._coordinate(root, owner, 'activityEnd', {
        'activity': token,
      });
    });
  }

  Future<void> _removeTree(String path, int mode, bool recursive) => platform
      ._treeOperation(path, mode, (root, canonical, owner, permit) async {
        await platform._coordinate(
          root,
          owner,
          recursive ? 'treeRemove' : 'treeRemoveEmpty',
          {
            'path': p.relative(canonical, from: root.canonical),
            'permit': permit,
          },
        );
      });

  Future<void> remove(FileSystemEntity entity, {bool recursive = false}) =>
      platform.admitted(() async {
        final path = entity.absolute.path;
        if (await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.directory) {
          await _mutate(path, () async {
            final (k, file) = await _one(path);
            await k.remove(file);
          });
          return;
        }
        try {
          await _removeTree(path, 2, recursive);
        } on DarwinStorageException catch (error) {
          if (error.errno != 1) {
            rethrow;
          } // unknown provenance: generic inventory only
          await _removeTree(path, 3, recursive);
        }
      });

  Future<bool> removeIfInactive(
    FileSystemEntity entity, {
    bool recursive = false,
  }) => platform.admitted(() async {
    try {
      await _removeTree(entity.absolute.path, 3, recursive);
      return true;
    } on PlatformException catch (error) {
      if (error.code != 'DATABASE_BUSY') rethrow;
      return false;
    } on DarwinStorageException catch (error) {
      if (error.errno != 1) rethrow; // DB inventory is never generic GC
      return false;
    }
  });
}
