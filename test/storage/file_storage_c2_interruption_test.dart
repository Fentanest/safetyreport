import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_database_exchange.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late CommunityStore store;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('c2-real-kill-');
    await databaseFactory.setDatabasesPath(root.path);
    store = await CommunityStore.open(scopeRoot: '${'${root.path}/community.db'}.scope', path: '${root.path}/community.db');
  });
  tearDown(() async {
    DatabaseFiles.faultForTest = null;
    await CommunityStore.closeForTest(store.path);
    await root.delete(recursive: true);
  });
  Future<void> make(String path, String text) async {
    final db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await db.execute(
      'CREATE TABLE payload(id INTEGER PRIMARY KEY,value TEXT,b BLOB)',
    );
    await db.insert('payload', {
      'id': 8,
      'value': text,
      'b': Uint8List(1024 * 1024),
    });
    await db.close();
  }

  Future<String> value(String path) async {
    final db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    try {
      return (await db.query('payload', columns: ['value'])).single['value']!
          as String;
    } finally {
      await db.close();
    }
  }

  for (final point in ['copy_chunk', 'published']) {
    test(
      'actual SIGKILL $point recovers actual SQLite and repeated recovery preserves result',
      () async {
        final target = '${root.path}/standalone_reports.db',
            prepared = '${root.path}/prepared.db';
        await make(target, 'old 한글');
        await make(prepared, 'new 한글');
        final operation = '11111111-1111-4111-8111-111111111111';
        final backup = '$target.exchange-good-$operation.db';
        await DatabaseStorage.withExchange(target, () async {
          await DatabaseFiles.copy(File(target), File(backup));
          final previousDataset = await store.localDatasetId();
          final next = newUuidV4();
          final record = <String, Object?>{
            'format_version': 1,
            'operation_id': operation,
            'stage': 'publishing',
            'previous_good': backup,
            'previous_sha256': await DatabaseFiles.hash(File(backup)),
            'previous_target_sha256': await DatabaseFiles.hash(File(target)),
            'prepared_sha256': await DatabaseFiles.hash(File(prepared)),
            'previous_dataset': previousDataset,
            'previous_history': '[]',
            'next_dataset': next,
          };
          await DatabaseFiles.writeJournal(
            File('$target.exchange.json'),
            record,
          );
          final result = await Process.run(
            Platform.isMacOS ? 'dart' : '/home/better0101/development/flutter-3.47.5/bin/cache/dart-sdk/bin/dart',
            [
              '--packages=.dart_tool/package_config.json',
              Platform.isMacOS ? 'test/support/file_storage_c2_child_darwin.dart' : 'test/support/file_storage_c2_child.dart',
              root.path,
              prepared,
              target,
              point,
            ],
          );
          expect(
            result.exitCode,
            -9,
            reason: '${result.stdout}\n${result.stderr}',
          );
        });
        expect(
          await value(target),
          point == 'copy_chunk' ? 'old 한글' : 'new 한글',
        );
        await LocalDatabaseExchange.recover(target, store: store);
        await LocalDatabaseExchange.recover(target, store: store);
        expect(
          await value(target),
          point == 'copy_chunk' ? 'old 한글' : 'new 한글',
        );
        expect(File('$target.exchange.json').existsSync(), isFalse);
        expect(File('$target.file-storage-part').existsSync(), isFalse);
        expect(
          File('$target.exchange-recovery.file-storage-part').existsSync(),
          isFalse,
        );
      },
    );
  }
  test(
    'actual SIGKILL during first exchange journal write recovers proven prepared tmp',
    () async {
      final target = '${root.path}/standalone_reports.db',
          prepared = '${root.path}/prepared.db';
      await make(target, 'old');
      await make(prepared, 'new');
      final operation = '22222222-2222-4222-8222-222222222222',
          backup =
              '$target.exchange-good-22222222-2222-4222-8222-222222222222.db';
      await DatabaseStorage.withExchange(target, () async {
        await DatabaseFiles.copy(File(target), File(backup));
        final record = <String, Object?>{
          'format_version': 1,
          'operation_id': operation,
          'stage': 'prepared',
          'previous_good': backup,
          'previous_sha256': await DatabaseFiles.hash(File(backup)),
          'previous_target_sha256': await DatabaseFiles.hash(File(target)),
          'prepared_sha256': await DatabaseFiles.hash(File(prepared)),
          'previous_dataset': await store.localDatasetId(),
          'previous_history': '[]',
          'next_dataset': newUuidV4(),
        };
        final input = File('${root.path}/journal-input.json')
          ..writeAsStringSync(jsonEncode(record));
        final result = await Process.run(
          Platform.isMacOS ? 'dart' : '/home/better0101/development/flutter-3.47.5/bin/cache/dart-sdk/bin/dart',
          [
            '--packages=.dart_tool/package_config.json',
            Platform.isMacOS ? 'test/support/file_storage_c2_child_darwin.dart' : 'test/support/file_storage_c2_child.dart',
            root.path,
            input.path,
            '$target.exchange.json',
            'journal_sync',
            'journal',
          ],
        );
        expect(result.exitCode, -9, reason: '${result.stderr}');
      });
      expect(File('$target.exchange.json').existsSync(), isFalse);
      expect(File('$target.exchange.json.tmp').existsSync(), isTrue);
      await LocalDatabaseExchange.recover(target, store: store);
      await LocalDatabaseExchange.recover(target, store: store);
      expect(await value(target), 'old');
      expect(File('$target.exchange.json.tmp').existsSync(), isFalse);
    },
  );
  test(
    'partial copy and rename failure preserve old SQLite; processed temp is removed',
    () async {
      final target = File('${root.path}/standalone_reports.db'),
          prepared = File('${root.path}/prepared.db');
      await make(target.path, 'old');
      await make(prepared.path, 'new');
      for (final point in ['copy_chunk', 'rename']) {
        DatabaseFiles.faultForTest = (p, path) {
          if (p == point && path == target.path) {
            throw const FileSystemException('synthetic');
          }
        };
        await expectLater(
          DatabaseStorage.withExchange(
            target.path,
            () => DatabaseFiles.copy(prepared, target),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await value(target.path), 'old');
        expect(File('${target.path}.file-storage-part').existsSync(), isFalse);
      }
    },
  );
  test(
    'unknown exchange metadata preserves partial copies and old database',
    () async {
      final target = '${root.path}/standalone_reports.db';
      await make(target, 'old');
      final before = await DatabaseFiles.hash(File(target));
      final journal = File('$target.exchange.json')..writeAsStringSync('{half');
      final parts = [
        File('$target.file-storage-part'),
        File('$target.exchange-recovery.file-storage-part'),
      ];
      for (final file in parts) {
        file.writeAsStringSync('preserve unknown evidence');
      }
      await expectLater(
        LocalDatabaseExchange.recover(target, store: store),
        throwsA(isA<FormatException>()),
      );
      expect(await DatabaseFiles.hash(File(target)), before);
      expect(journal.readAsStringSync(), '{half');
      for (final file in parts) {
        expect(file.readAsStringSync(), 'preserve unknown evidence');
      }
    },
  );
}
