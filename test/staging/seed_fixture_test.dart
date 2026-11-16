import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/staging/seed_fixture.dart';
import '../support/kakao_owner.dart';
import 'package:safetyreport/staging_main.dart' show enterStagingApp;
import 'package:safetyreport/services/community_auth_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  if (!isStagingBuild) {
    test('production cannot seed a staging database', () async {
      // The production refusal comes before any store is opened.
      await expectLater(
        seedStagingFixture(openStore: () => throw StateError('store_must_not_open')),
        throwsA(isA<StateError>().having((e) => e.message, 'message', 'staging_flavor_required')),
      );
    });
    return;
  }
  late Directory dir;
  // The app's store open with this test's explicit creation scope root (never guessed on a host).
  Future<CommunityStore> openStore() => CommunityStore.open(scopeRoot: '${dir.path}/scope');
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_staging_seed_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
  });
  tearDown(() async {
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest((await CommunityStore.open(scopeRoot: '${dir.path}/scope')).path);
    await dir.delete(recursive: true);
  });
  test(
    'F06 enters the shared login path after F05 seed without a session',
    () async {
      LocalDbService.currentKakaoId = () async => null;
      final auth = CommunityAuthService();
      expect(auth.state.value.phase, isNot(CommunityAccountPhase.connected));
      var entries = 0;
      await enterStagingApp(
        openStore: openStore,
        appMain: () async {
          entries++;
          final db = await LocalDbService.db;
          expect((await db.query('reports')).length, 11);
          final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
          final row = (await store.db.query(
            'outbox',
            where: 'event_id=?',
            whereArgs: [stagingB9RejectedEvent],
          )).single;
          expect(row['state'], 'dead_letter');
          expect(row['last_error_code'], 'schema_invalid');
          expect(
            auth.state.value.phase,
            isNot(CommunityAccountPhase.connected),
          );
        },
      );
      expect(entries, 1);
      auth.state.dispose();
    },
  );
  test(
    'staging fixture is bounded, complete and idempotent without official HTTP',
    () async {
      await seedStagingFixture(openStore: openStore);
      await seedStagingFixture(openStore: openStore);
      final db = await LocalDbService.db;
      expect(
        (await db.rawQuery('SELECT COUNT(*) n FROM reports')).single['n'],
        11,
      );
      expect(
        (await db.rawQuery(
          'SELECT COUNT(*) n FROM report_detail_raw',
        )).single['n'],
        11,
      );
      expect(
        (await db.query(
          'sync_meta',
          where: 'key=?',
          whereArgs: [stagingFixtureMarker],
        )).single['value'],
        'complete',
      );
    },
  );
  test(
    '191 fixture migrates with current parser and a distinct local baseline',
    () async {
      await seedStagingFixture(openStore: openStore);
      final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
      await store.db.delete('rebuild_jobs'); // 191 had seed but no baseline.
      final db = await LocalDbService.db;
      await db.update('reports', {'신고내용': 'old parser output'});
      await seedStagingFixture(openStore: openStore);
      final rebuild = CommunityRebuild(
        store: store,
        localDatasetId: store.localDatasetId,
        sourceNamespace: () async => datasetKeyForOfficialId('staging-fixture'),
        gateFresh: () async =>
            false, // Local baseline grants no remote capability.
        personalDbFacts: LocalDbService.personalDbFacts,
      );
      addTearDown(rebuild.dispose);
      expect(await rebuild.required(), false);
      final rows = await store.db.query('rebuild_jobs');
      expect(rows, hasLength(1));
      expect(rows.single['confirmed_at'], 'staging_fixture_current');
      expect(rows.single['counts_json'], contains('synthetic_rows'));
      expect(
        (await db.query(
          'reports',
        )).every((r) => r['신고내용'] != 'old parser output'),
        true,
      );
      await seedStagingFixture(openStore: openStore);
      expect(await store.db.query('rebuild_jobs'), hasLength(1));
    },
  );
  test(
    'complete marker cannot legitimize a foreign ID or changed raw',
    () async {
      await seedStagingFixture(openStore: openStore);
      final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
      await store.db.delete('rebuild_jobs');
      final db = await LocalDbService.db;
      await db.insert('reports', {'ID': 'foreign', 'category': 'traffic'});
      await expectLater(seedStagingFixture(openStore: openStore), throwsStateError);
      expect(await store.db.query('rebuild_jobs'), isEmpty);
      await db.delete('reports', where: 'ID=?', whereArgs: ['foreign']);
      await db.update('report_detail_raw', {'raw_sha256': '0' * 64});
      await expectLater(seedStagingFixture(openStore: openStore), throwsStateError);
      expect(await store.db.query('rebuild_jobs'), isEmpty);
    },
  );
  test(
    'active collection checkpoint cannot be hidden by fixture baseline',
    () async {
      await seedStagingFixture(openStore: openStore);
      final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
      await store.db.update('rebuild_jobs', {'state': 'paused'});
      await expectLater(seedStagingFixture(openStore: openStore), throwsStateError);
      expect((await store.db.query('rebuild_jobs')).single['state'], 'paused');
    },
  );
  test(
    'validly hashed foreign raw and incomplete complete fixture are refused',
    () async {
      await seedStagingFixture(openStore: openStore);
      final db = await LocalDbService.db;
      final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
      await store.db.delete('rebuild_jobs');
      final original = (await db.query('report_detail_raw', limit: 1)).single;
      final changed = prepareRawDetail({
        'resultCode': '0000',
        'result': {'C_NO': original['ID'], 'C_A_CONTENTS': 'foreign'},
      });
      await db.update(
        'report_detail_raw',
        {
          'raw_zlib': compressRawDetail(changed.canonical),
          'raw_sha256': changed.sha256,
          'raw_size': changed.canonical.length,
        },
        where: 'ID=?',
        whereArgs: [original['ID']],
      );
      await expectLater(seedStagingFixture(openStore: openStore), throwsStateError);
      expect(await store.db.query('rebuild_jobs'), isEmpty);
      await db.delete(
        'report_detail_raw',
        where: 'ID=?',
        whereArgs: [original['ID']],
      );
      await expectLater(seedStagingFixture(openStore: openStore), throwsStateError);
      expect(await store.db.query('rebuild_jobs'), isEmpty);
    },
  );
  test('unmarked nonempty database is never adopted as test input', () async {
    final db = await LocalDbService.db;
    await stampOwner(db);
    await db.insert('reports', {'ID': 'untrusted-row', 'category': 'traffic'});
    await expectLater(seedStagingFixture(openStore: openStore), throwsStateError);
    expect(
      (await db.rawQuery('SELECT COUNT(*) n FROM reports')).single['n'],
      1,
    );
  });
  group('B9 synthetic legacy reject rows (F05)', () {
    Future<Map<String, Object?>> outboxOf(
      CommunityStore store,
      String id,
    ) async => (await store.db.rawQuery(
      'SELECT o.state, o.last_error_code, j.source_report_id, j.raw_event_json, j.dataset_key, j.contributor_fingerprint '
      'FROM outbox o JOIN source_journal j ON j.event_id=o.event_id WHERE o.event_id=?',
      [id],
    )).single;

    test(
      'rejected parking row, original raw and controls are seeded once',
      () async {
        await seedStagingFixture(openStore: openStore);
        await seedStagingFixture(openStore: openStore);
        final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
        final db = await LocalDbService.db;
        final rejected = await outboxOf(store, stagingB9RejectedEvent);
        expect(rejected['state'], 'dead_letter');
        expect(rejected['last_error_code'], 'schema_invalid');
        expect(rejected['source_report_id'], stagingB9ReportId);
        expect(
          stagingB9ReportNumber,
          matches(RegExp(r'^SPP-[0-9]{4}-[0-9]{2}[A-Z][0-9]{4}$')),
        );
        final report = (await db.query(
          'reports',
          where: 'ID=?',
          whereArgs: [stagingB9ReportId],
        )).single;
        expect(report['category'], 'parking');
        // the journal's raw event is the very raw stored for that report (same sha), with a client observation
        final raw = (await db.query(
          'report_detail_raw',
          where: 'ID=?',
          whereArgs: [stagingB9ReportId],
        )).single;
        final event = jsonDecode(rejected['raw_event_json'] as String) as Map;
        expect((event['raw'] as Map)['sha256'], isNotEmpty);
        expect(event['client_observation'], isNotNull);
        expect(raw['raw_sha256'], isNotEmpty);
        expect(
          (await outboxOf(store, stagingB9OtherDeadEvent))['last_error_code'],
          'event_conflict',
        );
        expect(
          (await outboxOf(store, stagingB9OtherDeadEvent))['state'],
          'dead_letter',
        );
        expect(
          (await outboxOf(store, stagingB9PendingEvent))['state'],
          'pending',
        );
        expect(
          (await store.db.query(
            'outbox',
            where: "event_id LIKE 'staging-b9-%'",
          )),
          hasLength(3),
        );
        expect(
          (await store.db.query(
            'source_journal',
            where: "event_id LIKE 'staging-b9-%'",
          )),
          hasLength(3),
        );
      },
    );

    test(
      'an existing 10-report staging fixture gains the B9 rows without changing the others',
      () async {
        await seedStagingFixture(openStore: openStore);
        final db = await LocalDbService.db;
        final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
        // simulate a device seeded before F05: no B9 marker/rows/report
        await store.db.delete('outbox', where: "event_id LIKE 'staging-b9-%'");
        await store.db.delete(
          'source_journal',
          where: "event_id LIKE 'staging-b9-%'",
        );
        await db.delete(
          'reports',
          where: 'ID=?',
          whereArgs: [stagingB9ReportId],
        );
        await db.delete(
          'report_detail_raw',
          where: 'ID=?',
          whereArgs: [stagingB9ReportId],
        );
        await db.delete(
          'sync_meta',
          where: 'key=?',
          whereArgs: [stagingB9Marker],
        );
        await seedStagingFixture(openStore: openStore);
        expect(
          (await db.rawQuery('SELECT COUNT(*) n FROM reports')).single['n'],
          11,
        );
        expect(
          (await outboxOf(store, stagingB9RejectedEvent))['last_error_code'],
          'schema_invalid',
        );
      },
    );

    test(
      'a row the real LegacyOutbox handled (disposition only) is not re-attributed by a later seed (INT-P2-B)',
      () async {
        await seedStagingFixture(openStore: openStore);
        final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
        final dataset = datasetKeyForOfficialId('staging-fixture');
        final local = await store.localDatasetId();
        await store.setMeta('v3_activation:owner/$dataset', jsonEncode({}));
        final legacy = LegacyOutbox(
          sqlState: (tx, scope) => SqlV3State(tx, scope),
          db: store.db,
          scope: LegacyScope(
            owner: '33333333-3333-4333-8333-333333333333',
            dataset: dataset,
            local: local,
            fingerprint: 'fp',
            binding: const {
              'connection_id': '55555555-5555-4555-8555-555555555555',
              'consent_grant_id': '66666666-6666-4666-8666-666666666666',
              'writer_epoch': 1,
            },
          ),
          current: (_) async => true,
          load: (_) async => const RawSnapshotLoad(RawSnapshotState.missing),
        );
        await legacy.initialize();
        final physical =
            (await store.db.rawQuery(
                  'SELECT rowid r FROM outbox WHERE event_id=?',
                  [stagingB9RejectedEvent],
                )).single['r']
                as int;
        await legacy.process(physical);
        final dispositions = await store.db.query('legacy_outbox_disposition');
        expect(
          dispositions,
          isNotEmpty,
          reason: 'the transfer recorded its decision',
        );
        // journal/outbox are untouched and still unattributed: only the disposition says "handled"
        expect(
          (await outboxOf(
            store,
            stagingB9RejectedEvent,
          ))['contributor_fingerprint'],
          isNull,
        );
        await store.setContext({
          'contributor_fingerprint': 'fpLate',
          'connection_id': '11111111-1111-4111-8111-111111111111',
          'writer_epoch': 3,
          'dataset_key': 'dsLate',
          'consent_grant_id': '22222222-2222-4222-8222-222222222222',
          'policy_version': '2026-09-28.1',
          'consent_text_sha256': 'abc',
          'source_app': 'safetyreport-mobile',
          'source_mode': 'standalone',
        });
        await seedStagingFixture(openStore: openStore);
        final handled = await outboxOf(store, stagingB9RejectedEvent);
        expect(handled['contributor_fingerprint'], isNull);
        expect(handled['dataset_key'], dataset);
        // rows the transfer has not touched are still bound
        expect(
          (await outboxOf(
            store,
            stagingB9PendingEvent,
          ))['contributor_fingerprint'],
          'fpLate',
        );
      },
    );

    test(
      'a row already handled by a transfer is not rewritten or re-bound by a later seed',
      () async {
        await seedStagingFixture(openStore: openStore);
        final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
        await store.db.update(
          'outbox',
          {'state': 'blocked', 'last_error_code': 'x'},
          where: 'event_id=?',
          whereArgs: [stagingB9OtherDeadEvent],
        );
        await store.db.update(
          'source_journal',
          {'blocked_reason': 'blocked:x'},
          where: 'event_id=?',
          whereArgs: [stagingB9OtherDeadEvent],
        );
        await store.setContext({
          'contributor_fingerprint': 'fpB9',
          'connection_id': '11111111-1111-4111-8111-111111111111',
          'writer_epoch': 3,
          'dataset_key': 'dsB9',
          'consent_grant_id': '22222222-2222-4222-8222-222222222222',
          'policy_version': '2026-09-28.1',
          'consent_text_sha256': 'abc',
          'source_app': 'safetyreport-mobile',
          'source_mode': 'standalone',
        });
        await seedStagingFixture(openStore: openStore);
        final rejected = await outboxOf(store, stagingB9RejectedEvent);
        expect(rejected['contributor_fingerprint'], 'fpB9');
        expect(rejected['dataset_key'], 'dsB9');
        expect(
          rejected['state'],
          'dead_letter',
        ); // only binding changed, never the disposition
        final other = await outboxOf(store, stagingB9OtherDeadEvent);
        expect(other['contributor_fingerprint'], isNull);
        expect(other['state'], 'blocked');
      },
    );
  });
}
