import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:app_file_storage/src/darwin_storage_platform.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
// Runs with the app's Flutter test harness, not this plugin's standalone deps.
// ignore: depend_on_referenced_packages
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'dart_coordinator_contract.dart' show CoordinatorProbe;

class _BackupPaths extends PathProviderPlatform {
  _BackupPaths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CoordinatorProbe native;
  late int owner;
  late String name;
  setUp(() {
    final library = Platform.environment['IOS_S1_HOST_CORE']!;
    final path = library.toNativeUtf8();
    try {
      // Export the host fixture's real coordinator to DynamicLibrary.process,
      // exactly where the product DarwinOwnerBarrier looks up its symbols.
      final handle = DynamicLibrary.process()
          .lookupFunction<
            Pointer<Void> Function(Pointer<Utf8>, Int),
            Pointer<Void> Function(Pointer<Utf8>, int)
          >('dlopen')(path, 2 | 8);
      expect(handle, isNot(nullptr));
    } finally {
      calloc.free(path);
    }
    native = CoordinatorProbe(library);
    owner = native.owner();
    final ownerName =
        ((owner >> 32) & 0xffffffff).toRadixString(16).padLeft(8, '0') +
        (owner & 0xffffffff).toRadixString(16).padLeft(8, '0');
    name = 'sr.storage.drain.$ownerName';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          DarwinStoragePlatform.environmentChannel,
          (_) async => {'owner': ownerName, 'protectedDataAvailable': true},
        );
  });
  tearDown(() {
    IsolateNameServer.removePortNameMapping(name);
    // Success proves no admission ticket was leaked by either failure path.
    expect(native.detach(owner), 0);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          DarwinStoragePlatform.environmentChannel,
          null,
        );
  });

  Future<({DarwinStoragePlatform platform, String backups})>
  backupPlatform() async {
    final temporary = await Directory.systemTemp.createTemp(
      'rebuild-exchange-',
    );
    addTearDown(() => temporary.delete(recursive: true));
    final root = await temporary.resolveSymbolicLinks();
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _BackupPaths(root);
    addTearDown(() => PathProviderPlatform.instance = previousPaths);
    final ownerName = name.split('.').last;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          DarwinStoragePlatform.environmentChannel,
          (_) async => {
            'abi': 1,
            'owner': ownerName,
            'protectedDataAvailable': true,
            'legacyDatabaseRoot': root,
          },
        );
    return (
      // This host suite lives under native/test and uses the real C coordinator.
      // ignore: invalid_use_of_visible_for_testing_member
      platform: DarwinStoragePlatform.forMacHostTest(
        Platform.environment['IOS_S1_HOST_CORE']!,
      ),
      backups: '$root/backups',
    );
  }

  test(
    'backups directory resolves to the second live destination exchange',
    () async {
      final (:platform, :backups) = await backupPlatform();
      await Directory(backups).create();
      final connection = await platform.invoke('dbConnect', {
        'path': '$backups/pre-rebuild-connected.db',
        'role': 'activity',
      });
      addTearDown(() => platform.invoke('dbRelease', {'token': connection}));
      Future<String> resolveBackups() async =>
          (await platform.invoke('dbResolve', {'path': backups}))['family']
              as String;
      expect(await resolveBackups(), backups);
      for (final run in [1, 2]) {
        final destination = '$backups/pre-rebuild-run-$run.db';
        final drain = await platform.invoke('dbDrain', {'path': destination});
        try {
          expect(await resolveBackups(), backups);
          final exchange = await platform.invoke('dbExchange', {
            'token': drain,
          });
          try {
            expect(await resolveBackups(), destination);
          } finally {
            await platform.invoke('dbRelease', {'token': exchange});
          }
        } finally {
          await platform.invoke('dbRelease', {'token': drain});
        }
        expect(await resolveBackups(), backups);
      }
    },
  );

  test(
    'first backup acquires a destination drain before the folder exists',
    () async {
      final (:platform, :backups) = await backupPlatform();
      final drain = await platform.invoke('dbDrain', {
        'path': '$backups/pre-rebuild-run-1.db',
      });
      try {
        expect(await Directory(backups).exists(), isTrue);
        expect(await File('$backups/pre-rebuild-run-1.db').exists(), isFalse);
      } finally {
        await platform.invoke('dbRelease', {'token': drain});
      }
    },
  );

  test('live backup exchange validates its existing directory', () async {
    final (:platform, :backups) = await backupPlatform();
    await Directory(backups).create();
    final drain = await platform.invoke('dbDrain', {
      'path': '$backups/pre-rebuild-run-1.db',
    });
    try {
      final exchange = await platform.invoke('dbExchange', {'token': drain});
      try {
        expect(
          await platform.invoke('dbValidateFile', {
            'path': backups,
            'token': exchange,
          }),
          backups,
        );
        final other = '$backups/pre-rebuild-other.db';
        await expectLater(
          platform.invoke('dbValidateFile', {'path': other, 'token': exchange}),
          throwsStateError,
        );
        final otherDrain = await platform.invoke('dbDrain', {'path': other});
        try {
          final otherExchange = await platform.invoke('dbExchange', {
            'token': otherDrain,
          });
          try {
            expect(
              (await platform.invoke('dbResolve', {'path': backups}))['family'],
              backups,
            );
          } finally {
            await platform.invoke('dbRelease', {'token': otherExchange});
          }
        } finally {
          await platform.invoke('dbRelease', {'token': otherDrain});
        }
      } finally {
        await platform.invoke('dbRelease', {'token': exchange});
      }
    } finally {
      await platform.invoke('dbRelease', {'token': drain});
    }
  });

  test('backup admission refuses a symlink in place of the folder', () async {
    final (:platform, :backups) = await backupPlatform();
    final other = await Directory('$backups-outside').create();
    await Link(backups).create(other.path);
    await expectLater(
      platform.invoke('dbDrain', {'path': '$backups/pre-rebuild-run-1.db'}),
      throwsA(isA<Exception>()),
    );
    expect(await other.list().toList(), isEmpty);
  });

  test(
    'handler error reports, preserves live FD and accepts later drain/admission',
    () async {
      final root = await Directory.systemTemp.createTemp('drain-handler-');
      final file = File('${root.path}/proof');
      final fd = await file.open(mode: FileMode.write);
      final failures = <FlutterErrorDetails>[];
      final previous = FlutterError.onError;
      final failed = Completer<void>(), closed = Completer<void>();
      var attempts = 0;
      var fdClosed = false;
      FlutterError.onError = (details) {
        failures.add(details);
        failed.complete();
      };
      try {
        final platform = DarwinStoragePlatform();
        platform.listen((_) async {
          attempts++;
          if (attempts == 1) throw StateError('injected_close_handler');
          await fd.close();
          fdClosed = true;
          closed.complete();
        });
        await platform.admitted(() async {});
        final drain = IsolateNameServer.lookupPortByName(name)!;
        drain.send(file.path);
        await failed.future;
        expect(failures, hasLength(1));
        expect(
          failures.single.exception.toString(),
          contains('injected_close_handler'),
        );
        await platform.admitted(() async {
          await fd.writeString('same engine recovery');
          await fd.flush();
        });
        drain.send(file.path);
        await closed.future;
        await expectLater(fd.length(), throwsA(isA<FileSystemException>()));
        expect(
          await platform.admitted(file.readAsString),
          'same engine recovery',
        );
        expect(attempts, 2);
      } finally {
        FlutterError.onError = previous;
        if (!fdClosed) await fd.close();
        await root.delete(recursive: true);
      }
    },
  );

  test('registration collision reports and still blocks admission', () async {
    final port = ReceivePort();
    expect(IsolateNameServer.registerPortWithName(port.sendPort, name), true);
    final failures = <FlutterErrorDetails>[];
    final previous = FlutterError.onError;
    FlutterError.onError = failures.add;
    try {
      final platform = DarwinStoragePlatform();
      platform.listen((_) async {});
      await expectLater(platform.admitted(() async => true), throwsStateError);
      expect(failures, hasLength(1));
      expect(
        failures.single.exception.toString(),
        contains('database_drain_registration'),
      );
      expect(IsolateNameServer.lookupPortByName(name), port.sendPort);
    } finally {
      FlutterError.onError = previous;
      port.close();
    }
  });
}
