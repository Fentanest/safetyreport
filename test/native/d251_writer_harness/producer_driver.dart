import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_upload_defaults.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/rating_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('run the pinned checkout producer against the Kotlin writer', () async {
    final env = Platform.environment;
    final command = (jsonDecode(env['D251_BRIDGE']!) as List).cast<String>();
    final mode = env['D251_PRODUCER']!;
    final process = await Process.start(
      command.first,
      command.sublist(1),
      workingDirectory: env['D251_NATIVE_CWD'],
    );
    final stderr = process.stderr.transform(utf8.decoder).join();
    final replies = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    final methods = <String>[];
    Future<dynamic> send(String method, Map args) async {
      methods.add(method);
      process.stdin.writeln(jsonEncode({'method': method, 'args': args}));
      await process.stdin.flush();
      expect(await replies.moveNext(), isTrue, reason: 'native writer stopped');
      return jsonDecode(replies.current)['result'];
    }

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      WorkLog.channel,
      (call) => send(
        call.method,
        (call.arguments as Map?) ?? const <String, Object?>{},
      ),
    );
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.secureStorageV11Initialized: true,
      AppPrefsKeys.standaloneDemoMode: true,
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standalonePhoneNumber: '01000000000',
    });
    WorkLog.enabledForTest = true;
    InstallationIdentityPort.genesisReadForTest = null;
    try {
      const personal = PersonalOnlyCapture(PersonalOnlyReason.storeUnavailable);
      if (mode == 'login' || mode == 'schedule') {
        final outcome = await dispatchFixedBackgroundTask(
          BackgroundLoginCheck.taskName,
        );
        expect(outcome, 'executed');
        if (mode == 'login') {
          await send('recordLogin', {'outcome': outcome});
        }
      } else {
        // Stop before official credentials, network I/O, or any unrelated SQL.
        // Both real entry points still traverse the historical WorkLog wrapper.
        SyncEngine.readSharingStartupBlock = () =>
            SyncSharingStartupBlock.waiting;
        if (mode == 'shared-collect') {
          sqfliteFfiInit();
          final root = env['D251_INSTALL']!;
          final path = '$root/databases/community.db';
          final store = await CommunityStore.open(
            path: path,
            factory: databaseFactoryFfi,
            scopeRoot: '$root/no_backup/creation-scope',
          );
          try {
            Future<T> refuseWrite<T>(Future<T> Function(Transaction) _) async {
              throw StateError('unexpected collection write');
            }

            final collector = buildDefaultShareUploadService(
              store: store,
              sharing: SharingStatusService(),
              projectNamespace: 'host',
              jobWrite: refuseWrite,
              collectorWrite: refuseWrite,
              scheduleExistingWake: (_, _) async {},
              reportFailure: (error, stack) =>
                  Error.throwWithStackTrace(error, stack),
            );
            final attempt = ShareCollectionAttempt(
              ShareUploadScope(
                projectNamespace: 'host',
                ownerId: 'host-owner',
                datasetKey: 'host-dataset',
                localDatasetId: 'host-local',
                consentGrantId: 'host-consent',
              ),
              'host-token',
              1,
            );
            expect(
              (await collector.collect(attempt, () async => false)).complete,
              isFalse,
            );
          } finally {
            await CommunityStore.closeForTest(path);
          }
        } else if (mode == 'rebuild') {
          await expectLater(
            RebuildEngine(judge: () async => personal)
                .run(runId: '82f7230d-295f-4a15-8651-5ca5ebdfd493'),
            throwsStateError,
          );
        } else {
          final result = await SyncEngine.start(sharing: personal);
          expect(result.sharingStartupBlock, SyncSharingStartupBlock.waiting);
          if (mode != 'sync') {
            await RatingService.submit(
              appMode: AppMode.standalone,
              selectedReports: [
                Report.fromJson({'ID': '1', '신고번호': 'synthetic'}),
              ],
              score: 5,
              isStandaloneDemo: true,
            );
          }
        }
      }
      final expected = switch (mode) {
        'personal-skip' => 0,
        'sync-rating' => 2,
        _ => 1,
      };
      expect(methods.where((m) => m == 'workLogBegin'), hasLength(expected));
      expect(methods.where((m) => m == 'workLogFinish'), hasLength(expected));
      expect(
        (await SharedPreferences.getInstance()).getString(
          'work_log_writer_failure',
        ),
        isNull,
      );
    } finally {
      messenger.setMockMethodCallHandler(WorkLog.channel, null);
      await process.stdin.close();
      // Drain the final summary before waiting for the child.
      while (await replies.moveNext()) {
        stdout.writeln(replies.current);
      }
      await replies.cancel();
      expect(await process.exitCode, 0, reason: await stderr);
    }
  });
}
