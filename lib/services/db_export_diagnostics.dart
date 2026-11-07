import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:sqflite/sqflite.dart';

enum DbExportStep { temporaryFile, personalBackup, sharingRecords, publish }

/// Fixed codes only: exceptions can include credentials, SQL and private paths.
class DbExportDiagnostics {
  static Future<T> run<T>(DbExportStep step, Future<T> Function() body) async {
    try {
      return await body();
    } catch (error) {
      try {
        debugPrint(
          'SR_DB_EXPORT failed step=${step.name} code=${_code(error)}',
        );
      } catch (_) {
        // Diagnostic failures cannot replace the original storage failure.
      }
      rethrow;
    }
  }

  static String _code(Object error) => switch (error) {
    FileSystemException() => switch (error.osError?.errorCode) {
      2 => 'file_not_found',
      13 => 'permission_denied',
      28 => 'storage_full',
      _ => 'file_io',
    },
    DatabaseException() => 'sqlite',
    FormatException() => 'invalid_snapshot',
    PlatformException() => 'platform',
    MissingPluginException() => 'missing_plugin',
    StateError() => 'state',
    _ => 'other',
  };
}
