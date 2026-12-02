import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../services/sharing_restart_manifest_collection_test.dart';
import 'dart_sharing_restart_v2_process_actor.dart' as actor;

void main() => actor.main(
  afterBind: (store, root) async {
    // The actor already verified the original personal file was out of scope.
    // Give the official-report API fixture its own supported personal schema.
    DatabaseStorage.debugNativeBridge = false;
    final private = Directory('${root.path}/collection-fixture')..createSync();
    await LocalDbService.closeDb();
    addTearDown(LocalDbService.closeDb);
    await databaseFactory.setDatabasesPath(private.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.sharingSelected: true,
    });
    await measureCollectionAfterManifest(store, private);
  },
);
