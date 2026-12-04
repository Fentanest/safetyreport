import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../integration_test/b18/p2_cases.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'B18 shared-history seed has an incarnation and idle obligations',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('b18-shared-history-');
      addTearDown(() => root.delete(recursive: true));
      final path = p.join(root.path, 'community.db');
      await seedB18SharedHistory(path, scopeRoot: p.join(root.path, 'scope'));
      final reader = await openReadOnlyDatabase(path, singleInstance: false);
      try {
        final rows = await reader.query(
          'meta',
          where: 'key IN (?, ?)',
          whereArgs: ['db_incarnation', 'creation_receipt'],
        );
        expect(rows.single['value'], matches(RegExp(r'^[0-9a-f-]{36}$')));
      } finally {
        await reader.close();
      }
      final evidence = await readSharedHistoryRestartEvidence(
        path,
        const FlutterSecureStorage(),
        prefs: await SharedPreferences.getInstance(),
      );
      expect(evidence.obligations, SharedUploadObligations.idle);
      expect(evidence.unlinkNoticePending, isFalse);
    },
  );
}
