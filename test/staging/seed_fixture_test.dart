import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/staging/seed_fixture.dart';
import '../support/kakao_owner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  if (!isStagingBuild) {
    test('production cannot seed a staging database', () async {
      await expectLater(seedStagingFixture(), throwsStateError);
    });
    return;
  }
  late Directory dir;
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
    await CommunityStore.closeForTest((await CommunityStore.open()).path);
    await dir.delete(recursive: true);
  });
  test(
    'staging fixture is bounded, complete and idempotent without official HTTP',
    () async {
      await seedStagingFixture();
      await seedStagingFixture();
      final db = await LocalDbService.db;
      expect(
        (await db.rawQuery('SELECT COUNT(*) n FROM reports')).single['n'],
        10,
      );
      expect(
        (await db.rawQuery(
          'SELECT COUNT(*) n FROM report_detail_raw',
        )).single['n'],
        10,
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
      await seedStagingFixture();
      final store = await CommunityStore.open();
      await store.db.delete('rebuild_jobs'); // 191 had seed but no baseline.
      final db = await LocalDbService.db;
      await db.update('reports', {'신고내용': 'old parser output'});
      await seedStagingFixture();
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
      await seedStagingFixture();
      expect(await store.db.query('rebuild_jobs'), hasLength(1));
    },
  );
  test(
    'complete marker cannot legitimize a foreign ID or changed raw',
    () async {
      await seedStagingFixture();
      final store = await CommunityStore.open();
      await store.db.delete('rebuild_jobs');
      final db = await LocalDbService.db;
      await db.insert('reports', {'ID': 'foreign', 'category': 'traffic'});
      await expectLater(seedStagingFixture(), throwsStateError);
      expect(await store.db.query('rebuild_jobs'), isEmpty);
      await db.delete('reports', where: 'ID=?', whereArgs: ['foreign']);
      await db.update('report_detail_raw', {'raw_sha256': '0' * 64});
      await expectLater(seedStagingFixture(), throwsStateError);
      expect(await store.db.query('rebuild_jobs'), isEmpty);
    },
  );
  test(
    'active collection checkpoint cannot be hidden by fixture baseline',
    () async {
      await seedStagingFixture();
      final store = await CommunityStore.open();
      await store.db.update('rebuild_jobs', {'state': 'paused'});
      await expectLater(seedStagingFixture(), throwsStateError);
      expect((await store.db.query('rebuild_jobs')).single['state'], 'paused');
    },
  );
  test(
    'validly hashed foreign raw and incomplete complete fixture are refused',
    () async {
      await seedStagingFixture();
      final db = await LocalDbService.db;
      final store = await CommunityStore.open();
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
      await expectLater(seedStagingFixture(), throwsStateError);
      expect(await store.db.query('rebuild_jobs'), isEmpty);
      await db.delete(
        'report_detail_raw',
        where: 'ID=?',
        whereArgs: [original['ID']],
      );
      await expectLater(seedStagingFixture(), throwsStateError);
      expect(await store.db.query('rebuild_jobs'), isEmpty);
    },
  );
  test('unmarked nonempty database is never adopted as test input', () async {
    final db = await LocalDbService.db;
    await stampOwner(db);
    await db.insert('reports', {'ID': 'untrusted-row', 'category': 'traffic'});
    await expectLater(seedStagingFixture(), throwsStateError);
    expect(
      (await db.rawQuery('SELECT COUNT(*) n FROM reports')).single['n'],
      1,
    );
  });
}
