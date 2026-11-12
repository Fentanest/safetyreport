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

import 'dart_coordinator_contract.dart' show CoordinatorProbe;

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
