import 'dart:async';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:app_file_storage/src/storage_platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.fentanest.app_file_storage/files');
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('android-part-admission-');
    DatabaseStorage.debugNativeBridge = true;
  });
  tearDown(() async {
    DatabaseStorage.debugNativeBridge = false;
    storagePlatformForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  });

  test(
    'Dart copy waits for native path admission before creating a part',
    () async {
      final source = File('${root.path}/source.db')
        ..writeAsBytesSync([1, 2, 3]);
      final target = File('${root.path}/picked_db_123.db');
      final part = File('${target.path}.file-storage-part');
      final requested = Completer<void>();
      final admitted = Completer<void>();
      final paths = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final path = (call.arguments as Map)['path'] as String;
            if (call.method == 'dbResolve') return {'path': path, 'family': ''};
            expect(call.method, 'dbValidateFile');
            paths.add(path);
            if (path == part.path && !requested.isCompleted) {
              requested.complete();
              await admitted.future;
              expect(part.existsSync(), isFalse);
            }
            return path;
          });
      final copy = DatabaseFiles.copy(source, target);
      await requested.future;
      expect(paths, [source.path, target.path, part.path]);
      expect(part.existsSync(), isFalse);
      expect(target.existsSync(), isFalse);
      admitted.complete();
      await copy;
      expect(target.readAsBytesSync(), [1, 2, 3]);
      expect(part.existsSync(), isFalse);
    },
  );

  test('an engine without the storage plugin cannot create any part', () async {
    final source = File('${root.path}/source.db')..writeAsBytesSync([1, 2, 3]);
    final target = File('${root.path}/picked_db_123.db');
    await expectLater(
      DatabaseFiles.copy(source, target),
      throwsA(isA<MissingPluginException>()),
    );
    expect(target.existsSync(), isFalse);
    expect(root.listSync().whereType<File>().map((f) => f.path), [source.path]);
  });

  test(
    'Android admission precedes test fixtures and is always coordinated',
    () {
      // The Android branch is selected before the fixture override. An Android
      // product build therefore cannot take the uncoordinated host adapter.
      storagePlatformForTest = storagePlatform();
      final android = storagePlatform(debugAndroidBridge: true);
      expect(android, isA<AndroidStoragePlatform>());
      expect(android.coordinated, isTrue);
      final selection = File(
        'packages/app_file_storage/lib/src/storage_platform.dart',
      ).readAsStringSync();
      expect(
        selection,
        contains('if (Platform.isAndroid || debugAndroidBridge)'),
      );
      for (final file in Directory(
        'lib',
      ).listSync(recursive: true).whereType<File>()) {
        if (!file.path.endsWith('.dart')) continue;
        expect(
          file.readAsStringSync(),
          isNot(contains('storagePlatformForTest =')),
          reason: file.path,
        );
        expect(
          file.readAsStringSync(),
          isNot(contains('debugNativeBridge =')),
          reason: file.path,
        );
      }
    },
  );

  test(
    'production kernel constructors and path binding have no unchecked caller',
    () {
      final constructors = <String, int>{};
      for (final directory in ['lib', 'packages/app_file_storage/lib']) {
        for (final file in Directory(
          directory,
        ).listSync(recursive: true).whereType<File>()) {
          if (!file.path.endsWith('.dart') ||
              file.path.endsWith('/database_file_kernel.dart')) {
            continue;
          }
          final count = RegExp(
            r'\bDatabaseFileKernel\(',
          ).allMatches(file.readAsStringSync()).length;
          if (count > 0) constructors[file.path] = count;
        }
      }
      expect(constructors, {
        'packages/app_file_storage/lib/src/storage_platform.dart': 1,
        'packages/app_file_storage/lib/src/linux_storage_platform.dart': 1,
      });
      final kernelCalls = <String, int>{};
      for (final directory in ['lib', 'packages/app_file_storage/lib']) {
        for (final file in Directory(
          directory,
        ).listSync(recursive: true).whereType<File>()) {
          if (!file.path.endsWith('.dart')) continue;
          final count = RegExp(
            r'\.kernel\s*\(',
          ).allMatches(file.readAsStringSync()).length;
          if (count > 0) kernelCalls[file.path] = count;
        }
      }
      expect(kernelCalls, {
        'packages/app_file_storage/lib/src/database_files.dart': 1,
      });
      final facade = File(
        'packages/app_file_storage/lib/src/database_files.dart',
      ).readAsStringSync();
      expect(
        facade,
        contains('File(await DatabaseStorage.validateFile(path, read: read))'),
      );
      expect(facade, contains('path: _path,'));
      final plugin = File(
        'packages/app_file_storage/android/src/main/kotlin/com/fentanest/app_file_storage/AppFileStoragePlugin.kt',
      ).readAsStringSync();
      // A missing call is -1, which would otherwise read as "before".
      final attach = plugin.indexOf('override fun onAttachedToEngine');
      final sweep = plugin.indexOf('StartupPartCleanup.process.ensure(app)');
      expect(attach, greaterThanOrEqualTo(0));
      expect(sweep, greaterThan(attach));
      expect(
        sweep,
        lessThan(plugin.indexOf('MethodChannel(binding.binaryMessenger')),
      );
      expect(sweep, lessThan(plugin.indexOf('channel.setMethodCallHandler')));
    },
  );

  test('owned Android components must stay in the single app process', () {
    // Every local package's manifest merges into the app; any of them could
    // start a second process that sweeps a live part of the first.
    final dirs = [
      'android/app/src',
      for (final package in Directory(
        'packages',
      ).listSync().whereType<Directory>())
        if (Directory('${package.path}/android/src').existsSync())
          '${package.path}/android/src',
    ];
    expect(dirs, contains('packages/app_file_storage/android/src'));
    expect(dirs, contains('packages/community_attestation/android/src'));
    for (final dir in dirs) {
      for (final file in Directory(
        dir,
      ).listSync(recursive: true).whereType<File>()) {
        if (!file.path.endsWith('AndroidManifest.xml')) continue;
        expect(
          RegExp(r'android:process\s*=').hasMatch(file.readAsStringSync()),
          isFalse,
          reason: '${file.path}: startup orphan ownership requires one process',
        );
      }
    }
  });
}
