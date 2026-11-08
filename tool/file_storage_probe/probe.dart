// Test-only entry, injected into the owned staging build by prepare.py.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/bundled_sqlite.dart';
import 'package:safetyreport/services/database_snapshot.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:safetyreport/services/sqlite_connection.dart';
import 'package:sqflite/sqflite.dart';
import 'package:shared_preferences/shared_preferences.dart';

void require(bool ok, String reason) {
  if (!ok) throw StateError(reason);
}

class _Offline extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (_, _, _) =>
            Future.error(const SocketException('synthetic probe offline'));
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  require(
    (await PackageInfo.fromPlatform()).packageName ==
        'com.fentanest.mysafetyreport.v3stagingprobe',
    'probe package only',
  );
  HttpOverrides.global = _Offline();
  runApp(
    const MaterialApp(
      home: Scaffold(body: Text('File storage C5 synthetic probe')),
    ),
  );
  try {
    await probe();
  } catch (e, st) {
    debugPrint('FS_C5_DART_FAIL $e\n$st');
  }
}

Future<void> probe() async {
  await BundledSqlite.initialize();
  final root = await PrivateFiles.ensureDirectory(
    Directory(
      '${(await getApplicationSupportDirectory()).path}/file-storage-c5',
    ),
  );
  final ticket = File('${root.path}/ticket.json');
  final destination = '${await getDatabasesPath()}/standalone_reports_demo.db';
  final prepared = File('${root.path}/prepared.db');
  final store = await CommunityStore.open(path: '${root.path}/community.db');
  if (!await ticket.exists()) {
    final db = await openAppDatabase(destination);
    await db.execute('CREATE TABLE fixture(value TEXT)');
    await db.insert('fixture', {'value': '합성 자료 before'});
    await db.close();
    await copyReadOnlyDatabaseSnapshot(destination, prepared.path);
    final newer = await openAppDatabase(prepared.path, singleInstance: false);
    await newer.update('fixture', {'value': '합성 자료 after'});
    await newer.close();
    final attempt = await AccountRecoveryFiles.beginAttempt();
    await copyReadOnlyDatabaseSnapshot(destination, attempt.file.path);
    final publication = await AccountRecoveryFiles.publicationCopy(
      attempt.file,
    );
    await publication
        .close(); // A cancelled public choice cannot delete recovery.
    require(
      await attempt.file.exists(),
      'cancel preserves permanent account copy',
    );
    await attempt.close();
    final raw = File(
      '${root.path}/file-storage-c5-${DateTime.now().millisecondsSinceEpoch}.json',
    );
    await PrivateFiles.writeText(raw, '{"synthetic":true,"한글":"자료"}');
    final saved = await PublicFileStorage.publishBytes(
      raw.uri.pathSegments.last,
      await raw.readAsBytes(),
    );
    if (saved == null) {
      final prefs = await SharedPreferences.getInstance();
      require(
        prefs.getBool(ExportStorageAccess.pendingKey) == true,
        'automatic public failure persists unsaved notice',
      );
      debugPrint(
        'FS_C5_PUBLIC_DEFERRED Documents denied; unsaved notice persisted',
      );
    } else {
      require(
        saved.location.contains('Documents') && !saved.downloads,
        'public save never silently changes folder',
      );
      debugPrint('FS_C5_PUBLIC_SAVED ${saved.location} uri=${saved.uri}');
    }
    await PrivateFiles.writeText(
      ticket,
      jsonEncode({
        'recovery': attempt.file.path,
        'recoveryHash': await DatabaseFiles.hash(attempt.file),
        'oldHash': await DatabaseFiles.hash(File(destination)),
        'newHash': await DatabaseFiles.hash(prepared),
        'public': saved?.uri,
      }),
    );
    DatabaseFiles.faultForTest = (point, path) async {
      if (point == 'rename' && path == destination) {
        debugPrint(
          'FS_C5_DART_KILL_READY prepared journal, account copy, old DB intact',
        );
        await Completer<void>().future;
      }
    };
    await LocalDatabaseExchange.publish(
      destination: destination,
      prepared: prepared.path,
      reason: 'synthetic_c5',
      store: store,
      commit: () => DatabaseFiles.atomicPublish(prepared, File(destination)),
    );
    throw StateError('kill point must not return');
  }
  final data = jsonDecode(await ticket.readAsString()) as Map;
  await LocalDatabaseExchange.recover(destination, store: store);
  require(
    await DatabaseFiles.hash(File(destination)) == data['oldHash'],
    'crash rollback old DB bytes',
  );
  final recovery = File(data['recovery'] as String);
  require(
    await AccountRecoveryFiles.phasePath(recovery) == recovery.path,
    'private File path survives death',
  );
  require(
    await DatabaseFiles.hash(recovery) == data['recoveryHash'],
    'account recovery bytes',
  );
  final recovered = await openAppDatabase(
    recovery.path,
    singleInstance: false,
    readOnly: true,
  );
  require(
    (await recovered.query('fixture')).single['value'] == '합성 자료 before',
    'recovery SQLite row',
  );
  await recovered.close();
  // A failed rename must preserve the previous complete DB and undo material.
  DatabaseFiles.faultForTest = (point, path) {
    if (point == 'rename' && path == destination) {
      throw FileSystemException('synthetic rename failure');
    }
  };
  var failed = false;
  try {
    await LocalDatabaseExchange.publish(
      destination: destination,
      prepared: prepared.path,
      reason: 'synthetic_c5_failure',
      store: store,
      commit: () => DatabaseFiles.atomicPublish(prepared, File(destination)),
    );
  } catch (_) {
    failed = true;
  } finally {
    DatabaseFiles.faultForTest = null;
  }
  require(
    failed && await DatabaseFiles.hash(File(destination)) == data['oldHash'],
    'partial failure preserves DB',
  );
  await LocalDatabaseExchange.recover(destination, store: store);
  await LocalDatabaseExchange.publish(
    destination: destination,
    prepared: prepared.path,
    reason: 'synthetic_c5_restore',
    store: store,
    commit: () => DatabaseFiles.atomicPublish(prepared, File(destination)),
  );
  require(
    await DatabaseFiles.hash(File(destination)) == data['newHash'],
    'successful restore bytes',
  );
  final restored = await openAppDatabase(destination);
  require(
    (await restored.query('fixture')).single['value'] == '합성 자료 after',
    'restored SQLite row',
  );
  await restored.close();
  final next = await AccountRecoveryFiles.beginAttempt();
  require(
    !await recovery.exists(),
    'new account attempt removes prior marked unused copy',
  );
  await copyReadOnlyDatabaseSnapshot(destination, next.file.path);
  await next.close();
  await AccountRecoveryFiles.removeCompleted(next.file);
  require(!await next.file.exists(), 'completed account copy cleaned');
  await CommunityStore.closeForTest(store.path);
  debugPrint(
    'FS_C5_DART_PASS raw public snapshot rollback restore account-copy crash-resume',
  );
}
