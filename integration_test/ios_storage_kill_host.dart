// Dedicated external-simctl target. The ordinary product never imports this.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/bundled_sqlite.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

// dart:io's iOS environment map omits host-injected simulator variables.
// Read only this dedicated test's native launch configuration via libc.
String? testEnvironment(String name) {
  final getenv = DynamicLibrary.process()
      .lookupFunction<
        Pointer<Utf8> Function(Pointer<Utf8>),
        Pointer<Utf8> Function(Pointer<Utf8>)
      >('getenv');
  final key = name.toNativeUtf8();
  try {
    final value = getenv(key);
    return value == nullptr ? null : value.toDartString();
  } finally {
    malloc.free(key);
  }
}

void require(bool value, String message) {
  if (!value) throw StateError(message);
}

Future<void> jsonFile(File file, Object value) =>
    PrivateFiles.writeText(file, jsonEncode(value));
Future<Map<String, dynamic>> readJson(File file) async =>
    (jsonDecode(utf8.decode(await DatabaseFiles.readBytes(file))) as Map)
        .cast<String, dynamic>();
Future<void> freeze(File marker, String phase) async {
  await jsonFile(marker, {'phase': phase, 'native': false});
  await Completer<void>().future; // only the external real SIGKILL ends this
}

Future<List<Map<String, Object?>>> rows(Database db) async => [
  for (final row in await db.rawQuery('SELECT * FROM proof ORDER BY id'))
    {
      for (final e in row.entries)
        e.key: e.value is List<int>
            ? {
                'blob_sha256': sha256.convert(e.value as List<int>).toString(),
                'length': (e.value as List<int>).length,
              }
            : e.value,
    },
];
Future<List<Map<String, Object?>>> seed(String path, String label) async {
  final db = await openAppDatabase(
    path,
    singleInstance: false,
    onConfigure: (db) async {
      await db.rawQuery('PRAGMA journal_mode=DELETE');
    },
  );
  try {
    await db.execute(
      'CREATE TABLE proof(id INTEGER PRIMARY KEY,note TEXT,empty_value TEXT,amount REAL,occurred TEXT,payload BLOB)',
    );
    final bytes = Uint8List.fromList(
      List.generate(
        1024 * 1024 + 7,
        (i) => (i * 31 + (label == 'old' ? 7 : 19)) & 255,
      ),
    );
    await db.rawInsert('INSERT INTO proof VALUES(?,?,?,?,?,?)', [
      1,
      '$label 한글\n줄바꿈',
      '',
      12.5,
      '2026-11-12T01:02:03.004Z',
      bytes,
    ]);
    await db.rawInsert('INSERT INTO proof VALUES(?,?,?,?,?,?)', [
      2,
      null,
      null,
      null,
      '',
      Uint8List.fromList([0, 255, 0, 13, 10]),
    ]);
    await db.rawInsert('INSERT INTO proof VALUES(?,?,?,?,?,?)', [
      3,
      '',
      '',
      0,
      null,
      null,
    ]);
    final result = await rows(db);
    require(
      result[0]['empty_value'] == '' &&
          result[1]['note'] == null &&
          result[2]['note'] == '',
      'fixture NULL/empty distinction',
    );
    return result;
  } finally {
    await db.close();
  }
}

final class CrashStore implements CommunityStore {
  CrashStore(this.real, this.phase, this.marker);
  final CommunityStore real;
  final String phase;
  final File marker;
  @override
  Database get db => real.db;
  @override
  String get path => real.path;
  @override
  Future<String?> meta(String key, [DatabaseExecutor? ex]) =>
      real.meta(key, ex);
  @override
  Future<void> setMeta(String key, String value, [DatabaseExecutor? ex]) =>
      real.setMeta(key, value, ex);
  @override
  Future<String> localDatasetId([DatabaseExecutor? ex]) =>
      real.localDatasetId(ex);
  @override
  Future<void> deactivateContext(
    String reason, {
    DatabaseExecutor? executor,
    bool preserveUnshared = false,
  }) async {
    await real.deactivateContext(
      reason,
      executor: executor,
      preserveUnshared: preserveUnshared,
    );
    if (phase == 'deactivated') await freeze(marker, phase);
  }

  @override
  Future<String> rotateDataset(
    String reason, {
    String? newDatasetId,
    Transaction? executor,
    Future<void> Function(Transaction tx, String? oldId, String newId)?
    onRotate,
  }) async {
    final value = await real.rotateDataset(
      reason,
      newDatasetId: newDatasetId,
      executor: executor,
      onRotate: onRotate,
    );
    if (phase == 'metadata_after') await freeze(marker, phase);
    return value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('unused test-store operation');
}

void observePausedFDs(Directory root, File gate) {
  final library = testEnvironment('IOS_S1_TEST_DYLIB');
  require(library != null, 'independent simulator observer required');
  final lib = DynamicLibrary.open(library!);
  final inode = lib
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Uint64>, Pointer<Uint64>),
        int Function(Pointer<Utf8>, Pointer<Uint64>, Pointer<Uint64>)
      >('sr_test_file_inode');
  final classes = lib
      .lookupFunction<
        Int32 Function(Uint64, Uint64, Pointer<Uint64>, Pointer<Uint64>),
        int Function(int, int, Pointer<Uint64>, Pointer<Uint64>)
      >('sr_test_inode_classes');
  Timer.periodic(const Duration(milliseconds: 100), (timer) {
    if (!gate.existsSync()) return;
    timer.cancel();
    final device = calloc<Uint64>(),
        number = calloc<Uint64>(),
        count = calloc<Uint64>(),
        bad = calloc<Uint64>();
    final entries = <String, Object?>{};
    var total = 0, invalid = 0;
    try {
      for (final name in [
        'target.db',
        'target.db.file-storage-part',
        'target.db.exchange.json.tmp',
        'prepared.db',
        'community.db',
        'community.db-wal',
        'community.db-shm',
      ]) {
        final path = '${root.path}/$name'.toNativeUtf8();
        try {
          final error = inode(path, device, number);
          if (error == 2) continue;
          require(error == 0, 'independent inode:$error');
          require(
            classes(device.value, number.value, count, bad) == 0,
            'complete independent FD scan',
          );
          entries[name] = {'fds': count.value, 'bad_protection': bad.value};
          total += count.value;
          invalid += bad.value;
        } finally {
          calloc.free(path);
        }
      }
      // Test observation/status IO never mutates a database or a core receipt.
      File('${root.path}/fd-observation.json').writeAsStringSync(
        jsonEncode({
          'independent': true,
          'total': total,
          'bad_protection': invalid,
          'files': entries,
        }),
        flush: true,
      );
    } finally {
      calloc.free(device);
      calloc.free(number);
      calloc.free(count);
      calloc.free(bad);
    }
  });
}

Future<void> runFixture(Directory root, String command, String phase) async {
  final target = '${root.path}/target.db',
      prepared = '${root.path}/prepared.db';
  final control = File('${root.path}/harness-state.json'),
      gate = File('${root.path}/gate.json');
  final result = File('${root.path}/result.json');
  try {
    if (command == 'prepare') {
      require(
        !await File(target).exists() && !await control.exists(),
        'fresh fixture only',
      );
      final oldRows = await seed(target, 'old'),
          newRows = await seed(prepared, 'new');
      final store = await CommunityStore.open(
        path: '${root.path}/community.db',
      );
      await store.setMeta('local_dataset_id', 'old-dataset');
      await store.setMeta('dataset_history', '[]');
      await CommunityStore.closeForTest(store.path);
      await jsonFile(control, {
        'old_hash': await DatabaseFiles.hash(File(target)),
        'new_hash': await DatabaseFiles.hash(File(prepared)),
        'old_rows': oldRows,
        'new_rows': newRows,
      });
      await jsonFile(result, {'command': command, 'ok': true});
      return;
    }
    final state = await readJson(control);
    final store = await CommunityStore.open(path: '${root.path}/community.db');
    if (command == 'publish') {
      observePausedFDs(root, gate);
      if (phase == 'drain_close_before' || phase == 'drain_close_after') {
        final live = await openAppDatabase(target, singleInstance: false);
        await live.rawQuery('SELECT * FROM proof');
        DatabaseStorage.onDrain = (path) async {
          require(
            path == (await DatabaseStorage.resolve(target)).path,
            'target drain only',
          );
          if (phase == 'drain_close_before') await freeze(gate, phase);
          await live.close();
          if (phase == 'drain_close_after') await freeze(gate, phase);
        };
      }

      if ([
        'rename_before',
        'rename_after',
        'parent_sync_before',
        'parent_sync_after',
      ].contains(phase)) {
        final library = testEnvironment('IOS_S1_TEST_DYLIB');
        require(library != null, 'simulator fault dylib missing');
        final lib = DynamicLibrary.open(library!);
        final p = phase.toNativeUtf8(),
            t = target.toNativeUtf8(),
            m = gate.path.toNativeUtf8();
        try {
          final error = lib
              .lookupFunction<
                Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>),
                int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)
              >('sr_test_fault_arm')(p, t, m);
          require(error == 0, 'native fault arm:$error');
        } finally {
          calloc.free(p);
          calloc.free(t);
          calloc.free(m);
        }
      }
      DatabaseFiles.faultForTest = (point, path) async {
        if (point == 'journal_committed' && path == '$target.exchange.json') {
          final record = await readJson(File(path));
          state['next_dataset'] = record['next_dataset'];
          await jsonFile(control, state);
          if (record['stage'] == phase) await freeze(gate, phase);
        }
        if ((phase == 'copy_chunk' || phase == 'file_sync') &&
            point == phase &&
            path == target) {
          await freeze(gate, phase);
        }
        if (phase == 'journal_sync' &&
            point == phase &&
            path == '$target.exchange.json') {
          await freeze(gate, phase);
        }
        if (phase == 'cleanup_backup' &&
            point == 'remove' &&
            path.contains('/target.db.exchange-good-')) {
          await freeze(gate, phase);
        }
        if (phase == 'cleanup_journal' &&
            point == 'remove' &&
            path == '$target.exchange.json') {
          await freeze(gate, phase);
        }
      };
      await LocalDatabaseExchange.publish(
        destination: target,
        prepared: prepared,
        reason: 'ios_s1_actual_kill',
        store: CrashStore(store, phase, gate),
        commit: () => DatabaseFiles.copy(File(prepared), File(target)),
      );
      throw StateError('fault boundary was not reached:$phase');
    }
    require(command == 'recover', 'unknown command');
    // Capture the next dataset from a complete pending record before recovery.
    for (final suffix in ['.exchange.json', '.exchange.json.tmp']) {
      if (await File(target + suffix).exists()) {
        final record = await readJson(File(target + suffix));
        state['next_dataset'] = record['next_dataset'];
        break;
      }
    }
    await LocalDatabaseExchange.recover(target, store: store);
    final hash = await DatabaseFiles.hash(File(target));
    final winner = hash == state['old_hash']
        ? 'old'
        : hash == state['new_hash']
        ? 'new'
        : 'mixed';
    require(winner != 'mixed', 'only exact complete old/new bytes allowed');
    final dataset = await store.localDatasetId();
    require(
      dataset == (winner == 'old' ? 'old-dataset' : state['next_dataset']),
      'file/dataset must have the same winner',
    );
    final db = await openAppDatabase(
      target,
      readOnly: true,
      singleInstance: false,
    );
    try {
      require(
        (await db.rawQuery('PRAGMA integrity_check')).single.values.single ==
            'ok',
        'SQLite integrity',
      );
      require(
        jsonEncode(await rows(db)) == jsonEncode(state['${winner}_rows']),
        'all columns and values preserved',
      );
    } finally {
      await db.close();
    }
    await LocalDatabaseExchange.recover(target, store: store);
    require(
      await DatabaseFiles.hash(File(target)) == hash,
      'idempotent file recovery',
    );
    require(
      await store.localDatasetId() == dataset,
      'idempotent dataset recovery',
    );
    require(
      await DatabaseFiles.hash(File(prepared)) == state['new_hash'],
      'immutable source preserved',
    );
    require(
      !await File('$target.exchange.json').exists() &&
          !await File('$target.exchange.json.tmp').exists(),
      'known recovery journal retired',
    );
    await CommunityStore.closeForTest(store.path);
    await jsonFile(result, {
      'command': command,
      'phase': phase,
      'ok': true,
      'winner': winner,
      'dataset': dataset,
      'integrity': 'ok',
      'all_columns': true,
      'idempotent': true,
      'source_preserved': true,
    });
  } catch (error, stack) {
    await jsonFile(result, {
      'command': command,
      'phase': phase,
      'ok': false,
      'error': '$error',
      'stack': '$stack',
    });
    rethrow;
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('IOS-S1 process-kill fixture'))),
    ),
  );
  await BundledSqlite.initialize();
  final command = testEnvironment('IOS_S1_KILL_COMMAND') ?? '',
      phase = testEnvironment('IOS_S1_KILL_PHASE') ?? '',
      caseId = testEnvironment('IOS_S1_KILL_CASE') ?? '';
  require(RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(caseId), 'fixture case id');
  final support = await getApplicationSupportDirectory();
  final path = '${support.path}/ios-s1-kill/$caseId';
  if (command != 'prepare') {
    require(await Directory(path).exists(), 'existing fixture required');
  }
  final root = await PrivateFiles.ensureDirectory(Directory(path));
  await runFixture(root, command, phase);
  // The host must not unlink a result merely because its bytes became visible:
  // checked writeBytes still has fsync/matches/parent-sync work to finish.
  await File('${root.path}/$command.done').writeAsString(
    jsonEncode({'command': command, 'completed': true}),
    flush: true,
  );
}
