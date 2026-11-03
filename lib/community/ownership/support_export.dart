import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:file_picker/file_picker.dart';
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
    await root.create(recursive: true);
    return root;
  }

  Future<void> cleanup({DateTime? now}) async {
    final root = await _root();
    final cutoff = (now ?? DateTime.now()).subtract(const Duration(hours: 24));
    await for (final entry in root.list(followLinks: false)) {
      if (entry is! Directory || _active.contains(entry.path)) continue;
      if ((await entry.stat()).modified.isBefore(cutoff)) {
        await entry.delete(recursive: true);
      }
    }
  }

  Future<T> withFile<T>(
    OwnershipSupportSummary summary,
    Future<T> Function(File) action,
  ) async {
    await cleanup();
    final dir = await (await _root()).createTemp('export-');
    _active.add(dir.path);
    final expiry = Timer(const Duration(hours: 24), () async {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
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
      await file.writeAsBytes(bytes, flush: true);
      return await action(file);
    } finally {
      expiry.cancel();
      _active.remove(dir.path);
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  }

  Future<void> share(OwnershipSupportSummary summary) =>
      withFile(summary, (file) async {
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(file.path, mimeType: 'application/json')],
            subject: '공유 업로드 보류 문의 요약',
          ),
        );
      });
  Future<bool> save(OwnershipSupportSummary summary) =>
      withFile(summary, (file) async {
        final result = await FilePicker.saveFile(
          fileName: file.uri.pathSegments.last,
          bytes: Uint8List.fromList(await file.readAsBytes()),
          mimeType: 'application/json',
          type: FileType.custom,
          allowedExtensions: ['json'],
          dialogTitle: '마스킹 요약 저장',
        );
        return result != null;
      });
}
