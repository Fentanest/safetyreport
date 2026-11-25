import 'dart:io';
import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show appFlavor;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'private_files.dart';

/// C1 foundation. Only new account-change preparations use this permanent File
/// path. Existing public phase v1 strings remain readable and are never moved.
class AccountRecoveryFiles {
  static const ownerMarker = '.account-change-recovery.json';
  static Future<Directory> location() async => Directory(
    p.join(
      (await getApplicationSupportDirectory()).path,
      'account-change-recovery${appFlavor == 'staging' ? '-staging' : ''}',
    ),
  );

  static Future<Directory> root({Directory? rootOverride}) async =>
      PrivateFiles.ensureDirectory(rootOverride ?? await location());

  static String _uuid() {
    final random = Random.secure();
    final bytes = List.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  /// Reserves a permanent directory, never an empty final DB. Caller supplies
  /// a consistent independent SQLite snapshot in C2 under its short exclusion.
  static Future<File> reserve({Directory? rootOverride}) async {
    final directory = await root(rootOverride: rootOverride);
    for (var attempt = 0; attempt < 8; attempt++) {
      final path = p.join(directory.path, _uuid());
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        continue;
      }
      await PrivateFiles.ensureDirectory(Directory(path));
      return File(p.join(path, 'backup.db'));
    }
    throw StateError('account_recovery_name_collision');
  }

  static Future<bool> ownsPath(File file, {Directory? rootOverride}) async {
    final trusted = await root(rootOverride: rootOverride);
    final absolute = p.normalize(file.absolute.path);
    return p.basename(absolute) == 'backup.db' &&
        p.dirname(p.dirname(absolute)) == p.normalize(trusted.absolute.path) &&
        RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(p.basename(p.dirname(absolute)));
  }

  /// User-authorized narrow GC exception: call only inside a NEW account-change
  /// preparation's existing admission/file exclusion, with no pending phase.
  /// A live preparation in another engine blocks this attempt instead of being
  /// deleted while its public copy is in progress.
  static Future<AccountRecoveryAttempt> beginAttempt({
    Directory? rootOverride,
  }) async {
    final directory = await root(rootOverride: rootOverride);
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is! Directory ||
          !await ownsPath(
            File(p.join(entry.path, 'backup.db')),
            rootOverride: rootOverride,
          )) {
        continue;
      }
      if (!await _marked(entry, rootOverride: rootOverride)) continue;
      if (!await PrivateFiles.removeIfInactive(entry, recursive: true)) {
        throw StateError('account_backup_in_use');
      }
    }
    final file = await reserve(rootOverride: rootOverride);
    await PrivateFiles.writeText(
      File(p.join(file.parent.path, ownerMarker)),
      jsonEncode({
        'format_version': 1,
        'purpose': 'account-change-recovery',
        'directory': p.basename(file.parent.path),
      }),
    );
    final activity = await PrivateFiles.holdActivity(file.parent);
    return AccountRecoveryAttempt._(file, activity);
  }

  /// Completion is already durable in phase v1. Never remove a legacy public
  /// path, an unknown directory or a pending phase's only recovery copy.
  static Future<void> removeCompleted(
    File file, {
    Directory? rootOverride,
  }) async {
    if (!await ownsPath(file, rootOverride: rootOverride)) return;
    if (!await _marked(file.parent, rootOverride: rootOverride)) return;
    final trusted = await root(rootOverride: rootOverride);
    if (await FileSystemEntity.type(file.parent.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return;
    }
    if (await file.parent.resolveSymbolicLinks() !=
        p.join(
          await trusted.resolveSymbolicLinks(),
          p.basename(file.parent.path),
        )) {
      throw StateError('account_recovery_path');
    }
    await PrivateFiles.remove(file.parent, recursive: true);
  }

  static Future<bool> _marked(
    Directory directory, {
    Directory? rootOverride,
  }) async {
    try {
      if (!await ownsPath(
        File(p.join(directory.path, 'backup.db')),
        rootOverride: rootOverride,
      )) {
        return false;
      }
      final trusted = await root(rootOverride: rootOverride);
      if (await directory.resolveSymbolicLinks() !=
          p.join(
            await trusted.resolveSymbolicLinks(),
            p.basename(directory.path),
          )) {
        return false;
      }
      final marker = File(p.join(directory.path, ownerMarker));
      if (await FileSystemEntity.type(marker.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await marker.length() > 4096) {
        return false;
      }
      final data = jsonDecode(await marker.readAsString());
      return data is Map &&
          data.length == 3 &&
          data['format_version'] == 1 &&
          data['purpose'] == 'account-change-recovery' &&
          data['directory'] == p.basename(directory.path);
    } catch (_) {
      return false;
    }
  }

  static Future<String> phasePath(File file, {Directory? rootOverride}) async {
    final trusted = await root(rootOverride: rootOverride);
    final absolute = file.absolute.path;
    if (p.basename(absolute) != 'backup.db' ||
        p.dirname(p.dirname(absolute)) != trusted.absolute.path ||
        !RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(p.basename(p.dirname(absolute))) ||
        await FileSystemEntity.type(absolute, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.resolveSymbolicLinks() !=
            p.join(
              await trusted.resolveSymbolicLinks(),
              p.basename(file.parent.path),
              'backup.db',
            ) ||
        await file.length() == 0) {
      throw StateError('account_recovery_path');
    }
    return absolute; // A plain absolute File string, never a content URI/cache.
  }

  static Future<String> _hash(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();

  /// Public input stays cache-only. Cache disposal never deletes permanent
  /// recovery data, even after public failure/cancel. This runs outside locks.
  static Future<RecoveryPublicationCopy> publicationCopy(
    File recovery, {
    Directory? rootOverride,
  }) async {
    await phasePath(recovery, rootOverride: rootOverride);
    final temporary = await PrivateFiles.createTemp(
      await getTemporaryDirectory(),
      'account-backup-',
    );
    try {
      final file = await PrivateFiles.copy(
        recovery,
        File(p.join(temporary.path, 'backup.db')),
      );
      if (await file.length() != await recovery.length() ||
          await _hash(file) != await _hash(recovery)) {
        throw StateError('account_recovery_copy_mismatch');
      }
      return RecoveryPublicationCopy._(file, temporary);
    } catch (_) {
      await PrivateFiles.remove(temporary, recursive: true);
      rethrow;
    }
  }
}

class AccountRecoveryAttempt {
  AccountRecoveryAttempt._(this.file, this._activity);
  final File file;
  final PrivateFileActivity _activity;
  Future<void> close() => _activity.close();
}

class RecoveryPublicationCopy {
  RecoveryPublicationCopy._(this.file, this.directory);
  final File file;
  final Directory directory;
  Future<void> close() => PrivateFiles.remove(directory, recursive: true);
}

/// Value-only preparation ticket; not an auth capability/receipt/new generation.
/// Fresh guard/lease IDs are intentionally not compared. C2 must hold actual
/// write exclusion from this revalidation through reset, beyond connection life.
class AccountChangePreparation {
  AccountChangePreparation(
    Map<String, String> scope,
    this.logicalFingerprint,
    this.recoveryPath,
  ) : scope = Map.unmodifiable(scope) {
    if (!scope.keys.toSet().containsAll(requiredScope) ||
        scope.length != requiredScope.length ||
        scope.values.any((v) => v.isEmpty) ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(logicalFingerprint) ||
        !p.isAbsolute(recoveryPath)) {
      throw ArgumentError('account_preparation_scope');
    }
  }
  static const requiredScope = {
    'owner',
    'identity',
    'fingerprint',
    'connected_at',
    'target',
    'dataset',
    'work_generation',
    'auth_revision',
    'config_revision',
    'db_path',
    'db_identity',
  };
  final Map<String, String> scope;
  final String logicalFingerprint, recoveryPath;
  bool matches(Map<String, String> current, String currentFingerprint) =>
      current.length == scope.length &&
      scope.entries.every((e) => current[e.key] == e.value) &&
      logicalFingerprint == currentFingerprint;
}
