// Reviewer(sol) b23-0dcb5821 Android-branch tests, brought in as regression tests.
// Adaptation: the reviewer forced DatabaseStorage's platform condition in a /tmp copy; here the product's
// test switch DatabaseStorage.debugNativeBridge selects the same native-bridge branch.
// The method channel models native calls; the product PlateGroupSql and its FFI helper/worker are real.
// ignore_for_file: implementation_imports, depend_on_referenced_packages, avoid_print
import '../support/open_fd_probe.dart';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/mixin/factory.dart'
    show SqfliteInvokeHandler;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/plate_group_sql.dart';
import 'package:safetyreport/services/local_database_exchange.dart';

List<String> fds(String p) => Platform.isMacOS ? OpenFdProbe.family(p) : [
  for (final e in Directory('/proc/self/fd').listSync(followLinks: false))
    if (e is Link)
      ...(() {
        try {
          final t = e.targetSync();
          return t == p || t == '$p-wal' || t == '$p-shm' ? [t] : <String>[];
        } catch (_) {
          return <String>[];
        }
      })(),
];
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => DatabaseStorage.debugNativeBridge = true);
  tearDown(() => DatabaseStorage.debugNativeBridge = false);
  test(
    'borrowed product raw activity is recorded under the native exchange',
    () async {
      final root = await Directory.systemTemp.createTemp('b23-borrow-');
      final path = '${root.path}/standalone_reports.db';
      final db = sqlite.sqlite3.open(path);
      db.execute('CREATE TABLE t(x)');
      db.close();
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(DatabaseStorage.channel, (c) async {
            calls.add(c);
            switch (c.method) {
              case 'dbResolve':
                return {'path': path, 'family': path};
              case 'dbDrain':
                return 'd';
              case 'dbExchange':
                return 'e';
              case 'dbCheck':
              case 'dbCheckExclusiveOpen':
              case 'dbRelease':
                return null;
              case 'dbBorrow':
                return 'borrow';
              case 'dbConnect':
                return 'connection';
              case 'dbWrite':
                return 'write';
              case 'dbTag':
                return null;
              default:
                throw StateError('unexpected ${c.method}');
            }
          });
      sqfliteFfiInit();
      final f = createDatabaseFactoryFfi(
        isolatePortServer: OwnerHelperPortServer('review-borrowed-raw'),
      );
      await (f as SqfliteInvokeHandler).invokeMethod<dynamic>('srRawStats');
      var openFds = 0;
      var records = 0;
      var trace = <String>[];
      try {
        await DatabaseStorage.withExchange(path, () async {
          final running = PlateGroupSql.selectAsync(
            path,
            'WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<10000000) SELECT sum(x) AS n FROM n',
          );
          for (var i = 0; i < 100; i++) {
            openFds = fds(path).length;
            if (openFds > 0) break;
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          trace = calls.map((c) => c.method).toList();
          records = calls
              .where((c) => c.method == 'dbBorrow' || c.method == 'dbConnect')
              .length;
          await running;
        });
        print(
          'REVIEW borrowed product worker: fdWhileRunning=$openFds nativeResourceRecords=$records trace=$trace',
        );
        expect(openFds, greaterThan(0));
        expect(fds(path), isEmpty);
        expect(
          records,
          greaterThan(0),
          reason:
              'a running borrowed activity must be visible to native handover; otherwise only the exchange/drain remain',
        );
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(DatabaseStorage.channel, null);
        await root.delete(recursive: true);
      }
    },
  );
  test('refused recovery does not release the adopted native scope', () async {
    final root = await Directory.systemTemp.createTemp('b23-recovery-');
    final path = '${root.path}/standalone_reports.db';
    await File('$path.exchange.json').writeAsString('{"format_version":999}');
    final released = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, (c) async {
          switch (c.method) {
            case 'dbResolve':
              return {'path': path, 'family': path};
            case 'dbCheck':
              return null;
            case 'dbRelease':
              released.add((c.arguments as Map)['token'] as String);
              return null;
            default:
              throw StateError('unexpected ${c.method}');
          }
        });
    try {
      await expectLater(
        DatabaseStorage.withAdoptedExchange(
          path,
          'drain',
          'exchange',
          () => LocalDatabaseExchange.recover(path),
        ),
        throwsA(isA<FormatException>()),
      );
      print(
        'REVIEW refused native recovery: journal=${await File("$path.exchange.json").exists()} released=$released',
      );
      expect(
        released,
        isEmpty,
        reason:
            'recovery refused the record; native exchange/drain must not be returned as completed',
      );
    } finally {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(DatabaseStorage.channel, null);
      await root.delete(recursive: true);
    }
  });
}
