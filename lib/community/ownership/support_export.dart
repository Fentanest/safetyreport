import '../../services/ios_file_transfer.dart';

import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:flutter/widgets.dart';

import '../../services/file_storage.dart';
import 'support_summary.dart';

/// App-cache artifacts only. User-saved copies belong to the user and are not
/// claimed to have been deleted. No automatic upload or issue submission.
class OwnershipSupportExport {
  OwnershipSupportExport({Future<Directory> Function()? cache})
    : cache = cache ?? getTemporaryDirectory;
  final Future<Directory> Function() cache;
  static final _active = <String>{};
  Future<Directory> _root() async {
    final root = Directory('${(await cache()).path}/ownership-support');
    await PrivateFiles.ensureDirectory(root);
    return root;
  }

  Future<void> cleanup({DateTime? now}) async {
    final root = await _root();
    final cutoff = (now ?? DateTime.now()).subtract(const Duration(hours: 24));
    await for (final entry in root.list(followLinks: false)) {
      if (entry is! Directory || _active.contains(entry.path)) continue;
      if ((await entry.stat()).modified.isBefore(cutoff)) {
        await PrivateFiles.remove(entry, recursive: true);
      }
    }
  }

  Future<T> withFile<T>(
    OwnershipSupportSummary summary,
    Future<T> Function(File) action,
  ) async {
    await cleanup();
    final dir = await PrivateFiles.createTemp(await _root(), 'export-');
    _active.add(dir.path);
    final expiry = Timer(const Duration(hours: 24), () async {
      try {
        if (await dir.exists()) await PrivateFiles.remove(dir, recursive: true);
      } catch (_) {}
    });
    try {
      final file = File(
        '${dir.path}/ownership-support-${summary.inquiryId}.json',
      );
      final bytes = utf8.encode(summary.compactJson);
      if (bytes.length > ownershipSummaryMaxBytes) {
        throw const FormatException('ownership_summary_too_large');
      }
      await PrivateFiles.writeBytes(file, bytes);
      return await action(file);
    } finally {
      expiry.cancel();
      _active.remove(dir.path);
      if (await dir.exists()) await PrivateFiles.remove(dir, recursive: true);
    }
  }

  Future<void> share(OwnershipSupportSummary summary) =>
      withFile(summary, (file) async {
        await SharePlus.instance.share(
          ShareParams(
            sharePositionOrigin: IosFileTransfer.anchor(),
            files: [XFile(file.path, mimeType: 'application/json')],
            subject: '공유 보류 문의 요약',
          ),
        );
      });
  Future<bool> save(OwnershipSupportSummary summary, {BuildContext? context}) =>
      withFile(
        summary,
        (file) async =>
            await PublicFileStorage.publish(file, context: context) != null,
      );
}
