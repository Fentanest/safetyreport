import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Private file writes. Public destinations must use [PublicFileStorage].
/// Android uses one native implementation shared by every Flutter engine.
class PrivateFiles {
  static const _channel = MethodChannel('com.fentanest.app_file_storage/files');
  static final _writes = <String, Future<void>>{};

  static void _check(String path) {
    if (p.split(p.normalize(p.absolute(path))).contains('..') ||
        path.startsWith('/storage/') ||
        path.startsWith('/sdcard/')) {
      throw ArgumentError('휴대폰 공용 폴더는 공용 저장 기능을 사용해 주세요.');
    }
  }

  static Future<Directory> ensureDirectory(Directory directory) async {
    _check(directory.absolute.path);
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
    return parent.createTemp(prefix);
  }

  static Future<void> remove(
    FileSystemEntity entity, {
    bool recursive = false,
  }) async {
    _check(entity.absolute.path);
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('removePrivate', {
        'path': entity.absolute.path,
        'recursive': recursive,
      });
    } else if (await FileSystemEntity.type(entity.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      await entity.delete(recursive: recursive);
    }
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
