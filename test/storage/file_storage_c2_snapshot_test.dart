import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/database_snapshot.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'legacy consistent-copy preserves hidden rowid and sqlite statistics',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = await Directory.systemTemp.createTemp('c2-copy-');
      try {
        final source = '${dir.path}/source.db';
        final target = '${dir.path}/copy.db';
        final db = await databaseFactory.openDatabase(source);
        await db.execute('CREATE TABLE t(name TEXT,value BLOB)');
        await db.execute(
          "INSERT INTO t(rowid,name,value) VALUES(8,'한글',X'00FF'),(23,'',NULL)",
        );
        await db.execute('CREATE INDEX by_name ON t(name)');
        await db.execute('ANALYZE');
        final rows = await db.rawQuery('SELECT rowid,* FROM t ORDER BY rowid');
        final stats = await db.query('sqlite_stat1');
        await db.close();
        await LocalDbService.copyDatabaseConsistent(source, target);
        final copy = await databaseFactory.openDatabase(target);
        try {
          expect(
            await copy.rawQuery('SELECT rowid,* FROM t ORDER BY rowid'),
            rows,
          );
          expect(await copy.query('sqlite_stat1'), stats);
        } finally {
          await copy.close();
        }
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );
  test(
    'unreadable hidden rowid is rejected and incomplete output is removed',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = await Directory.systemTemp.createTemp('c2-shadowed-rowid-');
      try {
        final source = '${dir.path}/source.db';
        final target = '${dir.path}/copy.db';
        final db = await databaseFactory.openDatabase(source);
        await db.execute('CREATE TABLE t(rowid TEXT,_rowid_ TEXT,oid TEXT)');
        await db.execute("INSERT INTO t VALUES('a','b','c')");
        await db.close();
        await expectLater(
          copyReadOnlyDatabaseSnapshot(source, target),
          throwsA(isA<FormatException>()),
        );
        expect(await File(target).exists(), isFalse);
        final original = await databaseFactory.openDatabase(source);
        try {
          expect(await original.rawQuery('SELECT * FROM t'), [
            {'rowid': 'a', '_rowid_': 'b', 'oid': 'c'},
          ]);
        } finally {
          await original.close();
        }
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );
}
