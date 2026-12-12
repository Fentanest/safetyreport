import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/models/search_filter_layout.dart';
import 'package:safetyreport/services/local_db_service.dart';

import 'support/storage_snapshot_helper.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory databaseDirectory;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    databaseDirectory = Directory.systemTemp.createTempSync(
      'sr_storage_snapshot_',
    );
    await databaseFactory.setDatabasesPath(databaseDirectory.path);
  });

  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (databaseDirectory.existsSync()) {
      databaseDirectory.deleteSync(recursive: true);
    }
  });

  tearDown(() async {
    await LocalDbService.closeDb();
    SearchFilterLayoutStore.resetCache();
  });

  test('prefs and SQLite DDL match the locked storage snapshot', () async {
    final actual = await buildStorageSnapshot();
    final expected =
        jsonDecode(
              File(
                'test/refactor_baseline/snapshots/storage_snapshot.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    expect(actual, equals(expected));
  });
}
