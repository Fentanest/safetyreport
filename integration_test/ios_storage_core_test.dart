import 'dart:ffi';
import 'dart:convert';
import 'dart:io';
import 'package:safetyreport/services/bundled_sqlite.dart';
import 'package:safetyreport/services/sqlite_connection.dart';
import 'package:safetyreport/services/plate_group_sql.dart';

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
      'sr_storage_health',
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
  testWidgets('owned DB staging tree requires real child close before removal', (
    tester,
  ) async {
    await BundledSqlite.initialize();
    final tree = await DatabaseFiles.temporary('owned-db-product-');
    final bytes = File('${tree.path}/payload');
    await DatabaseFiles.writeBytes(bytes, [0, 255, 42]);
    expect(await DatabaseFiles.readBytes(bytes), [0, 255, 42]);
    // Non-.db SQLite snapshots must still have native reservation/lease tracking.
    final db = await openAppDatabase(
      '${tree.path}/content.part',
      singleInstance: false,
    );
    try {
      await db.execute('CREATE TABLE proof(value TEXT)');
      await db.rawInsert('INSERT INTO proof VALUES(?)', ['한글\n닫힘']);
      await expectLater(
        DatabaseFiles.remove(tree, recursive: true),
        throwsA(anything),
      );
      expect(await db.rawQuery('SELECT * FROM proof'), [
        {'value': '한글\n닫힘'},
      ]);
    } finally {
      await db.close();
    }
    await DatabaseFiles.remove(tree, recursive: true);
    expect(await tree.exists(), isFalse);
    await DatabaseFiles.remove(tree, recursive: true);
  });

  testWidgets(
    'iOS bundled owner helper opens real DB and exchanges after close ACK',
    (tester) async {
      await BundledSqlite.initialize();
      final support = await getApplicationSupportDirectory();
      final root = await support.createTemp('real-sqlite-owner-');
      final path = '${root.path}/contract.db';
      final oldDrain = DatabaseStorage.onDrain;
      Database? db;
      try {
        db = await openAppDatabase(
          path,
          version: 1,
          singleInstance: false,
          onConfigure: (db) async {
            await db.rawQuery('PRAGMA journal_mode=WAL');
          },
          onCreate: (db, _) async {
            await db.execute(
              'CREATE TABLE proof(id INTEGER PRIMARY KEY, value TEXT, empty TEXT, amount REAL)',
            );
          },
        );
        for (final setting in {
          'synchronous': 2,
          'fullfsync': 1,
          'checkpoint_fullfsync': 1,
        }.entries) {
          expect(
            (await db.rawQuery('PRAGMA ${setting.key}')).single.values.single,
            setting.value,
          );
        }
        await db.transaction((txn) async {
          await txn.rawInsert('INSERT INTO proof VALUES(?,?,?,?)', [
            1,
            '한글\n무손실',
            '',
            12.5,
          ]);
          await txn.rawInsert('INSERT INTO proof VALUES(?,?,?,?)', [
            2,
            null,
            '',
            null,
          ]);
        });
        expect(
          (await PlateGroupSql.selectAsync(
            path,
            'SELECT * FROM proof ORDER BY id',
          )).length,
          2,
        );
        final expected = await db.rawQuery('SELECT * FROM proof ORDER BY id');
        await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
        DatabaseStorage.onDrain = (family) async {
          if (family.endsWith('/contract.db')) {
            await db?.close();
            db = null;
          } else {
            await oldDrain?.call(family);
          }
        };
        await DatabaseStorage.withExchange(path, () async {
          expect(
            db,
            isNull,
            reason: 'exchange waits for actual helper SQLite close',
          );
          final borrowed = await openAppDatabase(
            path,
            readOnly: true,
            singleInstance: false,
          );
          try {
            expect(
              await borrowed.rawQuery('SELECT * FROM proof ORDER BY id'),
              expected,
            );
          } finally {
            await borrowed.close();
          }
          // Match the product export contract: live WAL is preserved until a
          // writable, closed export connection explicitly selects DELETE.
          final export = await openAppDatabase(path, singleInstance: false);
          try {
            await export.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
            expect(
              (await export.rawQuery(
                'PRAGMA journal_mode=DELETE',
              )).single.values.single,
              'delete',
            );
          } finally {
            await export.close();
          }
          await DatabaseFiles.requireCheckpointedClosed(path);
          final copy = File('$path.snapshot');
          await DatabaseFiles.copy(File(path), copy);
          expect(
            await DatabaseFiles.hash(copy),
            await DatabaseFiles.hash(File(path)),
          );
          final inputRoot = await Directory.systemTemp.createTemp(
            'cross-root-product-',
          );
          try {
            final input = File('${inputRoot.path}/immutable-source');
            await input.writeAsBytes([0, 255, 13, 10, ...'한글'.codeUnits]);
            final cross = File('$path.cross-root');
            await DatabaseFiles.copy(input, cross);
            expect(
              await DatabaseFiles.hash(cross),
              await DatabaseFiles.hash(input),
            );
            expect(await cross.readAsBytes(), await input.readAsBytes());
          } finally {
            await inputRoot.delete(recursive: true);
          }
        });
        db = await openAppDatabase(path, singleInstance: false);
        expect(await db!.rawQuery('SELECT * FROM proof ORDER BY id'), expected);
        await db!.close();
        db = null;
        final blocked = '${root.path}/blocked.db';
        final soleCopy = File(
          '$blocked.exchange-good-00000000-0000-4000-8000-000000000001.db',
        );
        await soleCopy.writeAsString('sole recovery copy preserved');
        await expectLater(
          openAppDatabase(blocked, singleInstance: false),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'reason',
              'database_first_creation_unproven',
            ),
          ),
        );
        expect(await File(blocked).exists(), false);
        expect(await soleCopy.readAsString(), 'sole recovery copy preserved');
      } finally {
        DatabaseStorage.onDrain = oldDrain;
        await db?.close();
        await root.delete(recursive: true);
      }
    },
  );
  testWidgets('private checked writes, stream validation and DB-aware GC', (
    tester,
  ) async {
    await BundledSqlite.initialize();
    final temp = await getTemporaryDirectory();
    final tree = await PrivateFiles.createTemp(temp, 'private-product-');
    final target = File('${tree.path}/nested/data.json');
    try {
      await PrivateFiles.writeText(target, '{"한글":"첫 값"}');
      await PrivateFiles.writeText(target, '{"한글":"새 값"}');
      expect(
        await DatabaseFiles.readBytes(target),
        utf8.encode('{"한글":"새 값"}'),
      );
      await PrivateFiles.withActivity(tree, () async {
        expect(
          await PrivateFiles.removeIfInactive(tree, recursive: true),
          isFalse,
        );
      });
      expect(
        await PrivateFiles.removeIfInactive(tree, recursive: true),
        isFalse,
        reason: 'a live owned staging tree is never generic GC',
      );
      final snapshot = await DatabaseFiles.temporary('stream-db-source-');
      try {
        final db = await openAppDatabase(
          '${snapshot.path}/source.db',
          singleInstance: false,
        );
        await db.execute('CREATE TABLE proof(value TEXT)');
        await db.rawInsert('INSERT INTO proof VALUES(?)', ['한글\nNULL과 빈 값']);
        await db.close();
        final bytes = await DatabaseFiles.readBytes(
          File('${snapshot.path}/source.db'),
        );
        var validated = false;
        final output = File('${tree.path}/download.bin');
        final count = await PrivateFiles.writeStream(
          output,
          Stream.fromIterable([bytes.sublist(0, 100), bytes.sublist(100)]),
          validate: (stage, length) async {
            final read = await openAppDatabase(
              stage.path,
              readOnly: true,
              singleInstance: false,
            );
            try {
              expect(await read.rawQuery('SELECT * FROM proof'), [
                {'value': '한글\nNULL과 빈 값'},
              ]);
              await expectLater(
                PrivateFiles.remove(stage.parent, recursive: true),
                throwsA(anything),
              );
            } finally {
              await read.close();
            }
            validated = true;
          },
        );
        expect(validated, isTrue);
        expect(count, bytes.length);
        expect(await DatabaseFiles.readBytes(output), bytes);
        final unknown = await temp.createTemp('unknown-sqlite-gc-');
        await File(
          '${unknown.path}/content.part',
        ).writeAsBytes(bytes, flush: true);
        // A generic sweep refuses SQLite magic even when no connection is open.
        expect(
          await PrivateFiles.removeIfInactive(unknown, recursive: true),
          isFalse,
        );
        expect(
          await File('${unknown.path}/content.part').length(),
          bytes.length,
        );
        await unknown.delete(recursive: true);
      } finally {
        await DatabaseFiles.remove(snapshot, recursive: true);
      }
      final empty = await PrivateFiles.ensureDirectory(
        Directory('${tree.path}/empty'),
      );
      await PrivateFiles.remove(empty);
      expect(await empty.exists(), isFalse);
      await expectLater(PrivateFiles.remove(target.parent), throwsA(anything));
      expect(await target.exists(), isTrue);
    } finally {
      await PrivateFiles.remove(tree, recursive: true);
    }
    expect(await tree.exists(), isFalse);
  });
  testWidgets(
    'ATTACH owns the evaluated child path until actual DETACH close',
    (tester) async {
      await BundledSqlite.initialize();
      final main = await DatabaseFiles.temporary('attach-main-');
      final child = await DatabaseFiles.temporary('attach-child-');
      final db = await openAppDatabase(
        '${main.path}/main.db',
        singleInstance: false,
      );
      try {
        await db.execute('ATTACH DATABASE ? AS child', [
          '${child.path}/projection.db',
        ]);
        await db.execute('CREATE TABLE child.proof(value TEXT)');
        await db.rawInsert('INSERT INTO child.proof VALUES(?)', ['한글\nATTACH']);
        await expectLater(
          DatabaseFiles.remove(child, recursive: true),
          throwsA(anything),
        );
        expect(await db.rawQuery('SELECT * FROM child.proof'), [
          {'value': '한글\nATTACH'},
        ]);
        await db.execute('DETACH DATABASE child');
        // The main connection is still open. Only the actual attached family
        // close can authorize this child cleanup.
        await DatabaseFiles.remove(child, recursive: true);
        expect(await child.exists(), isFalse);
        await expectLater(
          db.execute('ATTACH DATABASE ? AS forbidden', ['/etc/passwd']),
          throwsA(anything),
        );
        expect((await db.rawQuery('PRAGMA database_list')).length, 1);
        expect(
          (await db.rawQuery('PRAGMA integrity_check')).single.values.single,
          'ok',
        );
      } finally {
        await db.close();
        await DatabaseFiles.remove(child, recursive: true);
        await DatabaseFiles.remove(main, recursive: true);
      }
    },
  );
  testWidgets('a drain with no connection never closes a later fresh DB', (
    tester,
  ) async {
    await BundledSqlite.initialize();
    final tree = await DatabaseFiles.temporary('empty-drain-');
    final path = '${tree.path}/fresh.db';
    final previous = DatabaseStorage.onDrain;
    var called = 0;
    DatabaseStorage.onDrain = (family) async {
      if (family == path) called++;
    };
    try {
      await DatabaseStorage.withExchange(path, () async {});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        called,
        0,
        reason: 'the drain itself is not a connection to close',
      );
      final db = await openAppDatabase(path, singleInstance: false);
      try {
        await db.execute('CREATE TABLE proof(value TEXT)');
        await expectLater(
          DatabaseFiles.requireStandaloneFile(path),
          throwsA(anything),
        );
      } finally {
        await db.close();
      }
      await DatabaseFiles.requireStandaloneFile(path);
    } finally {
      DatabaseStorage.onDrain = previous;
      await DatabaseFiles.remove(tree, recursive: true);
    }
  });
  testWidgets('SQL target preflight exports no file mutation authority', (
    tester,
  ) async {
    await BundledSqlite.initialize();
    final root = await (await getApplicationSupportDirectory()).createTemp(
      'sql-preflight-',
    );
    final path = '${root.path}/new.db';
    try {
      await DatabaseFiles.validateTarget(path);
      await expectLater(
        DatabaseFiles.writeBytes(File(path), [1, 2, 3]),
        throwsStateError,
      );
      expect(await File(path).exists(), isFalse);
      final db = await openAppDatabase(path, singleInstance: false);
      await db.execute('CREATE TABLE proof(value TEXT)');
      await db.close();
      final alias = Link('${root.path}/alias.db');
      await alias.create(path);
      await expectLater(
        DatabaseFiles.validateTarget(alias.path),
        throwsA(anything),
      );
      await alias.delete();
    } finally {
      await root.delete(recursive: true);
    }
  });
  testWidgets(
    'archive SQL open checks its actual path and close waits for accepted queries',
    (tester) async {
      await BundledSqlite.initialize();
      final root = await DatabaseFiles.temporary('archive-open-');
      final base = '${root.path}/missing.db',
          archive = '$base.before_import.17.bak';
      try {
        final seed = await openAppDatabase(archive, singleInstance: false);
        await seed.execute('CREATE TABLE proof(value TEXT)');
        await seed.rawInsert('INSERT INTO proof VALUES(?)', ['한글\narchive']);
        await seed.close();
        expect(await File(base).exists(), isFalse);
        for (var i = 0; i < 10; i++) {
          final db = await openAppDatabase(
            archive,
            readOnly: true,
            singleInstance: false,
          );
          final pending = db.rawQuery('SELECT * FROM proof');
          final closing = db.close();
          expect(await pending, [
            {'value': '한글\narchive'},
          ]);
          await closing;
        }
        await expectLater(
          openAppDatabase(base, singleInstance: false),
          throwsStateError,
        );
        expect(await File(base).exists(), isFalse);
        expect(await File(archive).exists(), isTrue);
        final hash = await DatabaseFiles.hash(File(archive));
        await DatabaseFiles.writeBytes(
          File('$base.exchange.json'),
          utf8.encode('{unknown'),
        );
        await expectLater(
          openAppDatabase(archive, readOnly: true, singleInstance: false),
          throwsStateError,
        );
        expect(await DatabaseFiles.hash(File(archive)), hash);
        expect(await File(base).exists(), isFalse);
        await DatabaseFiles.remove(File('$base.exchange.json'));
      } finally {
        await DatabaseFiles.remove(root, recursive: true);
      }
    },
  );
}
