import 'package:flutter/services.dart';

import 'file_manager_service.dart';

/// Only SAF writes to user-chosen destinations. Source files are retained.
class FileExportService {
  static const channel = MethodChannel(
    'com.fentanest.mysafetyreport/file_export',
  );
  Future<Map<Object?, Object?>?> export(
    List<ManagedFile> files,
    void Function(int done, int total) onProgress,
  ) async {
    channel.setMethodCallHandler((call) async {
      if (call.method == 'progress') {
        final args = call.arguments as Map;
        onProgress(args['done'] as int, args['total'] as int);
      }
    });
    try {
      return await channel.invokeMethod<Map<Object?, Object?>>('export', {
        'paths': files.expand((file) => file.paths).toList(),
      });
    } finally {
      channel.setMethodCallHandler(null);
    }
  }

  Future<void> cancel() => channel.invokeMethod<void>('cancel');
}
