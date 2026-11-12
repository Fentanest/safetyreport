import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';

import 'private_files.dart';
import 'database_files.dart';
import 'database_storage.dart';

/// Public-folder permission only. App-private raw JSON and SAF grants are separate.
class ExportStorageAccess {
  static final noticeEpoch = ValueNotifier<int>(0);
  static const channel = MethodChannel('com.fentanest.app_file_storage/files');
  static const pendingKey = appFlavor == 'staging'
      ? 'staging_export_storage_notice'
      : 'export_storage_notice';
  static const automaticSeenKey = '${pendingKey}_automatic_seen';
  static const automaticPendingKey = '${pendingKey}_automatic_pending';
  static const automaticMessage =
      '최신 CSV 파일을 바꾸지 못했어요. 문서 폴더의 sunwi 최신 CSV 파일을 지우면 다시 저장돼요.';
  static const deniedMessage = '파일 저장 권한이 없어 저장하지 않았어요. 권한을 허용한 뒤 다시 시도해 주세요.';
  static const pendingMessage = '파일을 저장하지 못했어요. 앱에서 저장 위치를 골라 다시 저장해 주세요.';

  @visibleForTesting
  static bool? androidForTest;
  static BuildContext? Function()? accountInteractionContext;
  static bool get isAndroid => androidForTest ?? Platform.isAndroid;
  static bool get foreground =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  static Future<int> sdk() async =>
      await channel.invokeMethod<int>('getAndroidSdkInt') ??
      (throw StateError('Android 버전을 확인하지 못했어요.'));

  static Future<void> deferNotice() async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(pendingKey, true)) {
      throw StateError('미저장 안내를 기록하지 못했어요.');
    }
    noticeEpoch.value++;
  }

  /// One persistent notice for this installation/flavor, not every sync.
  static Future<void> automaticUnavailableOnce() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(automaticSeenKey) == true) return;
    // setBool updates this isolate's cache synchronously before its Future,
    // so concurrent CSV failures observe seen=true before another awaits disk.
    if (!await prefs.setBool(automaticSeenKey, true)) return;
    if (!await prefs.setBool(automaticPendingKey, true)) {
      await prefs.remove(automaticSeenKey);
      return;
    }
    noticeEpoch.value++;
  }

  static const _iosSavedKey = '${pendingKey}_ios_saved';
  static Future<void> deferIosSavedNotice(String filename) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(_iosSavedKey, filename)) {
      throw StateError('파일 저장 안내를 기록하지 못했어요.');
    }
    noticeEpoch.value++;
  }

  static bool _showingNotice = false;
  static Future<void> showPendingNotice(BuildContext context) async {
    if (_showingNotice) return;
    _showingNotice = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final iosSaved = Platform.isIOS ? prefs.getString(_iosSavedKey) : null;
      final automatic = prefs.getBool(automaticPendingKey) == true;
      if ((iosSaved == null &&
              !automatic &&
              prefs.getBool(pendingKey) != true) ||
          !context.mounted ||
          !foreground) {
        return;
      }
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger == null) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            iosSaved != null
                ? '파일을 저장했어요. 앱 안의 파일 목록에서 확인해 주세요.\n$iosSaved'
                : automatic
                ? automaticMessage
                : pendingMessage,
          ),
        ),
      );
      await prefs.remove(
        iosSaved != null
            ? _iosSavedKey
            : automatic
            ? automaticPendingKey
            : pendingKey,
      );
    } finally {
      _showingNotice = false;
    }
  }

  static Future<void> _deferFailureNotice() async {
    try {
      await deferNotice();
    } catch (_) {
      debugPrint('FILE_STORAGE notice_persist_failed');
    }
  }

  /// No permission request on API 29+. Background callers never open a dialog.
  static Future<bool> ensure({
    BuildContext? context,
    String? explanation,
  }) async {
    if (!isAndroid || await sdk() >= 29) return true;
    if (await Permission.storage.isGranted) return true;
    if (context == null || !context.mounted || !foreground) {
      await deferNotice();
      return false;
    }
    final proceed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('파일 저장 권한'),
        content: Text(explanation ?? '문서 폴더에 파일을 저장하려면 저장 권한이 필요해요.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('계속'),
          ),
        ],
      ),
    );
    if (proceed != true || !context.mounted || !foreground) return false;
    if ((await Permission.storage.request()).isGranted) return true;
    if (context.mounted && foreground) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text(deniedMessage)));
    } else {
      await deferNotice();
    }
    return false;
  }
}

class SavedPublicFile {
  const SavedPublicFile({
    required this.uri,
    required this.filename,
    required this.location,
    required this.downloads,
  });
  final String uri, filename, location;
  final bool downloads;
  factory SavedPublicFile.fromMap(Map<Object?, Object?> map) => SavedPublicFile(
    uri: map['uri'] as String,
    filename: map['filename'] as String,
    location: map['location'] as String,
    downloads: map['downloads'] == true,
  );
  Map<String, Object> get arguments => {
    'uri': uri,
    'filename': filename,
    'location': location,
    'downloads': downloads,
  };
}

/// User-visible publication policy shared by DB, Excel, JSON and downloaded files.
class PublicFileStorage {
  static const folder = appFlavor == 'staging'
      ? 'mysafetyreport-staging'
      : 'mysafetyreport';
  static const displayRoot = 'Documents/$folder';

  /// iOS exports contain explicit copies only; live SQLite remains in Documents.
  static Future<Directory> iosExportsDirectory() async {
    final support = await getApplicationSupportDirectory();
    return PrivateFiles.ensureDirectory(
      Directory('${support.path}/exports/$folder'),
    );
  }

  /// Fixed Documents directory contract for existing file-manager callers.
  /// Publication still uses publish(), including permission and failure policy.
  static Directory ensureExportsDirectory() {
    final directory = Directory('/storage/emulated/0/$displayRoot');
    if (directory.existsSync()) return directory;
    try {
      directory.createSync(recursive: true);
      return directory;
    } catch (_) {
      unawaited(ExportStorageAccess._deferFailureNotice());
      rethrow;
    }
  }

  /// Only obsolete raw .json.tmp pairs are considered; incomplete final
  /// objects, symlinks and unreadable prior-installation files are preserved.
  static Future<void> cleanupLegacyRaw() async {
    if (!ExportStorageAccess.isAndroid) return;
    await ExportStorageAccess.channel.invokeMethod<void>('cleanupLegacyRaw', {
      'folder': folder,
    });
  }

  /// Byte-producing automatic exports use the same policy. Preparing private
  /// bytes is never reported as a completed public save.
  static Future<SavedPublicFile?> publishBytes(
    String name,
    List<int> bytes, {
    BuildContext? context,
    String subdirectory = '',
    bool replaceOwnedAutomatic = false,
  }) async {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains('/') ||
        name.contains('\\')) {
      throw ArgumentError('파일 이름을 확인해 주세요.');
    }
    Directory? staging;
    try {
      staging = await PrivateFiles.createTemp(
        await getTemporaryDirectory(),
        'csv-',
      );
      final source = await PrivateFiles.writeBytes(
        File('${staging.path}/$name'),
        bytes,
      );
      return await publish(
        source,
        context: context != null && context.mounted ? context : null,
        subdirectory: subdirectory,
        replaceOwnedAutomatic: replaceOwnedAutomatic,
      );
    } catch (_) {
      if (context == null ||
          !context.mounted ||
          !ExportStorageAccess.foreground) {
        await ExportStorageAccess._deferFailureNotice();
      }
      rethrow;
    } finally {
      if (staging != null) {
        try {
          await PrivateFiles.remove(staging, recursive: true);
        } catch (_) {
          debugPrint('FILE_STORAGE export_cache_cleanup_failed');
        }
      }
    }
  }

  static Future<SavedPublicFile?> publish(
    File source, {
    BuildContext? context,
    String subdirectory = '',
    bool databaseOnly = false,
    bool replaceOwnedAutomatic = false,
  }) async {
    if (databaseOnly && !source.path.endsWith('.db')) {
      throw ArgumentError('DB 내보내기 파일이 아니에요.');
    }
    if (!const [
      '',
      'sunwi',
      'downloads',
      'raw_details',
    ].contains(subdirectory)) {
      throw ArgumentError.value(subdirectory);
    }
    if (Platform.isIOS) {
      final root = await iosExportsDirectory();
      final directory = subdirectory.isEmpty
          ? root
          : await PrivateFiles.ensureDirectory(
              Directory('${root.path}/$subdirectory'),
            );
      final name = source.uri.pathSegments.last;
      var target = File('${directory.path}/$name');
      if (!replaceOwnedAutomatic && await target.exists()) {
        target = File(
          '${directory.path}/${DateTime.now().microsecondsSinceEpoch}_$name',
        );
      }
      // Checked S1 copy publishes by atomic rename, so partial files stay hidden.
      if (source.path.endsWith('.db')) {
        await DatabaseStorage.withExchange(
          target.path,
          () => DatabaseFiles.copy(source, target, replace: false),
        );
      } else {
        await PrivateFiles.copy(source, target);
      }
      return SavedPublicFile(
        uri: target.uri.toString(),
        filename: target.uri.pathSegments.last,
        location: '앱 안의 파일 목록',
        downloads: false,
      );
    }
    try {
      if (!await ExportStorageAccess.ensure(context: context)) return null;
    } catch (_) {
      if (context == null ||
          !context.mounted ||
          !ExportStorageAccess.foreground) {
        await ExportStorageAccess._deferFailureNotice();
      }
      rethrow;
    }
    Future<SavedPublicFile?> save({
      bool download = false,
      bool pick = false,
    }) async {
      try {
        final result = await ExportStorageAccess.channel
            .invokeMapMethod<Object?, Object?>('publish', {
              'path': source.path,
              if (databaseOnly) 'databaseOnly': true,
              if (replaceOwnedAutomatic && !download && !pick)
                'replaceOwnedAutomatic': true,
              'filename': source.uri.pathSegments.last,
              'directory':
                  '${download ? 'Download' : 'Documents'}/$folder/${subdirectory.isEmpty ? '' : '$subdirectory/'}',
              if (pick) 'pickLocation': true,
              'interactive':
                  context != null &&
                  context.mounted &&
                  ExportStorageAccess.foreground,
            });
        return result == null ? null : SavedPublicFile.fromMap(result);
      } catch (_) {
        if ((download || pick) &&
            (context == null ||
                !context.mounted ||
                !ExportStorageAccess.foreground)) {
          await ExportStorageAccess._deferFailureNotice();
        }
        rethrow;
      }
    }

    try {
      return await save();
    } on PlatformException catch (error) {
      if (error.code == 'AUTO_EXPORT_REQUIRES_REMOVAL') {
        await ExportStorageAccess.automaticUnavailableOnce();
        return null;
      }
      if (error.code != 'EXPORT_LOCATION_REQUIRED') {
        if (context == null ||
            !context.mounted ||
            !ExportStorageAccess.foreground) {
          await ExportStorageAccess._deferFailureNotice();
        }
        rethrow;
      }
      if (context == null ||
          !context.mounted ||
          !ExportStorageAccess.foreground) {
        await ExportStorageAccess.deferNotice();
        return null;
      }
      final choice = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('저장 위치 선택'),
          content: const Text('문서 폴더에 저장하지 못했어요. 다운로드 폴더에 저장할까요?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('취소'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'pick'),
              child: const Text('직접 위치 고르기'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'download'),
              child: const Text('다운로드에 저장'),
            ),
          ],
        ),
      );
      if (choice == null) return null;
      if (!context.mounted || !ExportStorageAccess.foreground) {
        await ExportStorageAccess.deferNotice();
        return null;
      }
      return save(download: choice == 'download', pick: choice == 'pick');
    } on MissingPluginException {
      if (context == null ||
          !context.mounted ||
          !ExportStorageAccess.foreground) {
        await ExportStorageAccess._deferFailureNotice();
      }
      rethrow;
    }
  }
}
