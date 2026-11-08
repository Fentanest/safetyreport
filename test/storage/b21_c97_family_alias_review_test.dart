// Reviewer(sol) b21-c97b3db0 test, brought in as a regression test (dart format only) (.team/reviews/b21-c97b3db0-evidence/).
// ignore_for_file: depend_on_referenced_packages, implementation_imports, avoid_print, annotate_overrides, unnecessary_underscores, unnecessary_import, unnecessary_non_null_assertion
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common/src/mixin/factory.dart'
    show SqfliteInvokeHandler;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'quiescing a canonical family also refuses late opens through a path alias',
    () async {
      final root = await Directory.systemTemp.createTemp('b21-alias-review-');
      final real = Directory('${root.path}/real');
      await real.create();
      final alias = Link('${root.path}/alias');
      await alias.create(real.path);
      final canonical = '${real.path}/standalone_reports.db',
          viaAlias = '${alias.path}/standalone_reports.db';
      final factory = createDatabaseFactoryFfi();
      final port = factory as SqfliteInvokeHandler;
      final old = await factory.openDatabase(viaAlias);
      await old.execute('CREATE TABLE t(v INTEGER)');
      final id = (old as SqfliteDatabase).id!;
      Map? late;
      try {
        await port.invokeMethod<dynamic>('srQuiesceClose', {
          'operationId': 'alias-operation',
          'family': canonical,
          'ids': [id],
        });
        Object? error;
        try {
          late =
              await port.invokeMethod<dynamic>('openDatabase', {
                    'path': viaAlias,
                    'singleInstance': false,
                  })
                  as Map;
        } catch (e) {
          error = e;
        }
        int? written;
        if (late != null) {
          await port.invokeMethod<dynamic>('execute', {
            'id': late!['id'],
            'sql': 'INSERT INTO t VALUES(3)',
          });
          final rows =
              await port.invokeMethod<dynamic>('query', {
                    'id': late!['id'],
                    'sql': 'SELECT COUNT(*) AS n FROM t',
                    'arguments': <Object>[],
                  })
                  as Map;
          written = (rows['rows'] as List).single[0] as int;
        }
        print(
          'REPRO canonical family quiesced: late alias open accepted=${late != null}, late SQL committed rows=$written, error=$error',
        );
        expect(
          late,
          isNull,
          reason:
              'both paths refer to the same family that was permanently quiesced',
        );
        expect('$error', contains('sr_quiesced'));
      } finally {
        if (late != null) {
          await port.invokeMethod<dynamic>('closeDatabase', {
            'id': late!['id'],
          });
        }
        try {
          await old.close();
        } catch (_) {}
        await root.delete(recursive: true);
      }
    },
  );
}
