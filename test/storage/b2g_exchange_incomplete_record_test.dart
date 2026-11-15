// B2 device step (S20, s20-b6/24-restore-interrupted-0.5s): an engine ended while the exchange journal's FIRST
// record was being written (DatabaseFiles.writeJournal: "<journal>.tmp" written, flushed, then renamed). It left
// an empty "<journal>.tmp", no journal and the untouched DB. The recovery read that empty record as an unknown
// one and failed closed every time: the handed-over exchange stayed held and the app could not open its DB.
//
// Publication waits for that first record before it changes anything (dataset, file), so an incomplete first
// record means nothing was published: it is dropped and the DB and dataset are left as they are. A complete
// record of an unknown format still fails closed.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late CommunityStore store;
  late String path;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('b2g-incomplete-');
    path = '${root.path}/standalone_reports.db';
    final db = await databaseFactoryFfi.openDatabase(path);
    await db.execute('CREATE TABLE t(v)');
    await db.insert('t', {'v': 1});
    await db.close();
    // What publish had done before its first record: the backup copy of the previous file.
    await File(path).copy('$path.exchange-good-op.db');
    store = await CommunityStore.open(scopeRoot: '${'${root.path}/community.db'}.scope', 
      path: '${root.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('local_dataset_id', 'old-dataset');
    await store.setMeta('dataset_history', '[]');
  });

  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await root.delete(recursive: true);
  });

  String sha(String p) => sha256.convert(File(p).readAsBytesSync()).toString();

  for (final c in [
    (name: 'empty', content: ''),
    (
      name: 'cut short',
      content: '{"format_version":1,"operation_id":"op","sta',
    ),
  ]) {
    test(
      'a first record left ${c.name} (no journal yet) is dropped; the DB and the dataset stay',
      () async {
        final before = sha(path);
        File('$path.exchange.json.tmp').writeAsStringSync(c.content);
        await LocalDatabaseExchange.recover(path, store: store);
        expect(File('$path.exchange.json.tmp').existsSync(), isFalse);
        expect(File('$path.exchange.json').existsSync(), isFalse);
        expect(sha(path), before);
        expect(await store.localDatasetId(), 'old-dataset');
        expect(await store.meta('dataset_history'), '[]');
        // The DB opens and reads as before.
        final db = await databaseFactoryFfi.openDatabase(path);
        expect(await db.rawQuery('SELECT v FROM t'), [
          {'v': 1},
        ]);
        await db.close();
      },
    );
  }

  test(
    'a complete first record of an unknown format still fails closed and is kept',
    () async {
      File(
        '$path.exchange.json.tmp',
      ).writeAsStringSync(jsonEncode({'format_version': 999}));
      await expectLater(
        LocalDatabaseExchange.recover(path, store: store),
        throwsFormatException,
      );
      expect(File('$path.exchange.json.tmp').existsSync(), isTrue);
    },
  );

  test(
    'a cut-short committed journal still fails closed (only the never-committed first record is dropped)',
    () async {
      File(
        '$path.exchange.json',
      ).writeAsStringSync('{"format_version":1,"stage":"pub');
      await expectLater(
        LocalDatabaseExchange.recover(path, store: store),
        throwsFormatException,
      );
      expect(File('$path.exchange.json').existsSync(), isTrue);
    },
  );
}
