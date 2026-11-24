import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'darwin_storage_platform.dart';
import 'database_storage.dart' show DatabaseStorage;
import 'storage_platform.dart';

/// Private file writes. Public destinations must use [PublicFileStorage].
/// Android uses one native implementation shared by every Flutter engine.
class PrivateFiles {
  static DarwinPrivateFiles get _darwin =>
      (storagePlatform() as DarwinStoragePlatform).privateFiles;
  static const _channel = MethodChannel('com.fentanest.app_file_storage/files');
  static final _activities = <Object, String>{};
  static final _activeStaging = <String>{};
  static final _writes = <String, Future<void>>{};

  static void _check(String path) {
    if (p.split(p.normalize(p.absolute(path))).contains('..') ||
        path.startsWith('/storage/') ||
        path.startsWith('/sdcard/')) {
      throw ArgumentError('휴대폰 공용 폴더는 공용 저장 기능을 사용해 주세요.');
    }
  }

  /// Exclusive lock on [file] for the OWNER creation guard (file-write boundary; the lock file is touched only
  /// by this module). One holder per path in the whole process (a POSIX lock alone lets a second acquire in the
  /// same process succeed), non-blocking across processes ([PrivateFileHoldBusy] when held elsewhere), and
  /// [PrivateFileHold.verify] compares the file identity before every guarded transition
  /// ([PrivateFileHoldChanged] when the path no longer names the locked file). Android: native process-wide
  /// registry, dev/ino of the held fd. Elsewhere: in-process registry and type/mode/mtime/ctime (a re-created
  /// file cannot restore its ctime). The branch follows the injectable storage platform, never a direct
  /// platform check.
  static Future<PrivateFileHold> holdExclusiveLock(File file) async {
    final path = file.absolute.path;
    _check(path);
    if (DatabaseStorage.platform.coordinated) {
      final id = await _holdCall('holdExclusiveLock', {'path': path});
      if (id is! String || id.isEmpty) throw StateError('hold_unconfirmed');
      return _NativeHold(id);
    }
    return _LocalHold.acquire(File(path));
  }

  static Future<Object?> _holdCall(String method, Map<String, Object?> args) async {
    try {
      return await DatabaseStorage.channel.invokeMethod<Object?>(method, args);
    } on PlatformException catch (e) {
      if (e.code == 'HOLD_BUSY') throw const PrivateFileHoldBusy();
      if (e.code == 'HOLD_CHANGED') throw const PrivateFileHoldChanged();
      rethrow;
    }
  }

  static Future<Directory> ensureDirectory(Directory directory) async {
    _check(directory.absolute.path);
    if (Platform.isIOS) return _darwin.ensureDirectory(directory);
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('ensurePrivateDirectory', {
        'path': directory.absolute.path,
      });
      return directory;
    }
    return directory.create(recursive: true);
  }

  static Future<Directory> createTemp(Directory parent, String prefix) async {
    await ensureDirectory(parent);
    if (prefix.contains('/') || prefix.contains('\\')) {
      throw ArgumentError.value(prefix);
    }
    if (Platform.isAndroid) {
      return Directory(
        (await _channel.invokeMethod<String>('createPrivateTemp', {
          'path': parent.absolute.path,
          'prefix': prefix,
        }))!,
      );
    }
    if (Platform.isIOS) {
      return (storagePlatform() as DarwinStoragePlatform).createTemporary(
        parent,
        prefix,
        database: false,
      );
    }
    final result = await parent.createTemp(prefix);
    _activeStaging.add(p.normalize(result.absolute.path));
    return result;
  }

  static Future<void> remove(
    FileSystemEntity entity, {
    bool recursive = false,
  }) async {
    _check(entity.absolute.path);
    if (Platform.isIOS) return _darwin.remove(entity, recursive: recursive);
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('removePrivate', {
        'path': entity.absolute.path,
        'recursive': recursive,
      });
      return;
    }
    try {
      if (await FileSystemEntity.type(entity.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        await entity.delete(recursive: recursive);
      }
    } finally {
      final path = p.normalize(entity.absolute.path);
      _activeStaging.removeWhere(
        (entry) => entry == path || p.isWithin(path, entry),
      );
    }
  }

  /// GC may skip a live staging directory (including a staged child).
  static Future<bool> removeIfInactive(
    FileSystemEntity entity, {
    bool recursive = false,
  }) async {
    _check(entity.absolute.path);
    if (Platform.isIOS) {
      return _darwin.removeIfInactive(entity, recursive: recursive);
    }
    if (Platform.isAndroid) {
      return await _channel.invokeMethod<bool>('removePrivateIfInactive', {
            'path': entity.absolute.path,
            'recursive': recursive,
          }) ??
          false;
    }
    final path = p.normalize(entity.absolute.path);
    if ([..._activeStaging, ..._activities.values].any(
      (entry) =>
          entry == path || p.isWithin(path, entry) || p.isWithin(entry, path),
    )) {
      return false;
    }
    await remove(entity, recursive: recursive);
    return true;
  }

  /// A GC exclusion, not a file-writer lock. Native ownership is shared by
  /// engines and released when its owning engine detaches.
  static Future<T> withActivity<T>(
    FileSystemEntity entity,
    Future<T> Function() action,
  ) async {
    final activity = await holdActivity(entity);
    try {
      return await action();
    } finally {
      await activity.close();
    }
  }

  /// An explicit lifetime for flows which cross several short business locks.
  /// It protects GC only; it grants no file-write or account authority.
  static Future<PrivateFileActivity> holdActivity(
    FileSystemEntity entity,
  ) async {
    _check(entity.absolute.path);
    if (Platform.isIOS) {
      return PrivateFileActivity._(
        await _darwin.holdActivity(entity.absolute.path),
      );
    }
    if (Platform.isAndroid) {
      final token = await _channel.invokeMethod<String>(
        'beginPrivateActivity',
        {'path': entity.absolute.path},
      );
      return PrivateFileActivity._(() async {
        await _channel.invokeMethod<void>('endPrivateActivity', {
          'token': token,
        });
      });
    }
    final token = Object();
    _activities[token] = p.normalize(entity.absolute.path);
    return PrivateFileActivity._(() async {
      _activities.remove(token);
    });
  }

  /// Durable preparation for a pending import; it must survive process death
  /// and is deliberately outside the cache GC policy.
  static Future<Directory> preparedImportsDirectory() async => ensureDirectory(
    Directory(
      '${(await getApplicationSupportDirectory()).path}/prepared-imports${appFlavor == 'staging' ? '-staging' : ''}',
    ),
  );

  static Future<File> move(File source, File target) async {
    _check(source.absolute.path);
    _check(target.absolute.path);
    if (Platform.isIOS) return _darwin.move(source, target);
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('movePrivate', {
        'source': source.absolute.path,
        'path': target.absolute.path,
      });
      return target;
    }
    return _locked(target, () async {
      await _checkLinks(source);
      await _checkLinks(target);
      if (p.normalize(source.absolute.path) ==
          p.normalize(target.absolute.path)) {
        throw ArgumentError('같은 파일로 옮길 수 없어요.');
      }
      final input = await source.open(mode: FileMode.append);
      try {
        await input.flush();
      } finally {
        await input.close();
      }
      return source.rename(target.path);
    });
  }

  /// A unique, module-owned file. The callback only gets a completed readable
  /// file; sinks, buffering and cleanup remain inside this module.
  static Future<T> withStagingFile<T>(
    Directory parent,
    Future<T> Function(PrivateStagingFile) action,
  ) async {
    final bookkeeping = await ensureDirectory(
      Directory('${parent.path}/.app-file-storage'),
    );
    final directory = await createTemp(bookkeeping, 'transfer-');
    Object? failure;
    try {
      return await action(
        PrivateStagingFile._(File('${directory.path}/content.part')),
      );
    } catch (error) {
      failure = error;
      rethrow;
    } finally {
      try {
        await remove(directory, recursive: true);
      } catch (_) {
        if (failure == null) rethrow;
        debugPrint('FILE_STORAGE staging_cleanup_failed');
      }
    }
  }

  static Future<int> writeStream(
    File target,
    Stream<List<int>> stream, {
    void Function(List<int>)? onChunk,
    void Function()? check,
    Future<void> Function(File, int)? validate,
  }) => withActivity(
    target,
    () => withStagingFile(target.parent, (stage) async {
      final count = await stage.writeStream(
        stream,
        onChunk: onChunk,
        check: check,
      );
      if (validate != null) await validate(stage.file, count);
      check?.call();
      await move(stage.file, target);
      return count;
    }),
  );

  /// Android secure storage schedules its disk writes asynchronously. Wait
  /// for the encrypted data and its key/config to persist before the owner CAS.
  static Future<void> commitOwnerCredentials(
    String? namespace, {
    bool includeOwnerPreferences = false,
  }) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<void>('commitOwnerCredentials', {
      'namespace': namespace,
      'includeOwnerPreferences': includeOwnerPreferences,
    });
  }

  static Future<File> writeText(
    File target,
    String text, {
    bool recoverRawTmp = false,
  }) => writeBytes(target, utf8.encode(text), recoverRawTmp: recoverRawTmp);

  static Future<File> writeBytes(
    File target,
    List<int> bytes, {
    bool recoverRawTmp = false,
  }) async {
    _check(target.absolute.path);
    if (Platform.isIOS) {
      return _darwin.writeBytes(target, bytes, recoverRawTmp: recoverRawTmp);
    }
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('writePrivate', {
        'path': target.absolute.path,
        'bytes': Uint8List.fromList(bytes),
        'recoverRawTmp': recoverRawTmp,
      });
      return target;
    }
    return _locked(target, () async {
      await ensureDirectory(target.parent);
      await _checkLinks(target);
      if (recoverRawTmp) await _recoverRawTmp(target);
      // Separate from the legacy .json.tmp so its only recovery copy is never
      // truncated by a new write. The lock also protects restart cleanup.
      final pending = File('${target.path}.file-storage-part');
      try {
        await pending.writeAsBytes(bytes, flush: true);
        await pending.rename(target.path);
      } finally {
        if (await pending.exists()) await pending.delete();
      }
      return target;
    });
  }

  static Future<File> copy(File source, File target) async {
    _check(target.absolute.path);
    if (Platform.isIOS) return _darwin.copy(source, target);
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('copyPrivate', {
        'source': source.absolute.path,
        'path': target.absolute.path,
      });
      return target;
    }
    return _locked(target, () async {
      await ensureDirectory(target.parent);
      await _checkLinks(target);
      final pending = File('${target.path}.file-storage-part');
      try {
        await source.copy(pending.path);
        if (await pending.length() != await source.length()) {
          throw const FileSystemException('파일 복사가 중간에 끊겼어요.');
        }
        await pending.rename(target.path);
      } finally {
        if (await pending.exists()) await pending.delete();
      }
      return target;
    });
  }

  static Future<void> _recoverRawTmp(File target) async {
    final legacy = File('${target.path}.tmp');
    if (await FileSystemEntity.type(legacy.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return;
    }
    try {
      if (jsonDecode(await target.readAsString()) is! Map) return;
    } catch (_) {
      return; // No complete final object: preserve the possible recovery copy.
    }
    await legacy.delete();
  }

  static Future<void> _checkLinks(File target) async {
    var cursor = target.absolute.path;
    while (true) {
      if (await FileSystemEntity.type(cursor, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FileSystemException('바로가기 파일에는 저장하지 않아요.');
      }
      final parent = p.dirname(cursor);
      if (parent == cursor) break;
      cursor = parent;
    }
    final pending = '${target.path}.file-storage-part';
    if (await FileSystemEntity.type(pending, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const FileSystemException('바로가기 파일에는 저장하지 않아요.');
    }
  }

  static Future<T> _locked<T>(File target, Future<T> Function() action) async {
    final key = p.normalize(target.absolute.path);
    final previous = _writes[key];
    final done = Completer<void>();
    _writes[key] = done.future;
    if (previous != null) await previous;
    try {
      // VM/desktop tests and child-process crash probes use an advisory lock.
      // Android's native module provides the process/engine shared lock.
      await ensureDirectory(target.parent);
      await _checkLinks(target);
      final lockDir = await ensureDirectory(
        Directory('${target.parent.path}/.app-file-storage'),
      );
      final name = utf8
          .encode(p.basename(target.path))
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      final lockFile = File('${lockDir.path}/$name.lock');
      if (await FileSystemEntity.type(lockFile.path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FileSystemException('바로가기 파일에는 저장하지 않아요.');
      }
      final lock = await lockFile.open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.blockingExclusive);
        return await action();
      } finally {
        await lock.close();
      }
    } finally {
      done.complete();
      if (identical(_writes[key], done.future)) _writes.remove(key);
    }
  }
}

class PrivateFileActivity {
  PrivateFileActivity._(this._release);
  Future<void> Function()? _release;
  Future<void> close() async {
    final release = _release;
    if (release == null) return;
    await release();
    _release = null;
  }
}

class PrivateStagingFile {
  PrivateStagingFile._(this._file);
  final File _file;
  bool _complete = false;
  File get file {
    if (!_complete) throw StateError('파일을 아직 다 받지 못했어요.');
    return _file;
  }

  Future<int> writeStream(
    Stream<List<int>> stream, {
    void Function(List<int>)? onChunk,
    void Function()? check,
  }) async {
    if (_complete) throw StateError('완료한 파일에는 다시 쓰지 않아요.');
    check?.call();
    if (Platform.isIOS) {
      final count = await PrivateFiles._darwin.writeStream(
        _file,
        stream,
        onChunk: onChunk,
        check: check,
      );
      _complete = true;
      return count;
    }
    final output = _file.openWrite();
    unawaited(
      output.done.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    var count = 0, buffered = 0;
    try {
      await for (final chunk in stream) {
        check?.call();
        output.add(chunk);
        count += chunk.length;
        buffered += chunk.length;
        onChunk?.call(chunk);
        if (buffered >= 256 * 1024) {
          await output.flush();
          buffered = 0;
        }
      }
      await output.flush();
      check?.call();
    } finally {
      await output.close();
    }
    _complete = true;
    return count;
  }
}

/// Another holder (this process or another) has the exclusive lock now. The acquire never waits.
final class PrivateFileHoldBusy implements Exception {
  const PrivateFileHoldBusy();
  @override
  String toString() => 'PrivateFileHoldBusy';
}

/// The held path no longer names the locked file (deleted or replaced).
final class PrivateFileHoldChanged implements Exception {
  const PrivateFileHoldChanged();
  @override
  String toString() => 'PrivateFileHoldChanged';
}

/// An exclusive hold from [PrivateFiles.holdExclusiveLock].
abstract interface class PrivateFileHold {
  /// Throws [PrivateFileHoldChanged] when the path no longer names the locked file.
  Future<void> verify();
  Future<void> release();
}

final class _NativeHold implements PrivateFileHold {
  _NativeHold(this._id);
  final String _id;
  bool _open = true;
  @override
  Future<void> verify() async {
    if (!_open) throw StateError('hold_released');
    await PrivateFiles._holdCall('verifyExclusiveLock', {'id': _id});
  }

  @override
  Future<void> release() async {
    if (!_open) return;
    _open = false;
    await PrivateFiles._holdCall('releaseExclusiveLock', {'id': _id});
  }
}

final class _LocalHold implements PrivateFileHold {
  _LocalHold._(this._key, this._path, this._handle, this._snapshot);
  static final _held = <String>{};
  final String _key, _path;
  final RandomAccessFile _handle;
  final FileStat _snapshot;
  bool _open = true;

  static Future<PrivateFileHold> acquire(File file) async {
    final key = p.join(
      Directory(p.dirname(file.path)).resolveSymbolicLinksSync(),
      p.basename(file.path),
    );
    if (!_held.add(key)) throw const PrivateFileHoldBusy();
    RandomAccessFile? handle;
    try {
      handle = await File(key).open(mode: FileMode.append);
      try {
        await handle.lock(FileLock.exclusive);
      } on FileSystemException {
        throw const PrivateFileHoldBusy();
      }
      return _LocalHold._(key, key, handle, FileStat.statSync(key));
    } catch (_) {
      try {
        await handle?.close();
      } catch (_) {}
      _held.remove(key);
      rethrow;
    }
  }

  @override
  Future<void> verify() async {
    if (!_open) throw StateError('hold_released');
    final now = FileStat.statSync(_path);
    if (now.type != FileSystemEntityType.file ||
        now.type != _snapshot.type ||
        now.mode != _snapshot.mode ||
        now.modified != _snapshot.modified ||
        now.changed != _snapshot.changed) {
      throw const PrivateFileHoldChanged();
    }
  }

  @override
  Future<void> release() async {
    if (!_open) return;
    _open = false;
    try {
      await _handle.unlock();
    } finally {
      try {
        await _handle.close();
      } finally {
        _held.remove(_key);
      }
    }
  }
}
