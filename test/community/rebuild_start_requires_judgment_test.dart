// 판정을 거치지 않고 붙은 rebuild 객체(옛 경로)가 [시작]을 받아도 실제 수집 run 을 만들지 않아야 한다.
// `_execute` 는 job 이 없으면 지금 `required()` 를 다시 확인하고, 필요 없으면(면제만 있는 범위) 새 run 을 만들지 않는다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/rebuild_personal_commit.dart' show personalRebuildJobRows;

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
    dir = await Directory.systemTemp.createTemp('rebuild_start_recheck_');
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

  CommunityRebuild make(_Engine engine) {
    final r = CommunityRebuild(
      store: store,
      localDatasetId: store.localDatasetId,
      sourceNamespace: () async => ns,
      gateFresh: () async => true,
      personalCheck: () async => RebuildPersonalAccess.ready,
      engine: engine,
      manifestCheck: () async => const ManifestResult(ManifestStatus.ok),
      personalDbPath: LocalDbService.getDbPath,
      personalDbFacts: () async => (reports: 3, legacyReset: null),
    );
    addTearDown(r.dispose);
    return r;
  }

  test('start() with no job re-checks required and creates no collection run for a PC-import exemption', () async {
    // 구판 pc_import 면제만 개인 상태에 있고 run 머리는 없는 범위(옛 [시작] 경로가 실제 수집을 시작할 수 있던 조건).
    final personal = await LocalDbService.db;
    await personal.transaction((tx) async {
      final generation = await PersonalRebuildState.ensureGeneration(tx);
      await PersonalRebuildState.writeExemption(tx, generation, {
        'kind': 'pc_import_current',
        'version': communityRebuildRequiredVersion,
      });
    });
    expect(await personalRebuildJobRows(), isEmpty);

    final engine = _Engine();
    final rebuild = make(engine);
    expect(await rebuild.start(confirmedBy: 'user'), isTrue);

    expect(engine.runs, isEmpty, reason: '면제만 있는 범위에서 실제 수집 run 을 시작하지 않는다');
    final jobs = await personalRebuildJobRows();
    expect(
      jobs.where((j) => '${j['run_id']}'.startsWith('run-')),
      isEmpty,
      reason: '새 수집 run 행이 생기지 않는다',
    );
  });

  test('start() with no job still starts the collection when the rebuild really is required', () async {
    // 신고가 있는 기존 설치 + 인계·면제 근거 없음 → 판정은 필요.
    await LocalDbService.upsertReport(
      Report.fromJson({'ID': 'r-1', '신고명': 'synthetic fixture', '상태': '처리완료'}),
      'other',
      '',
    );
    final engine = _Engine();
    final rebuild = make(engine);
    expect(await rebuild.required(), isTrue);

    expect(await rebuild.start(confirmedBy: 'user'), isTrue);
    expect(engine.runs, hasLength(1), reason: '필요한 경우에는 새 run 을 시작한다');
    final jobs = await personalRebuildJobRows();
    expect(jobs.where((j) => '${j['run_id']}'.startsWith('run-')), hasLength(1));
  });
}
