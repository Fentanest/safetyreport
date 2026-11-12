import 'dart:io';

import 'package:share_plus/share_plus.dart';

import 'ios_file_transfer.dart';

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
    if (Platform.isIOS) {
      final paths = files.expand((file) => file.paths).toList();
      final result = await IosFileTransfer.share(paths);
      final done = result.status == ShareResultStatus.success;
      onProgress(done ? paths.length : 0, paths.length);
      return {
        'exported': done ? paths.length : 0,
        'failed': 0,
        'cancelled': !done,
      };
    }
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

  Future<void> cancel() async {
    if (Platform.isIOS) return; // System sheet owns its cancel button.
    await channel.invokeMethod<void>('cancel');
  }
}
