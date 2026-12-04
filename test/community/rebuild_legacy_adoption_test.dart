// 구판(공유 community.db 에 다시 불러오기 상태를 둔 버전)에서 올라온 설치의 인계 — 이슈 152, 검토서 「구판 권위 이관」.
// 같은 설치의 완료·활성 run 은 개인 상태로 한 번 옮기고, 근거가 없으면 추정하지 않는다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/rebuild_helpers.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/rebuild_personal_commit.dart';

class _Engine extends RebuildEngine {
  final runs = <String>[];
  @override
  Future<RebuildRunOutcome> run({required String runId}) async {
    runs.add(runId);
    return const RebuildRunOutcome(
      listComplete: true,
      fetched: 0,
      permanentFailures: [],
      orphanCount: 0,
    );
  }

  @override
  void cancel() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Directory dir;
  late CommunityStore store;
  const ns = 'synthetic-account';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('rebuild_legacy_adopt_');
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });
  tearDown(() async {
    CommunityRebuildGuard.active = false;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  CommunityRebuild make(_Engine engine, {String account = ns}) {
    final r = CommunityRebuild(
      store: store,
      localDatasetId: store.localDatasetId,
      sourceNamespace: () async => account,
      gateFresh: () async => true,
      personalCheck: () async => RebuildPersonalAccess.ready,
      engine: engine,
      manifestCheck: () async => const ManifestResult(ManifestStatus.ok),
      personalDbFacts: () async => (reports: 3, legacyReset: null),
    );
    addTearDown(r.dispose);
    return r;
  }

  Future<void> legacyJob({
    required String state,
    String run = 'legacy-run',
    String account = ns,
    String? dataset,
    String? backupRef,
    bool ack = true,
    List<(String, String)> items = const [],
    String? offered,
  }) async {
    final ds = dataset ?? await store.localDatasetId();
    await store.db.insert('rebuild_jobs', {
      'run_id': run,
      'required_version': communityRebuildRequiredVersion,
      'local_dataset_id': ds,
      'source_account_namespace': account,
      'state': state,
      'phase': state == 'completed' ? 'done' : 'collect',
      'confirmed_at': '2026-11-01T00:00:00Z',
      'started_at': '2026-11-01T00:00:00Z',
      'updated_at': '2026-11-01T01:00:00Z',
      'completed_at': state == 'completed' ? '2026-11-01T01:00:00Z' : null,
      'list_complete': 1,
      'counts_json': '{}',
      'backup_ref': backupRef,
      'backup_check': backupRef == null ? null : 'ok',
    });
    for (final (id, st) in items) {
      await store.db.insert('rebuild_items', {
        'run_id': run,
        'source_report_id': id,
        'state': st,
        'attempts': st == 'pending' ? 0 : 2,
      });
    }
    if (offered != null) {
      await store.setMeta('rebuild_offered_gaps:$run', offered);
    }
    if (ack) {
      await store.setMeta(
        '$communityRebuildGuideAckPrefix$communityRebuildRequiredVersion|$ds|$account',
        '2026-11-01T00:00:00Z',
      );
    }
  }

  Future<String> realBackup() async {
    final path = '${dir.path}/pre-rebuild-legacy-run.db';
    final db = await openDatabase(path);
    await db.execute('CREATE TABLE t(x)');
    await db.close();
    return path;
  }

  test('a completed legacy run is adopted once and the shared rows stay', () async {
    await legacyJob(state: 'completed', items: [('a', 'fetched')]);
    final engine = _Engine();
    final r = make(engine);
    expect(await r.required(), isFalse);
    expect(await r.guideAcknowledged(), isTrue);
    final jobs = await personalRebuildJobRows();
    expect(jobs.single['run_id'], 'legacy-run');
    expect(jobs.single['state'], 'completed');
    expect(jobs.single['adopted_from'], await store.localDatasetId());
    expect(await store.db.query('rebuild_jobs'), hasLength(1), reason: '구판 의무는 원 writer 가 확인할 때까지 유지');
    // 두 번째 판정은 새 행을 만들지 않는다.
    expect(await make(engine).required(), isFalse);
    expect(await personalRebuildJobRows(), hasLength(1));
    expect(engine.runs, isEmpty);
  });

  test('an active legacy run with a valid original backup resumes the same run and keeps its backup', () async {
    final backup = await realBackup();
    await legacyJob(
      state: 'paused',
      backupRef: backup,
      items: [('a', 'failed_permanent'), ('b', 'pending')],
      offered: '["a"]',
    );
    final engine = _Engine();
    final r = make(engine);
    expect(await r.required(), isTrue);
    expect(await r.guideAcknowledged(), isTrue, reason: '안내를 다시 보이지 않는다');
    await r.load();
    expect(r.job!['run_id'], 'legacy-run');
    expect(r.job!['backup_ref'], backup);
    expect(r.job!['backup_sha256'], matches(RegExp(r'^[0-9a-f]{64}$')));
    expect(r.counts()['failed_permanent'], 1);
    expect(r.counts()['pending'], 1);
    expect(engine.runs, isEmpty, reason: '인계만으로 수집을 시작하지 않는다');
    await r.resume();
    expect(engine.runs, ['legacy-run'], reason: '같은 run 을 잇는다');
  });

  test('an active legacy run whose original backup is gone collects nothing and says why', () async {
    await legacyJob(
      state: 'running',
      backupRef: '${dir.path}/missing.db',
      items: [('b', 'pending')],
    );
    final engine = _Engine();
    final r = make(engine);
    expect(await r.required(), isTrue);
    await r.load();
    expect(r.state, RebuildStates.paused);
    expect(r.job!['last_error'], 'backup_missing_or_invalid');
    expect(r.notice, contains('백업'));
    await r.resume();
    expect(engine.runs, isEmpty, reason: '원 백업을 확인하지 못하면 자동 수집 0건');
  });

  test('without legacy evidence nothing is guessed and the guide shows again', () async {
    final r = make(_Engine());
    expect(await r.guideAcknowledged(), isFalse);
    expect(await r.required(), isTrue);
    expect(await personalRebuildJobRows(), isEmpty);
  });

  test('another account or an old shared dataset is not adopted', () async {
    await legacyJob(state: 'completed', account: 'other-account', run: 'other');
    await legacyJob(state: 'completed', dataset: 'old-dataset-id', run: 'old', ack: false);
    final r = make(_Engine());
    expect(await r.required(), isTrue);
    expect(await personalRebuildJobRows(), isEmpty);
  });

  test('a cut during adoption leaves nothing half adopted and a retry gives one run', () async {
    await legacyJob(state: 'paused', backupRef: await realBackup(), items: [('a', 'pending'), ('b', 'pending')]);
    final personal = await LocalDbService.db;
    await personal.execute(
      "CREATE TRIGGER cut_adopt BEFORE INSERT ON sync_meta WHEN NEW.key GLOB 'rebuild_v2:adopted:*' BEGIN SELECT RAISE(ABORT,'cut'); END",
    );
    final r = make(_Engine());
    await expectLater(r.required(), throwsA(anything));
    expect(await personalRebuildJobRows(), isEmpty);
    expect(await PersonalRebuildState.itemCounts(personal, 'legacy-run'), isEmpty);
    await personal.execute('DROP TRIGGER cut_adopt');
    expect(await make(_Engine()).required(), isTrue);
    expect((await personalRebuildJobRows()).map((j) => j['run_id']), ['legacy-run']);
    expect(await PersonalRebuildState.itemCounts(personal, 'legacy-run'), {'pending': 2});
  });

  test('legacy proofs lose the physical path and the shared dataset id', () async {
    await legacyJob(state: 'validating', items: [('a', 'fetched')]);
    await store.setMeta(
      rebuildPersonalCommitKey('legacy-run', 'a'),
      jsonEncode({
        'run_id': 'legacy-run',
        'local_dataset_id': await store.localDatasetId(),
        'personal_db': '/old/path/standalone_reports.db',
        'report_sha256': 'x',
      }),
    );
    final r = make(_Engine());
    await r.required();
    final item = await PersonalRebuildState.readItem(await LocalDbService.db, 'legacy-run', 'a');
    final proof = item!['proof'] as Map;
    expect(proof.containsKey('personal_db'), isFalse);
    expect(proof.containsKey('local_dataset_id'), isFalse);
    expect(proof['report_sha256'], 'x', reason: '값을 바꿔 써서 통과시키지 않는다');
  });
}
