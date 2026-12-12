import 'dart:io';

import 'package:open_filex/open_filex.dart';

import 'ios_file_transfer.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../widgets/sr_snack_bar.dart';
import 'app_storage_paths.dart';
import 'db_export_diagnostics.dart';
import 'file_storage.dart';

typedef SavedDbExport = SavedPublicFile;

class DbExportLocation {
  static String get backupLocationHint => Platform.isIOS
      ? '앱 안의 파일 목록에 백업 사본을 저장해요. 공유를 눌러 파일 앱에도 저장할 수 있어요.'
      : '${AppStoragePaths.exportsDisplayLabel}/에 저장해요.\n저장하지 못하면 다른 위치를 고를 수 있어요.\nAndroid 7~9에서는 파일 저장 권한이 필요해요.';

  static const _channel = MethodChannel(
    'com.fentanest.mysafetyreport/permissions',
  );
  static Future<File> stage(String filename) =>
      DbExportDiagnostics.run(DbExportStep.temporaryFile, () async {
        if (!filename.endsWith('.db')) throw ArgumentError('DB 내보내기 파일이 아니에요.');
        if (filename == '.db' ||
            filename.contains('/') ||
            filename.contains(r'\') ||
            filename.contains('..') ||
            filename.contains('\x00')) {
          throw ArgumentError('DB 내보내기 파일 이름에 쓸 수 없는 글자가 있어요.');
        }
        final dir = await getTemporaryDirectory();
        return File('${dir.path}/$filename');
      });

  static Future<void> releaseStage(File file) async {
    if (!await file.exists()) return;
    if (Platform.isIOS) {
      await DatabaseStorage.withExchange(
        file.path,
        () => DatabaseFiles.removeFamily(file.path),
      );
    } else {
      await PrivateFiles.remove(file);
    }
  }

  static Future<SavedDbExport?> publish(
    File source, {
    BuildContext? context,
    String subdirectory = '',
  }) => DbExportDiagnostics.run(
    DbExportStep.publish,
    () => PublicFileStorage.publish(
      source,
      context: context,
      subdirectory: subdirectory,
      databaseOnly: true,
    ),
  );

  static Future<bool> open(
    SavedDbExport saved, {
    String action = 'location',
  }) async {
    if (Platform.isIOS) {
      final path = File.fromUri(Uri.parse(saved.uri)).path;
      if (action == 'location') return false;
      if (action == 'share') {
        await IosFileTransfer.share([path]);
        return true;
      }
      return (await OpenFilex.open(path)).type == ResultType.done;
    }
    try {
      return await _channel.invokeMethod<bool>('openDbExport', {
            ...saved.arguments,
            'action': action,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<void> notify(SavedDbExport saved) async {
    if (Platform.isIOS) {
      await ExportStorageAccess.deferIosSavedNotice(saved.filename);
      return;
    }
    try {
      await _channel.invokeMethod<void>('notifyDbExport', saved.arguments);
    } on PlatformException {
      /* The saved export stays complete. */
    } on MissingPluginException {
      /* Non-Android test environment. */
    }
  }

  static Future<void> completed(
    BuildContext context,
    SavedDbExport saved,
  ) async {
    final foreground =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (!foreground || !context.mounted) {
      await notify(saved);
      return;
    }
    if (!context.mounted) return;
    showSrSnack(
      context,
      '${saved.filename.endsWith('.db') ? 'DB' : '파일'} 저장 완료\n${saved.filename}\n${saved.location}',
      duration: const Duration(seconds: 15),
      action: openAction(context, saved),
    );
  }

  /// 저장 위치를 누른 사용자에게만 보여 준다. 저장이 끝났다고 창을 저절로 열지 않는다.
  static SnackBarAction openAction(BuildContext context, SavedDbExport saved) =>
      SnackBarAction(
        label: '저장 위치 열기',
        onPressed: () => showLocation(context, saved),
      );

  static Future<void> showLocation(
    BuildContext context,
    SavedDbExport saved,
  ) async {
    if (await open(saved)) return;
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('${saved.filename.endsWith('.db') ? 'DB' : '파일'} 저장 완료'),
        content: SelectableText(
          '${saved.filename}\n${saved.location}\n${Platform.isIOS ? '공유를 누른 뒤 파일에 저장을 고르면 파일 앱으로 내보낼 수 있어요.' : '파일 앱을 열지 못했어요. 파일 열기나 공유를 눌러 주세요.'}',
        ),
        actions: [
          TextButton(
            onPressed: () async {
              if (!await open(saved, action: 'file') && ctx.mounted) {
                showSrSnack(ctx, '파일을 열 수 있는 앱이 없어요.', kind: SrSnackKind.error);
              }
            },
            child: const Text('파일 열기'),
          ),
          TextButton(
            onPressed: () async {
              if (!await open(saved, action: 'share') && ctx.mounted) {
                showSrSnack(ctx, '공유 앱을 열지 못했어요.', kind: SrSnackKind.error);
              }
            },
            child: const Text('공유'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('확인'),
          ),
        ],
      ),
    );
  }
}
