import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'app_prefs_keys.dart';
import 'file_storage.dart';
import 'local_db_service.dart';

/// Lifetime of downloaded import inputs, not SQLite replacement/recovery IO.
class PreparedDbImports {
  @visibleForTesting
  static Future<bool> Function()? recoveryBlockedForTest;
  static const completedRetention = Duration(days: 7);

  static Future<bool> _recoveryBlocked() async {
    if (recoveryBlockedForTest != null) return recoveryBlockedForTest!();
    final directory = File(await LocalDbService.getDbPath()).parent;
    if (!await directory.exists()) return false;
    // An unresolved/unknown exchange may still need evidence. Do not interpret
    // or modify its C-stage journal, backup or SQLite files here.
    await for (final entry in directory.list(followLinks: false)) {
      if (entry.path.endsWith('.exchange.json') ||
          entry.path.endsWith('.exchange.json.tmp') ||
          p.basename(entry.path).contains('.pending.')) {
        return true;
      }
    }
    return false;
  }

  static bool isPreparationPath(String path) =>
      RegExp(
        r'^prepared-imports(?:-staging)?$',
      ).hasMatch(p.basename(p.dirname(path))) &&
      RegExp(r'^(?:server_db|picked_db)_\d+\.db$').hasMatch(p.basename(path));

  static Future<File?> _owned(String path) async {
    if (!isPreparationPath(path)) return null;
    final root = await PrivateFiles.preparedImportsDirectory();
    final file = File(path).absolute;
    if (!RegExp(
          r'^(?:server_db|picked_db)_\d+\.db$',
        ).hasMatch(p.basename(path)) ||
        p.normalize(file.parent.path) != p.normalize(root.absolute.path) ||
        await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.resolveSymbolicLinks() !=
            p.join(await root.resolveSymbolicLinks(), p.basename(path))) {
      return null;
    }
    return file;
  }

  static Future<bool> _referenced(String path) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final raw = prefs.getString(AppPrefsKeys.pendingDbImport);
    // Keep the pending encoding unchanged; all supported forms carry one path.
    return raw != null && raw.substring(raw.indexOf(':') + 1) == path;
  }

  static Future<String> _hash(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();

  /// Terminal success/discard, or an input never handed off. Pending retries,
  /// user-picked originals and unresolved recovery evidence remain untouched.
  static Future<void> release(String path) async {
    try {
      final file = await _owned(path);
      if (file == null || await _referenced(path)) return;
      final marker = File('$path.completed.json');
      await PrivateFiles.writeText(
        marker,
        jsonEncode({
          'completed_at': DateTime.now().toUtc().toIso8601String(),
          'size': await file.length(),
          'sha256': await _hash(file),
        }),
      );
      await _removeCompleted(file, marker);
    } catch (_) {
      // A cleanup failure must not retry an already successful DB import.
      debugPrint('FILE_STORAGE prepared_import_cleanup_deferred');
    }
  }

  static Future<void> _removeCompleted(File file, File marker) async {
    if (await _referenced(file.path) || await _recoveryBlocked()) return;
    final record = jsonDecode(await marker.readAsString()) as Map;
    if (record['size'] != await file.length() ||
        record['sha256'] != await _hash(file)) {
      return;
    }
    if (await PrivateFiles.removeIfInactive(file)) {
      for (final suffix in ['-wal', '-shm', '-journal']) {
        final side = File(file.path + suffix);
        if (await side.exists()) await PrivateFiles.remove(side);
      }
      await PrivateFiles.remove(marker);
    }
  }

  /// Retry only verified terminal inputs after seven days. An unmarked orphan
  /// after process death has unknown status and is deliberately not age-GCed.
  static Future<void> sweepCompleted({DateTime? now}) async {
    try {
      final root = await PrivateFiles.preparedImportsDirectory();
      await for (final entry in root.list(followLinks: false)) {
        if (entry is! File ||
            !entry.path.endsWith('.db.completed.json') ||
            await FileSystemEntity.type(entry.path, followLinks: false) !=
                FileSystemEntityType.file) {
          continue;
        }
        try {
          final record = jsonDecode(await entry.readAsString()) as Map;
          final completed = DateTime.parse(record['completed_at'] as String);
          if ((now ?? DateTime.now()).difference(completed) <
              completedRetention) {
            continue;
          }
          final file = await _owned(
            entry.path.replaceFirst(RegExp(r'\.completed\.json$'), ''),
          );
          if (file != null) await _removeCompleted(file, entry);
        } catch (_) {
          /* Unknown or damaged completion evidence is preserved. */
        }
      }
    } catch (_) {
      debugPrint('FILE_STORAGE prepared_import_sweep_deferred');
    }
  }

  static Future<T> applying<T>(String path, Future<T> Function() apply) async {
    try {
      File? owned;
      try {
        owned = await _owned(path);
      } catch (_) {
        /* Not a managed input. */
      }
      return owned == null
          ? await apply()
          : await PrivateFiles.withActivity(owned, apply);
    } finally {
      await release(path);
    }
  }
}
