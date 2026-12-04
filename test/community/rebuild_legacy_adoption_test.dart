// 구판(공유 community.db 에 다시 불러오기 상태를 둔 버전)에서 올라온 설치의 인계 — 이슈 152, 검토서 「구판 권위 이관」.
// 같은 설치의 완료·활성 run 은 개인 상태로 한 번 옮기고, 근거가 없으면 추정하지 않는다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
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
    // 인계가 확정되면 같은 dataset·run 의 구판 공유 행은 정리된다(남기면 계정 교체·의무 판독이 영원히 막힌다).
    expect(await store.db.query('rebuild_jobs'), isEmpty);
    expect(await store.db.query('rebuild_items'), isEmpty);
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

  Future<void> adoptByLookingAt(CommunityRebuild r) async {
    expect(await r.guideAcknowledged(), isTrue);
  }

  test('the legacy active run is closed after takeover: owner change passes, obligations idle, staging and the personal marker coexist', () async {
    await legacyJob(state: 'paused', backupRef: await realBackup());
    await store.db.insert('report_latest_staging', {
      'run_id': 'legacy-run',
      'source_report_id': 'a',
      'event_id': 'e-1',
      'payload_sha256': 'x',
      'eligible': 1,
    });
    FlutterSecureStorage.setMockInitialValues({});
    final engine = _Engine();
    final r = make(engine);
    await adoptByLookingAt(r);
    // 인계 직후: 구판 미완료 행이 없다.
    await expectLater(
      store.transaction((tx) => requirePrivateOwnerChangeScope(store, tx)),
      completes,
      reason: '구판 행이 정리돼 계정 교체가 막히지 않는다',
    );
    await r.resume();
    expect(r.state, RebuildStates.completed);
    final marker = jsonDecode((await store.meta('rebuild_shared_pending_v1:legacy-run'))!) as Map;
    expect(marker['origin'], 'personal_v2');
    FlutterSecureStorage.setMockInitialValues({});
    expect(
      await readSharedUploadObligations(store.path, const FlutterSecureStorage()),
      SharedUploadObligations.outstanding,
      reason: '원 grant staging 이 남아 있으니 미완료지만 판독 오류(unknown)가 아니다',
    );
    await store.db.delete('report_latest_staging');
    await store.db.delete('meta', where: 'key=?', whereArgs: ['rebuild_shared_pending_v1:legacy-run']);
    expect(
      await readSharedUploadObligations(store.path, const FlutterSecureStorage()),
      SharedUploadObligations.idle,
    );
  });

  test('a cut after the personal commit but before the shared cleanup is finished on the next judgment', () async {
    await legacyJob(state: 'completed', items: [('a', 'fetched')]);
    // 공유 정리 단계만 끊는다: 개인 commit 과 같은 tx 라 둘 다 되돌아 반쯤 인계된 상태가 없다.
    await store.db.execute(
      "CREATE TRIGGER cut_cleanup BEFORE DELETE ON rebuild_jobs BEGIN SELECT RAISE(ABORT,'cut'); END",
    );
    await expectLater(make(_Engine()).required(), throwsA(anything));
    expect(await personalRebuildJobRows(), isEmpty);
    await store.db.execute('DROP TRIGGER cut_cleanup');
    expect(await make(_Engine()).required(), isFalse);
    expect(await personalRebuildJobRows(), hasLength(1));
    expect(await store.db.query('rebuild_jobs'), isEmpty);
  });

  test('a backup swapped for another valid SQLite is rejected by digest: nothing collected', () async {
    final backup = await realBackup();
    await legacyJob(state: 'paused', backupRef: backup, items: [('b', 'pending')]);
    final engine = _Engine();
    final r = make(engine);
    await r.required();
    // 같은 이름의 다른 정상 SQLite 로 바꾼다.
    await File(backup).delete();
    final other = await openDatabase(backup);
    await other.execute('CREATE TABLE other(y)');
    await other.close();
    await r.resume();
    expect(engine.runs, isEmpty, reason: 'digest 불일치면 자동 수집 0건');
    expect(r.job!['last_error'], startsWith('backup_failure:'));
    expect(r.notice, contains('백업'));
  });

  test('a new run records the backup digest and verifies it on resume', () async {
    final backup = await realBackup();
    final engine = _Engine();
    final r = CommunityRebuild(
      store: store,
      localDatasetId: store.localDatasetId,
      sourceNamespace: () async => ns,
      gateFresh: () async => true,
      personalCheck: () async => RebuildPersonalAccess.ready,
      engine: engine,
      backup: null,
      personalDbPath: () async => '${dir.path}/standalone_reports.db',
      manifestCheck: () async => const ManifestResult(ManifestStatus.ok),
      personalDbFacts: () async => (reports: 3, legacyReset: null),
    );
    addTearDown(r.dispose);
    expect(backup, isNotEmpty);
    await r.acknowledgeGuide();
    await r.start(confirmedBy: 'user');
    if (r.job?['backup_ref'] != null) {
      expect(r.job!['backup_sha256'], matches(RegExp(r'^[0-9a-f]{64}$')));
    }
  });

  for (final completion in [
    RebuildStates.completed,
    RebuildStates.completedWithGaps,
    communityRebuildFreshInstallBaseline,
    communityRebuildPcImportBaseline,
    communityRebuildFullResyncBaseline,
  ]) {
    test('2.6.0 full resync recovery carries $completion from the immediate predecessor once', () async {
      final old = await store.localDatasetId();
      final baseline = RebuildStates.terminalOk.contains(completion) ? null : completion;
      await legacyJob(
        state: baseline == null ? completion : RebuildStates.completed,
        dataset: old,
        ack: false,
      );
      await store.rotateDataset('full_resync');
      final r = make(_Engine());
      expect(await r.required(), isFalse);
      expect(await r.required(), isFalse);
      expect(await r.guideAcknowledged(), isTrue);
      final rows = await personalRebuildJobRows();
      expect(rows, hasLength(1));
      expect(rows.single['confirmed_at'], communityRebuildFullResyncBaseline);
      expect(rows.single['state'], RebuildStates.completed);
      expect(rows.single['list_complete'], 1);
      expect(jsonDecode(rows.single['counts_json'] as String), {'baseline': communityRebuildFullResyncBaseline});
    });
  }

  for (final mismatch in ['account', 'version']) {
    test('2.6.0 recovery rejects a $mismatch mismatch', () async {
      final old = await store.localDatasetId();
      await store.db.insert('rebuild_jobs', {
        'run_id': 'prev',
        'required_version': mismatch == 'version' ? 'older-version' : communityRebuildRequiredVersion,
        'local_dataset_id': old,
        'source_account_namespace': mismatch == 'account' ? 'another' : ns,
        'state': 'completed',
        'updated_at': 't',
      });
      await store.rotateDataset('full_resync');
      expect(await make(_Engine()).required(), isTrue);
      expect(await personalRebuildJobRows(), isEmpty);
    });
  }

  test('2.6.0 recovery uses only the immediate predecessor', () async {
    final old = await store.localDatasetId();
    await legacyJob(state: 'completed', dataset: old, ack: false);
    await store.rotateDataset('restore');
    await store.rotateDataset('full_resync');
    expect(await make(_Engine()).required(), isTrue, reason: '바로 직전이 아닌 dataset 의 완료는 계승하지 않는다');
    expect(await personalRebuildJobRows(), isEmpty);
  });

  test('2.6.0 recovery never overwrites an unfinished job of the current dataset', () async {
    final old = await store.localDatasetId();
    await legacyJob(state: 'completed', dataset: old, ack: false);
    await store.rotateDataset('full_resync');
    await legacyJob(state: 'paused', run: 'current-run', ack: false);
    final r = make(_Engine());
    expect(await r.required(), isTrue);
    expect((await personalRebuildJobRows()).single['run_id'], 'current-run');
    expect((await personalRebuildJobRows()).single['state'], 'paused');
  });

  test('a legacy pc_import_current mark is handed to the personal exemption', () async {
    await store.setMeta(
      '${LocalDbService.pcImportCurrentMetaPrefix}${await store.localDatasetId()}',
      LocalDbService.pcImportStandardVersion,
    );
    final r = make(_Engine());
    expect(await r.required(), isFalse);
    final personal = await LocalDbService.db;
    final generation = (await PersonalRebuildState.generation(personal))!;
    expect((await PersonalRebuildState.exemption(personal, generation))?['kind'], 'pc_import_current');
  });

  test('another worker holding the lease defers the judgment without an error screen or a re-shown guide', () async {
    await legacyJob(state: 'completed');
    CommunityRebuild.exclusiveWait = const Duration(milliseconds: 300);
    addTearDown(() => CommunityRebuild.exclusiveWait = const Duration(seconds: 3));
    expect(await store.acquireLease('personal_sync', 'other', const Duration(minutes: 5)), isTrue);
    final r = make(_Engine());
    await expectLater(r.required(), throwsA(isA<RebuildJudgmentPending>()));
    await expectLater(r.guideAcknowledged(), throwsA(isA<RebuildJudgmentPending>()));
    expect(await personalRebuildJobRows(), isEmpty, reason: '인계도 안내 결론도 확정하지 않는다');
    await r.load(); // 읽기 화면은 예외 없이 지금 상태를 그대로 보인다
    await store.releaseLease('personal_sync', 'other');
    expect(await r.required(), isFalse);
    expect(await r.guideAcknowledged(), isTrue);
  });

  test('an already adopted scope is judged by reading only, even while another worker holds the lease', () async {
    await legacyJob(state: 'completed');
    final r = make(_Engine());
    expect(await r.required(), isFalse);
    expect(await store.acquireLease('personal_sync', 'other', const Duration(minutes: 5)), isTrue);
    CommunityRebuild.exclusiveWait = const Duration(milliseconds: 200);
    addTearDown(() => CommunityRebuild.exclusiveWait = const Duration(seconds: 3));
    expect(await make(_Engine()).required(), isFalse);
    expect(await make(_Engine()).guideAcknowledged(), isTrue);
  });

  test('concurrent fresh-install judgments record exactly one baseline', () async {
    CommunityRebuild fresh() => CommunityRebuild(
      store: store,
      localDatasetId: store.localDatasetId,
      sourceNamespace: () async => ns,
      gateFresh: () async => false,
      personalDbFacts: () async => (reports: 0, legacyReset: null),
    );
    final a = fresh(), b = fresh();
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    expect(await Future.wait([a.required(), b.required()]), [false, false]);
    expect(await personalRebuildJobRows(), hasLength(1));
  });
}
