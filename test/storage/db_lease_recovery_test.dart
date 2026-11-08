import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/sqlite_connection.dart';
import 'package:safetyreport/services/file_storage.dart';

/// 2026-11-08 fold: the personal DB stayed unavailable in the running app until
/// the process was killed. A lease that can no longer be checked must still let
/// its SQLite handle close, or the handle and its lease stay for the whole
/// process and every later open is refused.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String path;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('db-lease-recovery-');
    path = '${root.path}/standalone_reports.db';
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test('a handle whose lease became invalid still closes and frees the database', () async {
    final db = await openAppDatabase(path);
    await db.execute('CREATE TABLE t(v INTEGER)');
    // The connection lock file is replaced under the open handle: its lease check now fails.
    final lock = File('$path.file-storage-connection.lock');
    await lock.delete();
    await lock.create();
    await expectLater(
      db.rawQuery('SELECT 1'),
      throwsA(isA<DatabaseStorageBusy>()),
      reason: 'SQL on an invalid lease is still refused',
    );
    await db.close();
    // The same process can open and replace the file again without a restart.
    expect(await DatabaseStorage.withExchange(path, () async => true), isTrue);
    final again = await openAppDatabase(path);
    expect(await again.rawQuery('SELECT COUNT(*) AS n FROM t'), [
      {'n': 0},
    ]);
    await again.close();
  });
}
