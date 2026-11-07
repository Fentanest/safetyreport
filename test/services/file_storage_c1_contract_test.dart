import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/database_snapshot.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => '${root.path}/files';
  @override
  Future<String?> getTemporaryPath() async => '${root.path}/cache';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late PathProviderPlatform paths;
  setUp(() async {
    root = Directory.systemTemp.createTempSync('file-c1-');
    paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath('${root.path}/db');
  });
  tearDown(() {
    ExportStorageAccess.androidForTest = null;
    PathProviderPlatform.instance = paths;
    root.deleteSync(recursive: true);
  });
  test(
    'private account File survives public cache failure/cleanup and old v1 File reader',
    () async {
      final permanent = await AccountRecoveryFiles.reserve();
      expect(permanent.existsSync(), isFalse);
      await PrivateFiles.writeBytes(permanent, [0, 1, 2, 255]);
      final path = await AccountRecoveryFiles.phasePath(permanent);
      final oldPhase = {'v': 1, 'backup': path};
      expect(await File(oldPhase['backup']! as String).readAsBytes(), [
        0,
        1,
        2,
        255,
      ]);
      final copy = await AccountRecoveryFiles.publicationCopy(permanent);
      expect(copy.file.path, contains('/cache/'));
      expect(copy.file.readAsBytesSync(), permanent.readAsBytesSync());
      // Simulates public failure/cancel: only disposable cache is closed.
      await copy.close();
      expect(copy.file.existsSync(), isFalse);
      expect(permanent.existsSync(), isTrue);
      final publicOld = File('${root.path}/old-public.db')
        ..writeAsStringSync('old phase');
      expect(
        File(
          ({'v': 1, 'backup': publicOld.path})['backup']! as String,
        ).existsSync(),
        isTrue,
      );
      await expectLater(
        AccountRecoveryFiles.phasePath(publicOld),
        throwsStateError,
      );
    },
  );
  test(
    'ticket compares every stable scope and all personal data; a fresh lease is not a scope key',
    () async {
      final scope = {
        for (final key in AccountChangePreparation.requiredScope)
          key: 'stable-$key',
      };
      final ticket = AccountChangePreparation(
        scope,
        'a' * 64,
        '${root.path}/backup.db',
      );
      expect(ticket.matches(Map.of(scope), 'a' * 64), isTrue);
      for (final key in scope.keys) {
        expect(
          ticket.matches({...scope, key: 'changed'}, 'a' * 64),
          isFalse,
          reason: key,
        );
      }
      expect(ticket.matches(scope, 'b' * 64), isFalse);
      expect(() => ticket.scope['owner'] = 'mutated', throwsUnsupportedError);
    },
  );
  test(
    'automatic removal guidance is queued once across repeated synchronizations',
    () async {
      final file = await PrivateFiles.writeBytes(
        File('${root.path}/cache/input.csv'),
        [1, 2, 3],
      );
      ExportStorageAccess.androidForTest = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(ExportStorageAccess.channel, (
        call,
      ) async {
        if (call.method == 'getAndroidSdkInt') return 33;
        throw PlatformException(code: 'AUTO_EXPORT_REQUIRES_REMOVAL');
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          ExportStorageAccess.channel,
          null,
        ),
      );
      final before = ExportStorageAccess.noticeEpoch.value;
      for (var sync = 0; sync < 5; sync++) {
        expect(
          await PublicFileStorage.publish(
            file,
            subdirectory: 'sunwi',
            replaceOwnedAutomatic: true,
          ),
          isNull,
        );
      }
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(ExportStorageAccess.automaticPendingKey), isTrue);
      expect(prefs.getBool(ExportStorageAccess.automaticSeenKey), isTrue);
      expect(prefs.getBool(ExportStorageAccess.pendingKey), isNot(true));
      expect(ExportStorageAccess.noticeEpoch.value, before + 1);
      expect(ExportStorageAccess.automaticMessage, contains('파일을 지우면 다시 저장돼요'));
    },
  );
  testWidgets(
    'one-time automatic guidance is displayed once after concurrent failures',
    (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      late BuildContext screen;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                screen = context;
                return const Text('ready');
              },
            ),
          ),
        ),
      );
      final before = ExportStorageAccess.noticeEpoch.value;
      await Future.wait(
        List.generate(4, (_) => ExportStorageAccess.automaticUnavailableOnce()),
      );
      expect(ExportStorageAccess.noticeEpoch.value, before + 1);
      await ExportStorageAccess.showPendingNotice(screen);
      await tester.pump();
      expect(find.text(ExportStorageAccess.automaticMessage), findsOneWidget);
      ScaffoldMessenger.of(screen).hideCurrentSnackBar();
      await tester.pumpAndSettle();
      await ExportStorageAccess.automaticUnavailableOnce();
      await ExportStorageAccess.showPendingNotice(screen);
      await tester.pump();
      expect(find.text(ExportStorageAccess.automaticMessage), findsNothing);
    },
  );
  Future<String> fingerprint(Database db) => DatabaseFingerprint.capture(
    (body) => db.transaction((tx) => body(tx.rawQuery), exclusive: false),
  );
  test(
    'whole SQLite logical fingerprint fixes types NULL rowid sequence schema and WAL snapshot',
    () async {
      final db = await databaseFactory.openDatabase(
        '${root.path}/db/personal.db',
      );
      addTearDown(db.close);
      await db.execute('PRAGMA journal_mode=WAL');
      await db.execute('PRAGMA user_version=7');
      await db.execute(
        'CREATE TABLE reports(id INTEGER PRIMARY KEY AUTOINCREMENT,i INTEGER,r REAL,t TEXT,b BLOB,n TEXT)',
      );
      await db.insert('reports', {
        'id': 9,
        'i': 9007199254740991,
        'r': 1.25,
        't': '한글\n"quoted"',
        'b': Uint8List.fromList([0, 255, 1]),
        'n': null,
      });
      await db.execute(
        'CREATE TABLE keys(a TEXT,b INTEGER,PRIMARY KEY(a,b)) WITHOUT ROWID',
      );
      await db.insert('keys', {'a': 'x', 'b': 2});
      await db.execute('CREATE INDEX report_text ON reports(t)');
      await db.execute('CREATE VIEW texts AS SELECT t FROM reports');
      await db.execute(
        'CREATE TRIGGER report_trigger AFTER INSERT ON reports BEGIN UPDATE reports SET t=t WHERE id=NEW.id; END',
      );
      final first = await fingerprint(db);
      expect(await fingerprint(db), first);
      final other = await databaseFactory.openDatabase(
        db.path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      addTearDown(other.close);
      final reader = await databaseFactory.openDatabase(
        db.path,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      addTearDown(reader.close);
      await SqliteReadSnapshot.run(
        execute: reader.execute,
        read: reader.rawQuery,
        body: (read) async {
          final before = await DatabaseFingerprint.capture(
            (body) => body(read),
          );
          await other.insert('reports', {
            'i': 1,
            'r': 2.0,
            't': 'WAL committed',
            'b': Uint8List(0),
            'n': '',
          });
          final output = await AccountRecoveryFiles.reserve();
          await copyReadOnlyDatabaseSnapshot(
            reader.path,
            output.path,
            sourceSnapshot: reader,
          );
          final copy = await databaseFactory.openDatabase(
            output.path,
            options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
          );
          try {
            expect(
              await fingerprint(copy),
              before,
              reason: 'old snapshot writer / new logical reader',
            );
          } finally {
            await copy.close();
          }
          expect(
            await DatabaseFingerprint.capture((body) => body(read)),
            before,
            reason: 'explicit SQLite read transaction sees one snapshot',
          );
        },
      );
      final second = await fingerprint(db);
      expect(second, isNot(first));
      await db.execute('UPDATE reports SET n=\'\' WHERE id=9');
      expect(await fingerprint(db), isNot(second));
      final third = await fingerprint(db);
      await db.execute('UPDATE sqlite_sequence SET seq=seq+1');
      expect(await fingerprint(db), isNot(third));
      final fourth = await fingerprint(db);
      await db.execute('PRAGMA user_version=8');
      expect(await fingerprint(db), isNot(fourth));
      final fifth = await fingerprint(db);
      await db.execute('DROP VIEW texts');
      expect(await fingerprint(db), isNot(fifth));
    },
  );
  test(
    'fingerprint refuses inaccessible hidden rowid instead of dropping it',
    () async {
      final db = await databaseFactory.openDatabase(
        '${root.path}/db/shadow.db',
      );
      addTearDown(db.close);
      await db.execute(
        'CREATE TABLE shadows(rowid TEXT,_rowid_ TEXT,oid TEXT)',
      );
      await expectLater(fingerprint(db), throwsStateError);
    },
  );
}
