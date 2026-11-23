import '../community/sharing_fixture.dart';
// 아이폰의 공식 연결 실패가 DB 최적화에서 (1) 다음 신고로 넘어가지 않고, (2) 같은 종류로 올라가
// 마지막 경계(최적화 상태 줄·로그)에 정해진 안내로 보이는지 확인한다. db_optimize_test 와 같은 틀.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/db_optimize_state.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'db_optimize_test.dart' show fakeCapture, resetDb, seedReports;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dbDir, rawDir;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dbDir = Directory.systemTemp.createTempSync('sr_dbopt_ios_');
    await databaseFactory.setDatabasesPath(dbDir.path);
    rawDir = Directory.systemTemp.createTempSync('sr_dbopt_ios_raw_');
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (dbDir.existsSync()) dbDir.deleteSync(recursive: true);
    if (rawDir.existsSync()) rawDir.deleteSync(recursive: true);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await resetDb();
    DbOptimize.rawFileDirForTest = rawDir;
    DbOptimize.requestInterval = Duration.zero;
    DbOptimize.waitInterval = const Duration(milliseconds: 1);
    DbOptimize.loginRetryInterval = const Duration(milliseconds: 1);
  });
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    await resetDb();
  });

  final failures = <String, Object Function()>{
    for (final code in [
      'interrupted',
      'tls',
      'locked',
      'future_unknown_code',
      'invalid_request',
      'body_limit',
    ])
      'T($code)': () => OfficialIosTransportException(code),
    'P': () => OfficialIosIdentityPending(),
  };
  for (final entry in failures.entries) {
    test(
      entry.key == 'P'
          ? 'iOS optimizer pending stops at the first report'
          : 'iPhone ${entry.key}: stops at the first report and shows the fixed notice',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final ids = ['90000001', '90000002', '90000003'];
        await seedReports(ids);
        DbOptimize.captureForTest = fakeCapture({}, []);
        final calls = <String>[];
        await DbOptimize.maybeStart(
          sharing: AllowedSharing(),
          fetchFn: (id) async {
            calls.add(id);
            throw entry.value();
          },
          isSyncing: () => false,
          rebuildPending: () async => false,
          wait: true,
        );
        final notice = (entry.value() as UserFacingError).userMessage;
        expect(calls, [
          ids.first,
        ], reason: 'no next report, no resend of the same one');
        final job = DbOptimizeState.jobForStatus()!;
        expect(job['state'], 'error');
        expect(job['message'], notice);
        expect((job['log'] as List).any((l) => '$l'.contains(notice)), isTrue);
        expect(job['message'], isNot(contains('Exception')));
      },
    );
  }
  test(
    'Android: the same error is classified as before (retryable, next report continues)',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final ids = ['90000001', '90000002'];
      await seedReports(ids);
      DbOptimize.captureForTest = fakeCapture({}, []);
      final calls = <String>[];
      final result = await DbOptimize.processAll(
        sharing: AllowedSharing(),
        fetchFn: (id) async {
          calls.add(id);
          throw const OfficialIosTransportException('tls');
        },
        isSyncing: () => false,
        rebuildPending: () async => false,
      );
      expect(
        calls.toSet(),
        ids.toSet(),
        reason: 'earlier behaviour: every report is tried',
      );
      expect(result, isNotNull);
    },
  );
  test(
    'iOS item failures advance the optimizer and retain each kind',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final ids = ['90000001', '90000002'];
      await seedReports(ids);
      DbOptimize.captureForTest = fakeCapture({}, []);
      final calls = <String>[];
      final result = await DbOptimize.processAll(
        sharing: AllowedSharing(),
        fetchFn: (id) async {
          calls.add(id);
          throw const OfficialIosTransportException('buffer_limit');
        },
        isSyncing: () => false,
        rebuildPending: () async => false,
      );
      expect(calls, ids);
      expect(result.finished, isTrue);
      final failures = result.stats['official_failures'] as Map;
      expect(failures.keys, ids);
      for (final entry in failures.values) {
        expect(entry['kind'], 'buffer_limit');
        expect(
          entry['notice'],
          const OfficialIosTransportException('buffer_limit').userMessage,
        );
      }
    },
  );
}
