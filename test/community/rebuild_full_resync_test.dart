// 전체 재동기화는 공유 dataset 만 돌린다. 다시 불러오기 완료·진행 상태는 개인 DB(개인 세대)에 있으므로
// (이슈 152) dataset 회전이 그 상태를 지우거나 되살리지 않는다. `72c1a0a20` 의 요구 — 직전과 같은 계정·버전의
// 완료는 이어지고, 끝나지 않은 run 은 완료로 보이지 않으며, 다른 계정·버전은 이어지지 않는다 — 를 값으로 단언한다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/rebuild_personal_commit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Directory dir;
  late CommunityStore store;
  const namespace = 'synthetic-account';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('full_resync_');
    SharedPreferences.setMockInitialValues({});
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });
  tearDown(() async {
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  CommunityRebuild rebuild({String account = namespace}) {
    final result = CommunityRebuild(
      personalCheck: () async => RebuildPersonalAccess.ready,
      store: store,
      localDatasetId: store.localDatasetId,
      sourceNamespace: () async => account,
      gateFresh: () async => false,
      personalDbFacts: () async => (reports: 3, legacyReset: null),
    );
    addTearDown(result.dispose);
    return result;
  }

  Future<void> seed({
    String state = RebuildStates.completed,
    String account = namespace,
    String version = communityRebuildRequiredVersion,
    String? baseline,
  }) => seedPersonalRebuildJob(
    runId: newUuidV4(),
    namespace: account,
    requiredVersion: version,
    state: state,
    phase: 'done',
    extra: {
      'confirmed_at': baseline,
      'list_complete': state == RebuildStates.completed ? 1 : 0,
    },
  );

  Future<List<Map<String, Object?>>> jobs() => personalRebuildJobRows();

  for (final completion in [
    RebuildStates.completed,
    RebuildStates.completedWithGaps,
    communityRebuildFreshInstallBaseline,
    communityRebuildPcImportBaseline,
    communityRebuildFullResyncBaseline,
  ]) {
    test('full resync keeps $completion without a new row', () async {
      final baseline = RebuildStates.terminalOk.contains(completion)
          ? null
          : completion;
      await seed(
        state: baseline == null ? completion : RebuildStates.completed,
        baseline: baseline,
      );
      final before = await jobs();
      final oldDataset = await store.localDatasetId();
      await CommunityRebuild.rotateForFullResync(
        store,
        sourceNamespace: namespace,
      );
      expect(await store.localDatasetId(), isNot(oldDataset));
      final r = rebuild();
      expect(await r.required(), isFalse);
      expect(await r.required(), isFalse);
      expect(await r.guideAcknowledged(), isTrue);
      expect(await jobs(), before, reason: '개인 완료 행은 그대로이고 새 행이 생기지 않는다');
    });
  }

  for (final state in [
    null,
    RebuildStates.required,
    RebuildStates.paused,
    RebuildStates.failed,
    RebuildStates.validating,
    'abandoned',
  ]) {
    test('unfinished previous scope ($state) never becomes complete', () async {
      if (state != null) await seed(state: state);
      await CommunityRebuild.rotateForFullResync(
        store,
        sourceNamespace: namespace,
      );
      expect(await rebuild().required(), isTrue);
      expect((await jobs()).map((j) => j['state']), [?state]);
    });
  }

  for (final mismatch in ['account', 'version', 'empty-account']) {
    test('rotation does not extend completion to $mismatch', () async {
      await seed(
        account: mismatch == 'account' ? 'another-account' : namespace,
        version: mismatch == 'version'
            ? 'older-required-version'
            : communityRebuildRequiredVersion,
      );
      final account = mismatch == 'empty-account' ? '' : namespace;
      await CommunityRebuild.rotateForFullResync(
        store,
        sourceNamespace: account,
      );
      expect(await rebuild(account: account).required(), isTrue);
      expect(await jobs(), hasLength(1));
    });
  }

  for (final reason in [
    'restore',
    'account_change',
    'pc_import',
    'mode_switch',
  ]) {
    test('shared dataset rotation ($reason) neither erases nor adds state', () async {
      await seed();
      final before = await jobs();
      await store.rotateDataset(reason);
      expect(await rebuild().required(), isFalse);
      expect(await jobs(), before);
    });
  }

  test('a new personal generation (restore/undo) never reuses an old completion', () async {
    await seed();
    final personal = await LocalDbService.db;
    final old = await PersonalRebuildState.generation(personal);
    await personal.transaction(PersonalRebuildState.rotateGeneration);
    expect(await PersonalRebuildState.generation(personal), isNot(old));
    expect(await rebuild().required(), isTrue);
    expect(await rebuild().guideAcknowledged(), isFalse);
    expect(await jobs(), hasLength(1), reason: '옛 세대의 행은 지우지 않고 보존한다');
  });

  test('repeated rotations keep completion and the dataset history format', () async {
    await seed();
    for (var i = 0; i < 3; i++) {
      await CommunityRebuild.rotateForFullResync(
        store,
        sourceNamespace: namespace,
      );
      expect(await rebuild().required(), isFalse);
    }
    final history = (await store.meta('dataset_history'))!;
    expect(RegExp('"reason":"full_resync"').allMatches(history), hasLength(3));
    expect(await jobs(), hasLength(1));
  });

  test('concurrent fresh-install required() calls record exactly one baseline', () async {
    CommunityRebuild fresh() {
      final r = CommunityRebuild(
        personalCheck: () async => RebuildPersonalAccess.ready,
        store: store,
        localDatasetId: store.localDatasetId,
        sourceNamespace: () async => namespace,
        gateFresh: () async => false,
        personalDbFacts: () async => (reports: 0, legacyReset: null),
      );
      addTearDown(r.dispose);
      return r;
    }

    expect(await Future.wait([fresh().required(), fresh().required()]), [false, false]);
    final rows = await jobs();
    expect(rows, hasLength(1));
    expect(rows.single['confirmed_at'], communityRebuildFreshInstallBaseline);
  });
}
