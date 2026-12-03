import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../integration_test/b18/supplement_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('B18 local supplement fixture changes only one report status', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('b18-supplement-');
    await databaseFactory.setDatabasesPath(root.path);
    try {
      final pending = await saveSupplementFixture(completed: false);
      final completed = await saveSupplementFixture(completed: true);
      expect(pending.status, '보완요청');
      expect(pending.supplementOpen, isTrue);
      expect(completed.status, '처리중');
      expect(completed.supplementOpen, isFalse);
      expect(completed.id, pending.id);
      expect(completed.supplementPhotos, pending.supplementPhotos);
      expect(completed.supplementFiles, pending.supplementFiles);
      expect(await LocalDbService.getTotalCount(), 1);
    } finally {
      await LocalDbService.closeDb();
      await root.delete(recursive: true);
    }
  });
}
