// D178 replaces PC conversion with explicit refusal at every restore entry.
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/pending_db_import_action.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/kakao_owner.dart';
import '../support/server_db_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory root;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('no-pc-import-');
    await databaseFactory.setDatabasesPath(root.path);
    SharedPreferences.setMockInitialValues({});
    final live = await LocalDbService.db;
    await stampOwner(live);
    await live.insert('reports', {
      'ID': 'keep',
      'category': 'other',
      '신고명': '기존 자료\n한글',
    });
    await live.insert('sync_meta', {'key': 'preserve', 'value': ''});
  });
  tearDown(() async {
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest('${root.path}/community.db');
    await root.delete(recursive: true);
  });

  for (final shape in [
    'v6',
    'v7',
    'newer',
    'old-merge',
    'mixed',
    'prefix-only',
    'uppercase',
  ]) {
    test(
      'D178 $shape is refused by restore, preflight, direct import and pending without exchange',
      () async {
        final path = '${root.path}/renamed-backup.db';
        if (shape == 'mixed') {
          // A fully valid, owned current app backup plus one legacy table.
          // Without the legacy-table gate this would be accepted and exchanged.
          await LocalDbService.exportBackup(path);
          final source = await openDatabase(path);
          await source.execute('CREATE TABLE mysafety_report(ID TEXT)');
          await source.close();
        } else if (['v6', 'v7', 'newer'].contains(shape)) {
          final source = await openServerSchemaDb(
            path,
            version: shape == 'v6'
                ? 6
                : shape == 'v7'
                ? 7
                : 99,
          );
          await stampOwner(source, table: 'mysafety_sync_meta');
          await insertServerReport(source, {
            'ID': 'pc',
            '신고번호': 'synthetic',
            'category': 'traffic',
          });
          await source.close();
        } else {
          final source = await openDatabase(path);
          if (shape == 'old-merge') {
            await source.execute('CREATE TABLE mysafety(ID TEXT)');
            await source.execute('CREATE TABLE mysafetymerge_traffic(ID TEXT)');
          } else {
            await source.execute(
              'CREATE TABLE ${shape == 'uppercase' ? 'MYSAFETY_ARCHIVE' : 'mysafety_unknown'}(ID TEXT)',
            );
          }
          await source.setVersion(18);
          await source.close();
        }
        final bytes = await File(path).readAsBytes();
        final community = await CommunityStore.open(
          scopeRoot: '${root.path}/scope',
        );
        final dataset = await community.localDatasetId();
        final history = await community.meta('dataset_history');
        final live = await LocalDbService.db;
        final rows = await live.query('reports');
        final meta = await live.query('sync_meta');
        final undo = await LocalDbService.latestImportBackup();
        await LocalDbService.closeDb();
        final liveBytes = await File(
          await LocalDbService.getDbPath(),
        ).readAsBytes();
        var completionNotifications = 0;
        // The publisher never gets to close/checkpoint/rotate the current DB.
        final oldHook = LocalDbService.onDatabaseReplaced;
        LocalDbService.onDatabaseReplaced = () => completionNotifications++;
        try {
          for (final action in <Future<void> Function()>[
            // 유효한 티켓을 들고 와도 종류에서 거절된다(티켓 거절이 아니다).
            () async => LocalDbService.replaceFromBackupFiles(
              [path],
              ticket: await freshTicketForTest(
                path,
                purpose: ImportPurpose.backupRestore,
              ),
            ),
            () => LocalDbService.validateBackupFiles([path]),
            () => LocalDbService.preflightServerDbImport(path),
            () async {
              await LocalDbService.importFromServerDb(path);
            },
            () async {
              await CopyMobileBackupAction(path).apply(ticket: null);
            },
            () async {
              await DetectAndApplyDbFileAction(path).apply(ticket: null);
            },
            () async {
              await ConvertServerDbAction(path).apply(ticket: null);
            },
          ]) {
            await expectLater(action(), throwsA(isA<BackupInputException>()));
            expect(
              await File(await LocalDbService.getDbPath()).readAsBytes(),
              liveBytes,
            );
            expect(await File(path).readAsBytes(), bytes);
            expect(await LocalDbService.latestImportBackup(), undo);
            expect(await community.localDatasetId(), dataset);
            expect(await community.meta('dataset_history'), history);
            expect(
              root.listSync().where((e) => e.path.contains('.exchange.')),
              isEmpty,
            );
          }
          // Completion hooks may run on refusal; they are not publication evidence.
          expect(completionNotifications, greaterThan(0));
        } finally {
          LocalDbService.onDatabaseReplaced = oldHook;
        }
        for (final encoding in ['file:', 'copy:']) {
          await PendingDbImportAction.save(
            PendingDbImportAction.decode('$encoding$path'),
          );
          var accountPrepares = 0;
          final outcome = await PendingDbImportAction.applyPending(
            ticketFor: (_) => freshTicketForTest(
              path,
              purpose: ImportPurpose.backupRestore,
            ),
            beforeApply: () async {
              accountPrepares++;
            },
            onFailure: (_, error) async {
              expect(error, isA<BackupInputException>());
              return null;
            },
          );
          expect(outcome.status, PendingDbImportStatus.kept);
          expect(accountPrepares, 0);
          expect(
            (await SharedPreferences.getInstance()).getString(
              AppPrefsKeys.pendingDbImport,
            ),
            '$encoding$path',
          );
        }
        expect(await (await LocalDbService.db).query('reports'), rows);
        expect(await (await LocalDbService.db).query('sync_meta'), meta);
      },
    );
  }
}
