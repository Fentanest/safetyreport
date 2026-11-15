import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late Directory dir;
  late CommunityStore store;
  const namespace = 'synthetic-account';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('full_resync_');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });
  tearDown(() async {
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
  }) async {
    await store.db.insert('rebuild_jobs', {
      'run_id': newUuidV4(),
      'required_version': version,
      'local_dataset_id': await store.localDatasetId(),
      'source_account_namespace': account,
      'state': state,
      'confirmed_at': baseline,
      'updated_at': isoUtc(DateTime.now()),
    });
  }

  Future<List<Map<String, Object?>>> currentRows() async => store.db.query(
    'rebuild_jobs',
    where: 'local_dataset_id=?',
    whereArgs: [await store.localDatasetId()],
  );

  for (final legacy in [false, true]) {
    for (final completion in [
      RebuildStates.completed,
      RebuildStates.completedWithGaps,
      communityRebuildFreshInstallBaseline,
      communityRebuildPcImportBaseline,
      communityRebuildFullResyncBaseline,
    ]) {
      test(
        '${legacy ? "2.6.0 recovery" : "rotation"} carries $completion once',
        () async {
          final baseline = RebuildStates.terminalOk.contains(completion)
              ? null
              : completion;
          await seed(
            state: baseline == null ? completion : RebuildStates.completed,
            baseline: baseline,
          );
          final old = await store.localDatasetId();
          if (legacy) {
            await store.rotateDataset('full_resync');
            expect(await currentRows(), isEmpty);
            // 앱 재시작: 저장된 이력만으로 복구한다.
            await CommunityStore.closeForTest(store.path);
            store = await CommunityStore.open(scopeRoot: '${store.path}.scope', 
              path: store.path,
              factory: databaseFactoryFfi,
            );
          } else {
            await CommunityRebuild.rotateForFullResync(
              store,
              sourceNamespace: namespace,
            );
            expect(await currentRows(), hasLength(1));
          }
          final r = rebuild();
          expect(await r.required(), isFalse);
          expect(await r.required(), isFalse);
          expect(await r.guideAcknowledged(), isTrue);
          final row = (await currentRows()).single;
          expect(row['confirmed_at'], communityRebuildFullResyncBaseline);
          expect(row['state'], RebuildStates.completed);
          expect(row['list_complete'], 1);
          expect(jsonDecode(row['counts_json'] as String), {
            'baseline': communityRebuildFullResyncBaseline,
          });
          expect(
            await store.db.query(
              'rebuild_jobs',
              where: 'local_dataset_id=?',
              whereArgs: [old],
            ),
            hasLength(1),
          );
        },
      );
    }
  }

  for (final state in [
    null,
    RebuildStates.required,
    RebuildStates.paused,
    RebuildStates.failed,
    RebuildStates.validating,
    'abandoned',
  ]) {
    test('unfinished previous scope ($state) never carries', () async {
      if (state != null) await seed(state: state);
      await CommunityRebuild.rotateForFullResync(
        store,
        sourceNamespace: namespace,
      );
      expect(await currentRows(), isEmpty);
      expect(await rebuild().required(), isTrue);
      expect(await currentRows(), isEmpty);
    });
  }

  for (final legacy in [false, true]) {
    for (final mismatch in ['account', 'version', 'empty-account']) {
      test('${legacy ? "recovery" : "rotation"} rejects $mismatch', () async {
        await seed(
          account: mismatch == 'account' ? 'another-account' : namespace,
          version: mismatch == 'version'
              ? 'older-required-version'
              : communityRebuildRequiredVersion,
        );
        final account = mismatch == 'empty-account' ? '' : namespace;
        if (legacy) {
          await store.rotateDataset('full_resync');
        } else {
          await CommunityRebuild.rotateForFullResync(
            store,
            sourceNamespace: account,
          );
        }
        expect(await rebuild(account: account).required(), isTrue);
        expect(await currentRows(), isEmpty);
      });
    }
  }

  for (final reason in [
    'restore',
    'account_change',
    'pc_import',
    'mode_switch',
  ]) {
    test('does not carry across $reason', () async {
      await seed();
      await store.rotateDataset(reason);
      expect(await rebuild().required(), isTrue);
      expect(await currentRows(), isEmpty);
    });
  }

  test('only the immediate predecessor can supply a baseline', () async {
    await seed();
    await store.rotateDataset('restore');
    await store.rotateDataset('full_resync');
    expect(await rebuild().required(), isTrue);
    expect(await currentRows(), isEmpty);
  });

  test(
    'repeated new rotations carry completion and keep history format',
    () async {
      await seed();
      for (var i = 0; i < 3; i++) {
        await CommunityRebuild.rotateForFullResync(
          store,
          sourceNamespace: namespace,
        );
        expect(await rebuild().required(), isFalse);
      }
      final history =
          jsonDecode((await store.meta('dataset_history'))!) as List;
      expect(history, hasLength(3));
      for (final row in history) {
        expect((row as Map).keys.toSet(), {
          'dataset_id',
          'reason',
          'rotated_at',
        });
      }
      expect(await store.db.query('rebuild_jobs'), hasLength(4));
    },
  );

  test('recovery does not overwrite an existing unfinished job', () async {
    await seed();
    await store.rotateDataset('full_resync');
    await seed(state: RebuildStates.paused);
    expect(await rebuild().required(), isTrue);
    expect((await currentRows()).single['state'], RebuildStates.paused);
  });

  test('concurrent recovery records a single baseline', () async {
    await seed();
    await store.rotateDataset('full_resync');
    expect(await Future.wait([rebuild().required(), rebuild().required()]), [
      false,
      false,
    ]);
    expect(await currentRows(), hasLength(1));
  });

  test('failed baseline insert rolls back dataset and history', () async {
    await seed();
    final old = await store.localDatasetId();
    await store.db.execute(
      "CREATE TRIGGER reject_carry BEFORE INSERT ON rebuild_jobs WHEN NEW.confirmed_at='full_resync_carry' BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END",
    );
    await expectLater(
      CommunityRebuild.rotateForFullResync(store, sourceNamespace: namespace),
      throwsA(isA<DatabaseException>()),
    );
    expect(await store.localDatasetId(), old);
    expect(await store.meta('dataset_history'), '[]');
    expect(await store.db.query('rebuild_jobs'), hasLength(1));
  });
}
