import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/file_storage.dart';

Future<bool> _otherProductionGuard(String directory) => Isolate.run(() async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  await databaseFactory.setDatabasesPath(directory);
  SharedPreferences.setMockInitialValues({});
  try {
    return await LocalDbService.withFileExclusiveForTest(() async => true);
  } on DatabaseStorageBusy {
    return false;
  }
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'C2 production exclusion refuses a second isolate until actual release',
    () async {
      // The C1 old-guard counterexample is retained at its fixed commit/evidence.
      // C2 now wires that production guard to the coordinator: require exclusion.
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      final directory = await Directory.systemTemp.createTemp(
        'c2-production-guard-',
      );
      await databaseFactory.setDatabasesPath(directory.path);
      try {
        await LocalDbService.withFileExclusiveForTest(() async {
          expect(await _otherProductionGuard(directory.path), isFalse);
        });
        expect(await _otherProductionGuard(directory.path), isTrue);
      } finally {
        await LocalDbService.closeDb();
        await directory.delete(recursive: true);
      }
    },
  );
}
