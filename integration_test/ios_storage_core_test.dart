import 'dart:ffi';
import 'dart:io';

import 'package:app_file_storage/src/darwin_file_io.dart';
import 'package:app_file_storage/app_file_storage.dart';
import 'package:sqflite/sqflite.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

import '../packages/app_file_storage/native/test/dart_kernel_contract.dart'
    show kernelContract;

import '../packages/app_file_storage/native/test/dart_coordinator_contract.dart'
    show coordinatorContract, workerReceiptContract;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('product-linked receipt worker ABI', (tester) async {
    final support = await getApplicationSupportDirectory();
    final root = await support.createTemp('receipt-worker-');
    try {
      await workerReceiptContract(root);
    } finally {
      await root.delete(recursive: true);
    }
  });
  testWidgets('product-linked owner admission barrier', (tester) async {
    await coordinatorContract();
    final environment = await const MethodChannel(
      'com.fentanest.app_file_storage/darwin',
    ).invokeMapMethod<String, Object?>('environment');
    expect(environment!['owner'], matches(RegExp(r'^[0-9a-f]{16}$')));
  });

  testWidgets('product-linked core shares checked handles across workers', (
    tester,
  ) async {
    expect(Platform.isIOS, isTrue);
    final environment = await const MethodChannel(
      'com.fentanest.app_file_storage/darwin',
    ).invokeMapMethod<String, Object?>('environment');
    expect(environment!['abi'], 1);
    // Observe the old sqflite root; this test never opens/migrates an app DB.
    expect(environment['legacyDatabaseRoot'], endsWith('/Documents'));
    expect(environment['protectedDataAvailable'], isTrue);
    final lib = DynamicLibrary.process();
    for (final name in [
      'sr_storage_abi_version',
      'sr_error_kind',
      'sr_root_open',
      'sr_open',
      'sr_close',
      'sr_stat',
      'sr_protection_class',
      'sr_matches',
      'sr_read',
      'sr_write',
      'sr_sync',
      'sr_range',
      'sr_mkdir',
      'sr_rename',
      'sr_unlink',
    ]) {
      expect(lib.providesSymbol(name), isTrue, reason: name);
    }
    final support = await getApplicationSupportDirectory();
    final root = await support.createTemp('storage-core-contract-');
    final a = await DarwinFileIo.openRoot(root.path);
    final b = await DarwinFileIo.openRoot(root.path);
    try {
      final writer = await a.open('fixture', DarwinFileIo.createExclusive);
      final bytes = Uint8List.fromList([0, 255, 13, 10, 42]);
      expect(await a.protectionClass(writer), 3);
      await a.write(writer, bytes);
      await a.sync(writer);
      expect((await a.identity(writer)).size, bytes.length);
      await a.close(writer);
      final reader = await b.open('fixture', DarwinFileIo.readOnly);
      expect(await b.read(reader), bytes);
      await b.close(reader);
      await a.mkdir('nested');
      final dir = await a.open('nested', DarwinFileIo.directory);
      expect(await a.protectionClass(dir), 3);
      await a.close(dir);
      final la = await a.open('lock', DarwinFileIo.lockFile);
      final lb = await b.open('lock', DarwinFileIo.lockFile);
      // IDs must come from the same process registry, not a library per worker.
      expect(la, isNot(lb));
      expect(await a.protectionClass(la), 3);
      await a.range(la, 1, 1);
      await expectLater(
        b.range(lb, 1, 2),
        throwsA(isA<DarwinStorageException>()),
      );
      await a.close(la);
      await b.range(lb, 1, 2);
      await b.close(lb);
      await a.rename('fixture', 'published');
      await a.unlink('published');
      await a.unlink('lock');
    } finally {
      await a.dispose();
      await b.dispose();
      await root.delete(recursive: true);
    }
  });
  testWidgets('product-linked checked database file kernel', (tester) async {
    final support = await getApplicationSupportDirectory();
    final temporary = await support.createTemp('storage-kernel-contract-');
    final root = Directory(await temporary.resolveSymbolicLinks());
    final io = await DarwinFileIo.openRoot(root.path);
    try {
      await kernelContract(root, io);
    } finally {
      await io.dispose();
      await root.delete(recursive: true);
    }
  });
  testWidgets(
    'product facade selects Darwin and refuses unregistered DB admission',
    (tester) async {
      final support = await getApplicationSupportDirectory();
      final temporary = await support.createTemp('storage-facade-contract-');
      final root = Directory(await temporary.resolveSymbolicLinks());
      final source = File('${root.path}/fixture');
      await source.writeAsString('한글\nchecked-facade');
      try {
        expect(
          await DatabaseFiles.identity(source),
          matches(RegExp(r'^\d+:\d+$')),
        );
        expect(await DatabaseFiles.hash(source), hasLength(64));
        final resolved = await DatabaseStorage.resolve(source.path);
        expect(resolved.path, source.path);
        // S1b registration is deliberately missing. No Linux loader, SQLite
        // creation, or empty replacement DB is allowed to masquerade as success.
        final target = '${root.path}/standalone_reports_demo.db';
        await expectLater(
          DatabaseStorage.open(databaseFactory, target),
          throwsUnsupportedError,
        );
        expect(await File(target).exists(), isFalse);
        expect(
          await File('$target.file-storage-connection.lock').exists(),
          isFalse,
        );
      } finally {
        await root.delete(recursive: true);
      }
    },
  );
}
