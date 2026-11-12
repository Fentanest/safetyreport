// Explicit host fixture: run with SR_OFFICIAL_IOS_TEST=true and the S1 Mac IO shim.
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/standalone_parser.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import '../../support/kakao_owner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  test(
    'same transport response survives Android/iOS raw DB all-column backup reparse and v3 without request canaries',
    () async {
      expect(const bool.fromEnvironment('SR_OFFICIAL_IOS_TEST'), isTrue);
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = Directory.systemTemp.createTempSync('ios_ident_pipeline_');
      await databaseFactory.setDatabasesPath(dir.path);
      final fixture =
          (jsonDecode(
                    File(
                      'contracts/safepeople-read-vectors.json',
                    ).readAsStringSync(),
                  )
                  as Map)['base']
              as Map;
      final logs = <String>[];
      final originalPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) logs.add(message);
      };
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        OfficialIosTransport.channel,
        (call) async => {
          'portalUA': 'PORTAL-UA-CANARY',
          'cfNetwork': 'CF-CANARY',
          'darwin': 'DARWIN-CANARY',
          'systemVersion': 'OS-CANARY',
          'deviceModel': 'iPhone',
          'deviceID': 'A1234567-1234-1234-1234-123456789ABC',
        },
      );
      List<int>? canonical;
      List<Map<String, Object?>>? sourceRows;
      List<Map<String, Object?>>? storedColumns;
      List<Map<String, Object?>>? storedRawColumns;
      try {
        for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
          StandaloneAuthService.invalidateOperations();
          SafepeopleApiService.resetForTest();
          SharedPreferences.setMockInitialValues({
            AppPrefsKeys.appMode: 'standalone',
            AppPrefsKeys.standaloneUsername: 'fixture-member',
            AppPrefsKeys.secureStorageV10Migrated: true,
          });
          FlutterSecureStorage.setMockInitialValues({
            AppPrefsKeys.standalonePassword: 'PASSWORD-CANARY',
          });
          debugDefaultTargetPlatformOverride = platform;
          SafepeopleClientIdentity.setDeviceForTest('30', 'fixture-model');
          if (platform == TargetPlatform.iOS) {
            await SafepeopleClientIdentity.prepareIosFixture();
          }
          SafepeopleApiService.sleepForTest = (_) async {};
          SafepeopleApiService.httpClientFactoryForTest = () =>
              MockClient((r) async {
                final path = r.url.path;
                final Map body;
                if (path.endsWith('/login')) {
                  body = {
                    'resCd': '0',
                    'accessToken': 'TOKEN-CANARY',
                    'loginList': [
                      {'cId': 'fixture-member', 'cPhone2': '01091234567'},
                    ],
                  };
                } else if (path.endsWith('mySingoDetail')) {
                  body = fixture['detail'] as Map;
                } else if (path.endsWith('selectVhclSafeReport')) {
                  body = {'resCd': '0', 'vhclData': fixture['vehicle']};
                } else {
                  throw StateError('Unexpected fixture path');
                }
                return http.Response(
                  jsonEncode({
                    'head': {
                      ...((jsonDecode(r.body) as Map)['head'] as Map),
                      'result_code': '200',
                    },
                    'body': body,
                  }),
                  200,
                  headers: {
                    'content-type': 'application/json; charset=utf-8',
                    'set-cookie': 'WMONID=COOKIE-CANARY; Path=/',
                  },
                );
              });
          // Global testExecutable disables native reads until a mocked transport is installed.
          SafepeopleApiService.enabledForTest = true;
          expect(SafepeopleApiService.enabledForTest, isTrue);
          expect(
            await StandaloneAuthService.nativeCredentials(),
            isNotNull,
            reason: platform.name,
          );
          final envelope = (await SafepeopleApiService.fetchDetail(
            'SYN1',
            previous: () async =>
                (fixture['previous'] as Map?)?.cast<String, dynamic>(),
          ))!;
          debugDefaultTargetPlatformOverride = null;
          await LocalDbService.closeDb();
          await deleteDatabase(await LocalDbService.getDbPath());
          await stampOwner(await LocalDbService.db);
          final prepared = prepareRawDetail(envelope);
          if (canonical != null) expect(prepared.canonical, canonical);
          canonical = prepared.canonical;
          final result = (envelope['result'] as Map).cast<String, dynamic>();
          final report = DbOptimize.parseStoredResult(
            'SYN1',
            result,
            envelope: envelope,
          )!;
          final entry = entryValueFromDetail({}, result);
          await LocalDbService.upsertReport(
            report,
            categoryFromDetail(report, entry),
            entry,
            rawDetail: RawDetailUpsert(
              zlib: compressRawDetail(prepared.canonical),
              sha256: prepared.sha256,
              size: prepared.canonical.length,
              fetchedAt: '2026-11-12T00:00:00.000Z',
              source: 'crawl',
            ),
          );
          final db = await LocalDbService.db;
          final before = await db.query('reports');
          final beforeRaw = await db.query('report_detail_raw');
          final dataColumns = [
            for (final row in before)
              {
                for (final e in row.entries)
                  if (e.key != 'synced_at') e.key: e.value,
              },
          ];
          if (storedColumns != null) expect(dataColumns, storedColumns);
          if (storedRawColumns != null) expect(beforeRaw, storedRawColumns);
          storedColumns = dataColumns;
          storedRawColumns = beforeRaw;
          expect(before.single['synced_at'], isA<int>());
          final source = await db.query(
            'reports',
            columns: LocalDbService.exportReportColumns,
          );
          if (sourceRows != null) expect(source, sourceRows);
          sourceRows = source;
          final path = '${dir.path}/backup.db';
          await LocalDbService.exportBackup(path);
          await deleteDatabase(await LocalDbService.getDbPath());
          await LocalDbService.replaceFromBackup(path);
          expect(await (await LocalDbService.db).query('reports'), before);
          expect(
            await (await LocalDbService.db).query('report_detail_raw'),
            beforeRaw,
          );
          final raw = (await LocalDbService.getDetailRaw('SYN1'))!;
          final restored =
              jsonDecode(
                    utf8.decode(
                      decompressAndVerifyRawDetail(
                        Uint8List.fromList(
                          (raw['raw_zlib'] as List).cast<int>(),
                        ),
                        raw['raw_sha256'] as String,
                      ),
                    ),
                  )
                  as Map;
          final reparsed = DbOptimize.parseStoredResult(
            'SYN1',
            (restored['result'] as Map).cast<String, dynamic>(),
            envelope: restored.cast<String, dynamic>(),
          )!;
          await LocalDbService.upsertReport(
            reparsed,
            categoryFromDetail(reparsed, entry),
            entry,
          );
          expect(
            await (await LocalDbService.db).query(
              'reports',
              columns: LocalDbService.exportReportColumns,
            ),
            source,
          );
          final snapshot = (await storedRawSnapshot('SYN1'))!;
          final session = IssuedUploadSession.fromJson({
            'protocol': 3,
            'purpose': 'upload',
            'session_id': '11111111-1111-4111-8111-111111111111',
            'key_id': '22222222-2222-4222-8222-222222222222',
            'account_id': '33333333-3333-4333-8333-333333333333',
            'policy_version': 'test',
            'issued_at': '2026-10-28T00:00:00Z',
            'renew_after': '2026-10-28T00:50:00Z',
            'expires_at': '2026-10-28T01:00:00Z',
            'upload_scope': {
              'account_id': '33333333-3333-4333-8333-333333333333',
              'dataset_key': 'a' * 64,
              'connection_id': '55555555-5555-4555-8555-555555555555',
              'consent_grant_id': '66666666-6666-4666-8666-666666666666',
              'consent_epoch': 3,
              'writer_epoch': 7,
              'policy_version': 'test',
            },
          });
          final wire = await signV3Batch(
            v3Envelope(
              session: session,
              events: [
                {
                  'event_id': '77777777-7777-4777-8777-777777777777',
                  'source_report_id': 'SYN1',
                  'source_report_key': v3SourceKey('SYN1'),
                  ...snapshot,
                },
              ],
              sequence: 1,
              runId: '88888888-8888-4888-8888-888888888888',
              version: 'fixture',
              trigger: 'realtime',
            ),
            (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          );
          final contractOutput =
              Platform.environment['IOS_IDENT_CONTRACT_OUTPUT'];
          if (contractOutput != null) {
            await File('$contractOutput-${platform.name}.json').writeAsString(
              jsonEncode({
                'envelope': prepared.sanitized,
                'snapshot': snapshot,
                'event': (wire.body['events'] as List).single,
              }),
            );
          }
          final artifacts = jsonEncode([
            before,
            beforeRaw,
            snapshot,
            wire.body,
            logs,
          ]);
          for (final marker in [
            'PORTAL-UA-CANARY',
            'CF-CANARY',
            'DARWIN-CANARY',
            'OS-CANARY',
            'A1234567-1234-1234-1234-123456789ABC',
            'PASSWORD-CANARY',
            'TOKEN-CANARY',
            'COOKIE-CANARY',
            '01091234567',
          ]) {
            expect(
              artifacts,
              isNot(contains(marker)),
              reason: 'request/session must not enter persisted or shared data',
            );
          }
        }
      } finally {
        debugPrint = originalPrint;
        debugDefaultTargetPlatformOverride = null;
        SafepeopleApiService.enabledForTest = false;
        SafepeopleApiService.httpClientFactoryForTest = null;
        SafepeopleApiService.sleepForTest = null;
        await SafepeopleClientIdentity.revokeIosFixture();
        messenger.setMockMethodCallHandler(OfficialIosTransport.channel, null);
        await LocalDbService.closeDb();
        dir.deleteSync(recursive: true);
      }
    },
  );
}
