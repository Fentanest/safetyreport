// 아이폰의 공식 연결 실패가 원본 1회 전송 런타임의 목록 단계와 부가 값(별점·촬영 시각)에서 일반 실패나
// '얻을 수 없는 값' 표시로 낮아지지 않는지 확인한다(final_backfill_fixes_test 와 같은 틀).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/raw_backfill.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'raw_backfill_review_test.dart' show seed;
import 'optlink_sharing_fake.dart';
import 'uploader_test.dart' as u;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dbDir;
  late CommunityStore store;
  late Map<String, Object?> ctx;
  late String localId;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dbDir = Directory.systemTemp.createTempSync('sr_final_backfill_');
    await databaseFactory.setDatabasesPath(dbDir.path);
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (dbDir.existsSync()) dbDir.deleteSync(recursive: true);
  });

  Future<void> markV2Ready() async {
    await store.setMeta(
      'ingest_status',
      jsonEncode({
        'consent': {
          'state': 'active',
          'grant_id': ctx['consent_grant_id'],
          'policy_version': ctx['policy_version'],
        },
        'ingest': {
          'contracts': [1, 2],
          'raw_policy_version': ctx['policy_version'],
        },
      }),
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
    });
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    store = await u.openStore();
    ctx = (await store.activeContext())!;
    localId = await store.localDatasetId();
    await markV2Ready();
    RawBackfillRuntimeBackend.totalCountForTest = null;
    StandaloneApiService.listForTest = null;
  });
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    RawBackfillRuntimeBackend.totalCountForTest = null;
    StandaloneApiService.listForTest = null;
    RawBackfillRuntimeBackend.satisfactionForTest = null;
    RawBackfillRuntimeBackend.generalWorkRunning = () => false;
    RawBackfillRuntimeBackend.optimizeStarter = () {};
    await u.closeStore(store);
  });

  RawBackfillRuntimeBackend backend({
    Duration slice = const Duration(minutes: 5),
    bool background = false,
  }) => RawBackfillRuntimeBackend(
    store,
    () => true,
    slice: slice,
    background: background,
    projectNamespaceOverride: u.kNs,
    sharing: FakeBackfillSharing(
      active: true,
      mayQuery: true,
      origin: originFor(
        grant: ctx['consent_grant_id'] as String,
        owner: 'owner-1',
        contributor: ctx['contributor_fingerprint'] as String?,
        dataset: ctx['dataset_key'] as String,
        local: localId,
      ),
    ),
  );

  final failures = <String, Object Function()>{
    for (final code in ['interrupted', 'tls', 'future_unknown_code'])
      'T($code)': () => OfficialIosTransportException(code),
    'P': () => OfficialIosIdentityPending(),
  };
  for (final entry in failures.entries) {
    test(
      'iPhone ${entry.key} in the list step pauses with its notice',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        RawBackfillRuntimeBackend.totalCountForTest = () async =>
            throw entry.value();
        final b = backend();
        await b.scope();
        await expectLater(
          b.inventory(),
          throwsA(
            isA<BackfillPaused>()
                .having((e) => e.reason, 'reason', 'network')
                .having(
                  (e) => e.notice,
                  'notice',
                  (entry.value() as UserFacingError).userMessage,
                ),
          ),
        );
      },
    );
  }
  test('Android: the same list error is still a quiet list_ok:false', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    RawBackfillRuntimeBackend.totalCountForTest = () async =>
        throw const OfficialIosTransportException('tls');
    final b = backend();
    await b.scope();
    final result = await b.inventory();
    expect(result['list_ok'], false);
  });
  for (final entry in failures.entries) {
    test(
      'iPhone ${entry.key} while reading the rating is not remembered as "unavailable"',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        await seed('R1', store);
        var asked = 0;
        RawBackfillRuntimeBackend.satisfactionForTest = (_) async {
          asked++;
          throw entry.value();
        };
        final b = backend();
        await b.scope();
        final failure = entry.value();
        RawBackfillRuntimeBackend.satisfactionForTest = (_) async {
          asked++;
          throw failure;
        };
        await expectLater(b.prepare('R1'), throwsA(same(failure)));
        expect(
          await store.db.query(
            'raw_backfill_supplements',
            where: "report_id='R1' AND kind='rating'",
          ),
          isEmpty,
          reason: 'a connection failure is not a value that cannot be had',
        );
        await expectLater(b.prepare('R1'), throwsA(same(failure)));
        expect(asked, 2, reason: 'the next run asks again');
        expect(
          await store.db.query(
            'source_journal',
            where: "capture_trigger='raw_backfill:run-1'",
          ),
          isEmpty,
        );
      },
    );
  }
  test(
    'Android: a failed rating lookup is still remembered as before',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await seed('R1', store);
      var asked = 0;
      RawBackfillRuntimeBackend.satisfactionForTest = (_) async {
        asked++;
        throw const OfficialIosTransportException('tls');
      };
      final b = backend();
      await b.scope();
      await b.prepare('R1');
      await b.prepare('R1');
      expect(asked, 1);
    },
  );
  test(
    'iOS runtime propagates pending before any unavailable marker or event',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await seed('R1', store);
      final pending = OfficialIosIdentityPending();
      RawBackfillRuntimeBackend.satisfactionForTest = (_) async =>
          throw pending;
      final b = backend();
      await b.scope();
      await expectLater(b.prepare('R1'), throwsA(same(pending)));
      expect(
        await store.db.query(
          'raw_backfill_supplements',
          where: "report_id='R1'",
        ),
        isEmpty,
      );
      expect(
        await store.db.query(
          'source_journal',
          where: "capture_trigger LIKE 'raw_backfill:%'",
        ),
        isEmpty,
      );
    },
  );
  test(
    'iOS runtime item failure stores its kind and still permits the raw event',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await seed('R1', store);
      const failure = OfficialIosTransportException('buffer_limit');
      RawBackfillRuntimeBackend.satisfactionForTest = (_) async =>
          throw failure;
      final b = backend();
      await b.scope();
      final result = await b.prepare('R1');
      expect(result['eligible'], isTrue);
      final markers = await store.db.query(
        'raw_backfill_supplements',
        where: "report_id='R1' AND kind='rating'",
      );
      expect(markers.single['status'], 'failure:buffer_limit');
      expect(await b.enqueue('R1', 'run-1'), isNotNull);
    },
  );
}
