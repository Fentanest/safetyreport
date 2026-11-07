import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:share_plus/share_plus.dart';
import 'package:safetyreport/screens/raw_detail_view_screen.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/models/sunwi.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/sunwi_service.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

class _DeniedFile implements File {
  _DeniedFile(this.delegate);
  final File delegate;
  @override
  String get path => delegate.path;
  @override
  Future<File> writeAsString(
    String value, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) =>
      Future.error(const FileSystemException('synthetic denied public folder'));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _DeniedPublic extends IOOverrides {
  _DeniedPublic(this.public);
  final Directory public;
  @override
  Directory createDirectory(String path) =>
      path.startsWith('/storage/') ? public : super.createDirectory(path);
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.startsWith('${public.path}/') ? _DeniedFile(file) : file;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('phase B has no temporary file-write allowances', () {
    final rows =
        (jsonDecode(
                  File(
                    'tool/file_storage/temporary_writers.json',
                  ).readAsStringSync(),
                )
                as List)
            .cast<Map>();
    expect(rows.where((row) => row['stage'] == 'B'), isEmpty);
  });

  test(
    'automatic CSV failure records a notice without a Download retry',
    () async {
      final root = Directory.systemTemp.createTempSync('csv-failure-');
      final cache = Directory('${root.path}/cache')..createSync();
      final public = Directory('${root.path}/public')..createSync();
      final old = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(cache.path);
      SharedPreferences.setMockInitialValues({});
      ExportStorageAccess.androidForTest = true;
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ExportStorageAccess.channel, (call) async {
            calls.add(call);
            if (call.method == 'getAndroidSdkInt') return 33;
            throw PlatformException(code: 'EXPORT_LOCATION_REQUIRED');
          });
      try {
        final dataset = SunwiDataset(
          payload: SunwiPayload.fromJson({}),
          allRows: [],
          top5Rows: [],
        );
        Object? failure;
        String? saved;
        try {
          saved = await IOOverrides.runWithIOOverrides(
            () => SunwiService.exportStandaloneCsv(dataset, top5: false),
            _DeniedPublic(public),
          );
        } catch (error) {
          failure = error;
        }
        expect(
          (await SharedPreferences.getInstance()).getBool(
            ExportStorageAccess.pendingKey,
          ),
          isTrue,
          reason:
              'automatic storage failures must not disappear in the repository catch',
        );
        expect(failure, isNull);
        expect(saved, isNull);
        final saves = calls.where((call) => call.method == 'publish').toList();
        expect(saves, hasLength(1));
        expect(
          (saves.single.arguments as Map)['replaceOwnedAutomatic'],
          isTrue,
        );
        expect(
          (saves.single.arguments as Map)['directory'],
          'Documents/${PublicFileStorage.folder}/sunwi/',
        );
        expect(public.listSync(), isEmpty);
        expect(cache.listSync().whereType<File>(), isEmpty);
      } finally {
        ExportStorageAccess.androidForTest = null;
        PathProviderPlatform.instance = old;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(ExportStorageAccess.channel, null);
        root.deleteSync(recursive: true);
      }
    },
  );
  test(
    'raw sharing removes its owned scope including storage bookkeeping',
    () async {
      final root = Directory.systemTemp.createTempSync('raw-share-scope-');
      debugRawShareTempDir = () async => root;
      debugRawShareHook = (_) async =>
          const ShareResult('', ShareResultStatus.success);
      debugRawShareFileWrite = null;
      try {
        await sharePrettyRawJson('report', '{"result":{}}');
        expect(
          root.listSync().whereType<Directory>(),
          isEmpty,
          reason:
              'completed sharing must not leave per-file lock directories inside its temporary scope',
        );
      } finally {
        debugRawShareTempDir = null;
        debugRawShareHook = null;
        debugRawShareFileWrite = null;
        root.deleteSync(recursive: true);
      }
    },
  );
}
