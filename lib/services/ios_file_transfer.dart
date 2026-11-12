import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import 'file_storage.dart';

/// Platform boundary for document-provider grants and iPad popovers.
class IosFileTransfer {
  static const channel = MethodChannel(
    'com.fentanest.mysafetyreport/ios_documents',
  );

  static Future<List<PlatformFile>> pickDatabaseFiles() async {
    if (!Platform.isIOS) return FilePicker.pickFiles(type: FileType.any);
    final rows = await channel.invokeListMethod<Object?>('pick') ?? [];
    return rows.map((row) {
      final value = row as Map;
      return _DocumentCopy(
        value['name'] as String,
        value['path'] as String,
        value['size'] as int,
      );
    }).toList();
  }

  /// Only the picker-owned scratch family is removable here. Prepared imports
  /// keep their existing completion-marker/recovery policy, including orphans.
  static Future<void> releaseSelection(List<PlatformFile> files) async {
    if (!Platform.isIOS) return;
    for (final file in files) {
      final path = file.path;
      if (path == null) {
        continue;
      }
      final parent = File(path).parent.parent;
      if (!parent.uri.pathSegments
          .where((s) => s.isNotEmpty)
          .last
          .startsWith('ios-documents-')) {
        continue;
      }
      final selected = File(path);
      if (await selected.exists()) {
        await DatabaseStorage.withExchange(
          path,
          () => DatabaseFiles.remove(selected),
        );
      }
      final slot = selected.parent;
      if (await slot.exists() && await slot.list().isEmpty) {
        await PrivateFiles.remove(slot);
      }
      if (await parent.exists() && await parent.list().isEmpty) {
        await PrivateFiles.remove(parent);
      }
    }
  }

  static Rect? anchor([BuildContext? context]) {
    if (!Platform.isIOS) return null;
    final box = context?.findRenderObject();
    if (box is RenderBox && box.hasSize && !box.size.isEmpty) {
      return box.localToGlobal(Offset.zero) & box.size;
    }
    // Context-free exports still need a nonempty rect inside the source view.
    return const Rect.fromLTWH(1, 1, 1, 1);
  }

  static Future<ShareResult> share(
    List<String> paths, {
    BuildContext? context,
  }) => SharePlus.instance.share(
    ShareParams(
      files: paths.map(XFile.new).toList(),
      sharePositionOrigin: anchor(context),
    ),
  );
}

final class _DocumentCopy extends PlatformFile {
  _DocumentCopy(this.name, String path, this.size) : uri = File(path).uri;
  @override
  final String name;
  @override
  final Uri uri;
  final int size;
  @override
  XFile get xFile => XFile(path!);
  @override
  int lengthSync() => size;
  @override
  Future<int> length() async => size;
  @override
  Future<Uint8List> readAsBytes() => File(path!).readAsBytes();
  @override
  Stream<Uint8List> readAsByteStream() =>
      File(path!).openRead().map(Uint8List.fromList);
}
