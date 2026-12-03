// AN-bridge regression: rebuild backup must publish under the DESTINATION lease.
// On Android every write below the DB root needs that lease; the 11-14 change kept
// only the rename inside withExchange(dest), so folder creation and the snapshot
// copy reached dbValidateFile with no token and the rebuild always failed at backup.
// This test drives the real _doBackup through DatabaseStorage.debugNativeBridge
// against a channel that models the fixed Android bridge.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late CommunityStore store;
      late CommunityRebuild rebuild;
      final validateCalls = <Map<String, Object?>>[];
      final seen = <String>[];

      setUpBridge() {
        final tokens = <String, String>{};
        var sequence = 0;
        String issue(String family) {
          final id = 'token-${sequence++}';
          tokens[id] = family;
          return id;
        }

        String familyFor(String raw) {
          final path = p.normalize(p.absolute(raw));
          if (p.equals(path, personalPath)) return personalPath;
          if (p.dirname(path) == backups) {
            final match = RegExp(
              r'^(pre-rebuild-.+?\.db)(?:[.].*|-(?:wal|shm|journal)(?:[.].*)?)?$',
            ).firstMatch(p.basename(path));
            if (match != null) return p.join(backups, match.group(1)!);
          }
          if (p.equals(path, backups)) {
            final active = tokens.values
                .where(
                  (f) =>
                      p.dirname(f) == backups &&
                      p.basename(f).startsWith('pre-rebuild-'),
                )
                .toSet();
            if (active.length == 1) return active.single;
          }
          return '';
        }

        messenger.setMockMethodCallHandler(DatabaseStorage.channel, (
          call,
        ) async {
          seen.add(call.method);
          final args = call.arguments as Map;
          switch (call.method) {
            case 'dbResolve':
              final path = args['path'] as String;
              return {'path': path, 'family': familyFor(path)};
            case 'dbDrain':
              return issue(args['path'] as String);
            case 'dbConnect':
              return issue(args['path'] as String);
            case 'dbWrite':
              return issue(tokens[args['token'] as String]!);
            case 'dbExchange':
            case 'dbBorrow':
              return issue(tokens[args['token'] as String]!);
            case 'dbCheckExclusiveOpen':
            case 'dbCheck':
            case 'dbTag':
              return null;
            case 'dbDetachedOwners':
              return <Object>[];
            case 'dbReferencedHosts':
              return {'hosts': <Object>[], 'detaching': 0, 'claims': 0};
            case 'dbRelease':
              tokens.remove(args['token'] as String);
              return null;
            case 'dbValidateFile':
              final path = args['path'] as String;
              validateCalls.add(Map<String, Object?>.from(args));
              final absolute = p.normalize(p.absolute(path));
              if (!p.isWithin(root, absolute) && !p.equals(root, absolute)) {
                return path;
              }
              if (args['read'] == true) return path;
              final token = args['token'] as String?;
              if (token == null || !tokens.containsKey(token)) {
                throw PlatformException(
                  code: 'FILE_STORAGE',
                  message: 'database_lease_missing',
                );
              }
              final family = tokens[token]!;
              final relative = p.relative(absolute, from: root);
              final target = p.relative(family, from: root);
              final owned =
                  p.equals(absolute, family) ||
                  relative.startsWith('$target.') ||
                  ['-wal', '-shm', '-journal'].any(
                    (s) =>
                        relative == '$target$s' ||
                        relative.startsWith('$target$s.'),
                  );
              final destination =
                  p.dirname(family) == backups &&
                  p.basename(family).startsWith('pre-rebuild-');
              if (!owned && !(destination && p.equals(absolute, backups))) {
                throw PlatformException(
                  code: 'FILE_STORAGE',
                  message: 'database_file_scope',
                );
              }
              return path;
            case 'dbOwner':
              return 'test-owner';
            case 'dbEnsureDatabaseParent':
              return true;
            default:
              throw StateError('unexpected bridge call ${call.method}');
          }
        });
      }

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
        setUpBridge();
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
          validateCalls.any((c) => c['path'] == backups && c['token'] != null),
          isTrue,
          reason:
              'the backups folder was created without the destination lease',
        );
        expect(
          validateCalls.any((c) => c['path'] == backup && c['token'] != null),
          isTrue,
          reason: 'the final name was published without the destination lease',
        );
        expect(
          validateCalls.any(
            (c) =>
                (c['path'] as String).startsWith('$backup.') &&
                (c['path'] as String).endsWith('.tmp') &&
                c['token'] != null,
          ),
          isTrue,
          reason: 'the snapshot temporary was written without the lease',
        );
        expect(seen, contains('dbExchange'));
      } finally {
        rebuild.dispose();
        await LocalDbService.closeDb();
        DatabaseStorage.debugNativeBridge = false;
        messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
        CommunityRebuildGuard.active = false;
        SyncEngine.rebuildBlocks = null;
        await CommunityStore.closeForTest('$root/community.db');
        await dir.delete(recursive: true);
      }
    },
  );
}
