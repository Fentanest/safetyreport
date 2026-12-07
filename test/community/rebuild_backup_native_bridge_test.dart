// AN-bridge regression: rebuild backup must publish under the DESTINATION lease.
// On Android every write below the DB root needs that lease; the 11-14 change kept
// only the rename inside withExchange(dest), so folder creation and the snapshot
// copy reached dbValidateFile with no token and the rebuild always failed at backup.
// This test drives the real _doBackup through DatabaseStorage.debugNativeBridge
// against a channel that models the fixed Android bridge.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/android_database_bridge_fake.dart';

class _OkEngine extends RebuildEngine {
  @override
  Future<RebuildRunOutcome> run({required String runId}) async =>
      const RebuildRunOutcome(
        listComplete: true,
        fetched: 0,
        permanentFailures: [],
        orphanCount: 0,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'rebuild backup goes through the destination lease and keeps the original rows',
    () async {
      final dir = await Directory.systemTemp.createTemp('rebuild-bridge-');
      final root = dir.path;
      final personalPath = p.join(root, 'standalone_reports.db');
      final backups = p.join(root, 'backups');
      late CommunityStore store;
      late CommunityRebuild rebuild;
      late AndroidDatabaseBridgeFake bridge;

      try {
        databaseFactory = databaseFactoryFfi;
        await databaseFactory.setDatabasesPath(root);
        SharedPreferences.setMockInitialValues({});
        store = await CommunityStore.open(
          scopeRoot: '$root/community.db.scope',
          path: '$root/community.db',
          factory: databaseFactoryFfi,
        );
        DatabaseStorage.debugNativeBridge = true;
        bridge = AndroidDatabaseBridgeFake(dbRoot: root)..install();
        // Open the personal DB through the bridge so its live connection is a
        // native lease; _doBackup must then read it without exchanging it.
        final personal = await LocalDbService.db;
        await personal.insert('reports', {'ID': 'r1'});
        expect(personal.path, personalPath);
        rebuild = CommunityRebuild(
          store: store,
          localDatasetId: store.localDatasetId,
          sourceNamespace: () async => 'native-bridge-check',
          gateFresh: () async => true,
          personalCheck: () async => RebuildPersonalAccess.ready,
          engine: _OkEngine(),
          personalDbPath: () async => personalPath,
          personalDbFacts: () async => (reports: 1, legacyReset: null),
        );

        expect(await rebuild.start(confirmedBy: 'test'), isTrue);
        expect(rebuild.state, RebuildStates.completed);
        final backup = rebuild.job!['backup_ref'] as String;
        expect(p.dirname(backup), backups);
        expect(p.basename(backup), startsWith('pre-rebuild-'));
        expect(File(backup).existsSync(), isTrue);
        final copy = await databaseFactoryFfi.openDatabase(
          backup,
          options: OpenDatabaseOptions(readOnly: true),
        );
        try {
          expect(
            (await copy.rawQuery(
              'PRAGMA integrity_check',
            )).single.values.single,
            'ok',
          );
          expect((await copy.query('reports')).single['ID'], 'r1');
        } finally {
          await copy.close();
        }
        // The folder, the snapshot temporary and the final name all went
        // through validateFile carrying the destination lease — exactly the
        // calls that used to fail with a missing token.
        expect(
          bridge.validateCalls.any((c) => c['path'] == backups && c['token'] != null),
          isTrue,
          reason:
              'the backups folder was created without the destination lease',
        );
        expect(
          bridge.validateCalls.any((c) => c['path'] == backup && c['token'] != null),
          isTrue,
          reason: 'the final name was published without the destination lease',
        );
        expect(
          bridge.validateCalls.any(
            (c) =>
                (c['path'] as String).startsWith('$backup.') &&
                (c['path'] as String).endsWith('.tmp') &&
                c['token'] != null,
          ),
          isTrue,
          reason: 'the snapshot temporary was written without the lease',
        );
        expect(bridge.methods, contains('dbExchange'));
      } finally {
        rebuild.dispose();
        await LocalDbService.closeDb();
        DatabaseStorage.debugNativeBridge = false;
        bridge.uninstall();
        CommunityRebuildGuard.active = false;
        SyncEngine.rebuildBlocks = null;
        await CommunityStore.closeForTest('$root/community.db');
        await dir.delete(recursive: true);
      }
    },
  );
}
