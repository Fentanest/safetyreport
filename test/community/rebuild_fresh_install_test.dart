import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/manifest_result.dart';
// 2026-09-26 초기화 크롤링 릴리스: 처음 실행(빈 개인 DB)은 안내 없이 평소대로, 이전 버전 DB 를 비운 기존 사용자는 안내한다.
// 서버 tests/test_community_rebuild.py FreshInstallAndLegacyResetTest 와 같은 규칙. 재시도 백업·일반 동기화 차단도 함께 본다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/services/local_db_service.dart';
import '../support/rebuild_personal_commit.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/capture_judge.dart';

class _FakeEngine extends RebuildEngine {
  _FakeEngine();

  Object? error;
  final List<String> runs = [];

  @override
  Future<RebuildRunOutcome> run({required String runId}) async {
    runs.add(runId);
    if (error != null) throw error!;
    return const RebuildRunOutcome(
      listComplete: true,
      fetched: 0,
      permanentFailures: [],
      orphanCount: 0,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;

  setUp(() async {
    databaseFactory = databaseFactoryFfi;
    tmp = await Directory.systemTemp.createTemp('rebuild_fresh_install_test');
    await databaseFactory.setDatabasesPath(tmp.path);
    SharedPreferences.setMockInitialValues({});
    dbPath = '${tmp.path}/community.db';
    store = await CommunityStore.open(scopeRoot: '$dbPath.scope', 
      path: dbPath,
      factory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    CommunityRebuildGuard.active = false;
    SyncEngine.rebuildBlocks = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(dbPath);
    await tmp.delete(recursive: true);
  });

  CommunityRebuild makeRebuild({
    PersonalDbFacts? facts,
    bool noFacts = false,
    String namespace = 'ns-1',
    _FakeEngine? engine,
    Future<String> Function()? personalDbPath,
  }) {
    // 개인 DB 경로를 주면 실제 VACUUM INTO 백업을, 아니면 가짜 백업을 쓴다.
    final rebuild = CommunityRebuild(
      personalCheck: () async => RebuildPersonalAccess.ready,
      store: store,
      localDatasetId: store.localDatasetId,
      sourceNamespace: () async => namespace,
      gateFresh: () async => true,
      engine: engine ?? _FakeEngine(),
      manifestCheck: () async => const ManifestResult(ManifestStatus.ok),
      backup: personalDbPath != null
          ? null
          : (_) async =>
                const RebuildBackupResult(ok: true, ref: 'b', check: 'ok'),
      personalDbPath: personalDbPath,
      personalDbFacts: noFacts
          ? null
          : () async => facts ?? (reports: 0, legacyReset: null),
    );
    addTearDown(rebuild.dispose);
    return rebuild;
  }

  Future<List<Map<String, Object?>>> rows() => personalRebuildJobRows();

  test('a fresh install needs no rebuild and records one baseline', () async {
    final rebuild = makeRebuild();
    expect(await rebuild.required(), isFalse);
    final recorded = await rows();
    expect(recorded.map((r) => (r['state'], r['confirmed_at'])), [
      (RebuildStates.completed, communityRebuildFreshInstallBaseline),
    ]);
    // 첫 동기화로 신고가 생겨도 다시 필요해지지 않는다.
    final later = makeRebuild(facts: (reports: 12, legacyReset: null));
    expect(await later.required(), isFalse);
    expect(await rows(), hasLength(1));
    expect(later.legacyReset, isNull);
  });

  test(
    'a fresh install without an official account is not announced and records nothing',
    () async {
      final rebuild = makeRebuild(namespace: '');
      expect(await rebuild.required(), isFalse);
      expect(await rows(), isEmpty);
      expect(await makeRebuild().required(), isFalse); // 계정을 저장하면 그때 기준선
      expect(await rows(), hasLength(1));
    },
  );

  Future<String> writeExemption(String version) async {
    final personal = await LocalDbService.db;
    return personal.transaction((tx) async {
      final generation = await PersonalRebuildState.ensureGeneration(tx);
      await PersonalRebuildState.writeExemption(tx, generation, {
        'kind': 'restore_current',
        'version': version,
      });
      return generation;
    });
  }

  test(
    'a restored file judged current needs no rebuild and records its own baseline',
    () async {
      expect(
        LocalDbService.pcImportStandardVersion,
        communityRebuildRequiredVersion,
        reason: '복원 면제 기준과 다시 불러오기 기준 버전이 같아야 한다(기준을 올리면 함께 검토)',
      );
      await writeExemption(LocalDbService.pcImportStandardVersion);
      final rebuild = makeRebuild(facts: (reports: 3162, legacyReset: null));
      expect(await rebuild.required(), isFalse);
      expect((await rows()).map((r) => (r['state'], r['confirmed_at'])), [
        (RebuildStates.completed, communityRebuildPcImportBaseline),
      ]);
      // 공유 dataset 이 바뀌어도(전체 재동기화·공유 DB 교체) 면제와 완료는 개인 파일에 있어 그대로다.
      await store.rotateDataset('restore');
      expect(
        await makeRebuild(facts: (reports: 3, legacyReset: null)).required(),
        isFalse,
      );
      expect(await rows(), hasLength(1));
      // 새 개인 세대(복원·되돌리기)에는 옛 면제도 완료도 통하지 않는다.
      final personal = await LocalDbService.db;
      await personal.transaction(PersonalRebuildState.rotateGeneration);
      expect(
        await makeRebuild(facts: (reports: 3, legacyReset: null)).required(),
        isTrue,
      );
    },
  );

  test(
    'a restore mark for an older rebuild standard does not skip a newer one',
    () async {
      await writeExemption('source-rebuild-2000-01-01.1');
      expect(
        await makeRebuild(facts: (reports: 3, legacyReset: null)).required(),
        isTrue,
      );
      expect(await rows(), isEmpty);
    },
  );

  test('existing reports still require the rebuild', () async {
    final rebuild = makeRebuild(facts: (reports: 3, legacyReset: null));
    expect(await rebuild.required(), isTrue);
    expect(await rows(), isEmpty);
  });

  test('a legacy-reset user is guided even with an empty DB', () async {
    final legacy = {
      'from_version': 10,
      'backup': '/data/standalone_reports.db.legacy_v10.1.bak',
    };
    final engine = _FakeEngine();
    final rebuild = makeRebuild(
      facts: (reports: 0, legacyReset: legacy),
      engine: engine,
    );
    expect(await rebuild.required(), isTrue);
    expect(rebuild.legacyReset?['backup'], legacy['backup']);
    expect(
      await makeRebuild(
        facts: (reports: 0, legacyReset: legacy),
        namespace: '',
      ).required(),
      isTrue,
    );
    expect(await rebuild.start(confirmedBy: 'user'), isTrue);
    expect(engine.runs, hasLength(1));
    expect(await rebuild.required(), isFalse);
  });

  test(
    'unreadable personal DB or no facts at all is not a fresh install',
    () async {
      expect(
        await makeRebuild(facts: (reports: null, legacyReset: null)).required(),
        isTrue,
      );
      expect(await makeRebuild(noFacts: true).required(), isTrue);
      expect(await rows(), isEmpty);
    },
  );

  test(
    'retrying preserves the initial backup even after personal data changed',
    () async {
      // 예전: 같은 run 의 재시도가 같은 이름으로 VACUUM INTO 를 다시 해 "output file already exists" 로 실패했다.
      final personal = await LocalDbService.getDbPath();
      final db = await LocalDbService.db;
      await db.insert('reports', {'ID': 'r1'});
      final engine = _FakeEngine()..error = StateError('network down');
      final rebuild = makeRebuild(
        facts: (reports: 1, legacyReset: null),
        engine: engine,
        personalDbPath: () async => personal,
      );
      expect(await rebuild.start(confirmedBy: 'user'), isFalse);
      expect(rebuild.state, RebuildStates.failed);
      final firstBackup = rebuild.job?['backup_ref'] as String?;
      expect(firstBackup, isNotNull);
      expect(File(firstBackup!).existsSync(), isTrue);

      final originalBytes = await File(firstBackup).readAsBytes();
      final modified = await LocalDbService.db;
      await modified.insert('reports', {'ID': 'r2'});
      engine.error = null;
      expect(await rebuild.start(confirmedBy: 'user'), isTrue);
      expect(rebuild.state, RebuildStates.completed);
      expect(
        rebuild.job?['backup_ref'],
        firstBackup,
        reason: '최초 초기화 전 사본을 보존',
      );
      expect(rebuild.job?['backup_check'], 'ok');
      expect(await File(firstBackup).readAsBytes(), originalBytes);
      final copy = await databaseFactoryFfi.openDatabase(
        firstBackup,
        options: OpenDatabaseOptions(readOnly: true),
      );
      expect((await copy.query('reports')).single['ID'], 'r1');
      await copy.close();
    },
  );

  test(
    'a rebuild that is required blocks a normal sync before any network call',
    () async {
      var asked = 0;
      SyncEngine.rebuildBlocks = () async {
        asked++;
        return true;
      };
      final result = await SyncEngine.start(sharing: personalOnlyInTest, fullSync: false);
      expect(asked, 1);
      expect(result.failed, isTrue);
      expect(result.errorMessage, SyncEngine.rebuildBlockedMessage);
      // 막힌 뒤 다시 시작할 수 있다(실행 중 표시가 남지 않음).
      final again = await SyncEngine.start(sharing: personalOnlyInTest, fullSync: true);
      expect(again.errorMessage, SyncEngine.rebuildBlockedMessage);
      expect(asked, 2);
    },
  );

  test(
    'a failing rebuild check also blocks a normal sync (fail-closed)',
    () async {
      SyncEngine.rebuildBlocks = () async =>
          throw StateError('community store unavailable');
      final result = await SyncEngine.start(sharing: personalOnlyInTest, fullSync: false);
      expect(result.failed, isTrue);
      expect(result.errorMessage, SyncEngine.rebuildBlockedMessage);
    },
  );

  test('an empty site list marks the rebuild list as complete', () async {
    final personal = await LocalDbService.db;
    await personal.transaction((tx) async {
      final generation = await PersonalRebuildState.ensureGeneration(tx);
      await PersonalRebuildState.insertJob(
        tx,
        PersonalRebuildState.scopeKey(
          communityRebuildRequiredVersion,
          generation,
          'ns-1',
        ),
        {
          'run_id': 'run-empty',
          'required_version': communityRebuildRequiredVersion,
          'generation': generation,
          'source_account_namespace': 'ns-1',
          'state': RebuildStates.running,
          'updated_at': 't',
          'list_complete': 0,
        },
      );
    });
    await SyncEngine.markRebuildListComplete('run-empty');
    final job = await PersonalRebuildState.readJob(personal, 'run-empty');
    expect(job!['list_complete'], 1);
  });
}
