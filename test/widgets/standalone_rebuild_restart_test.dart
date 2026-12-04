// 이슈 152 — 정상 앱 조립(prepare 주입 없음)으로 공유 DB 를 T2a·T2b·T3 방식으로 바꾼 뒤 두 번 다시 켠다.
// 완료 두 종(완료·누락 수락 완료)은 안내 0·전체 수집 0·개인 행과 raw SHA 보존·일반 동기화 허용이어야 한다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/community/rebuild/standalone_rebuild_runner.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/community_rebuild_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/rebuild_personal_commit.dart';

class _StandaloneProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  bool get isStandaloneDemo => false;
  @override
  String get standaloneUsername => 'user1';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Directory dir;
  late CommunityStore store;
  const completions = [RebuildStates.completed, RebuildStates.completedWithGaps];

  var scopeSeq = 0;
  Future<CommunityStore> openShared() => CommunityStore.open(
    scopeRoot: '${dir.path}/community.db.scope${scopeSeq++}',
    path: '${dir.path}/community.db',
    factory: databaseFactoryFfi,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('rebuild_restart_');
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(dir.path);
    store = await openShared();
  });
  tearDown(() async {
    CommunityRebuildGuard.active = false;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<void> shareChange(String kind) async {
    final path = store.path;
    switch (kind) {
      case 'T2a': // 공유 DB 를 새 ID 로 다시 만든다.
        await store.rotateDataset('restore');
      case 'T2b': // 공유 DB 파일을 지우고 새로 만든다.
        await CommunityStore.closeForTest(path);
        for (final s in ['', '-wal', '-shm', '-journal']) {
          final f = File('$path$s');
          if (await f.exists()) await f.delete();
        }
        store = await openShared();
      case 'T3': // 공유 DB 를 옆에 치우고 다른 파일로 시작한다.
        await CommunityStore.closeForTest(path);
        await File(path).rename('$path.moved');
        store = await openShared();
    }
  }

  Future<String> fingerprint() async {
    final db = await LocalDbService.db;
    return jsonEncode([
      await db.query('reports', orderBy: 'ID'),
      await db.query('report_detail_raw', columns: ['ID', 'raw_sha256'], orderBy: 'ID'),
    ]);
  }

  Future<({int guides, int done})> launch(WidgetTester tester) async {
    var done = 0;
    final provider = _StandaloneProvider();
    final gate = CommunityGate(
      store: store,
      sharingStartup: SharingStartupPhase.ready,
      appMode: () => 'standalone',
      configStatus: () => 'ok',
    );
    final runner = StandaloneRebuildRunner();
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ReportProvider>.value(value: provider),
            ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ],
          child: MaterialApp(
            home: StandaloneRebuildGate(runner: runner, onDone: () => done++),
          ),
        ),
      );
      for (var i = 0; i < 400; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await tester.pump();
        if (done > 0 || find.byType(StandaloneRebuildGuideScreen).evaluate().isNotEmpty) break; // 조건 대기(부하 flake 방지)
      }
    });
    final guides = find.byType(StandaloneRebuildGuideScreen).evaluate().length;
    await tester.pumpWidget(const SizedBox.shrink());
    runner.dispose();
    return (guides: guides, done: done);
  }

  for (final completion in completions) {
    for (final kind in ['T2a', 'T2b', 'T3']) {
      testWidgets('$completion after $kind: no guide, no collection, rows kept, two restarts', (
        tester,
      ) async {
        await tester.runAsync(() async {
          await seedPersonalRebuildJob(
            runId: 'done-run',
            namespace: datasetKeyForOfficialId('user1'),
            state: completion,
            phase: 'done',
            extra: {
              'list_complete': 1,
              'completed_at': '2026-11-30T00:00:00Z',
              if (completion == RebuildStates.completedWithGaps) 'gaps_accepted_at': '2026-11-30T00:00:00Z',
            },
          );
          await saveSyntheticRebuildCommit(null, 'done-run', 'r-1');
          final personal = await LocalDbService.db;
          await personal.transaction((tx) async {
            final g = (await PersonalRebuildState.generation(tx))!;
            await PersonalRebuildState.acknowledge(
              tx,
              PersonalRebuildState.scopeKey(communityRebuildRequiredVersion, g, datasetKeyForOfficialId('user1')),
              '2026-11-30T00:00:00Z',
            );
          });
        });
        final before = (await tester.runAsync(fingerprint))!;
        final jobsBefore = (await tester.runAsync(personalRebuildJobRows))!;
        await tester.runAsync(() => shareChange(kind));
        for (var restart = 0; restart < 2; restart++) {
          final r = (await tester.runAsync(() async => null, ) , await launch(tester)).$2;
          expect(r.guides, 0, reason: '안내를 다시 보이지 않는다(재기동 $restart)');
          expect(r.done, 1);
          expect((await tester.runAsync(fingerprint))!, before);
          expect(await tester.runAsync(personalRebuildJobRows), jobsBefore, reason: '새 run·기준선이 생기지 않는다');
        }
        final provider = _StandaloneProvider();
        final blocked = await tester.runAsync(
          () => standaloneRebuild(store, provider).required(),
        );
        expect(blocked, isFalse, reason: '일반 동기화가 다시 불러오기 때문에 막히지 않는다');
      });
    }
  }

  testWidgets('a restore (new generation) shows the guide again exactly because there is no proof', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await seedPersonalRebuildJob(
        runId: 'done-run',
        namespace: datasetKeyForOfficialId('user1'),
        state: RebuildStates.completed,
        phase: 'done',
        extra: {'list_complete': 1},
      );
      await saveSyntheticRebuildCommit(null, 'done-run', 'r-1'); // 신고가 있어 새 설치가 아니다
      final personal = await LocalDbService.db;
      await personal.transaction(PersonalRebuildState.rotateGeneration);
    });
    final r = await launch(tester);
    expect(r.guides, 1);
  });

  testWidgets('replacing the shared store inside one session re-judges with the new store (same runner, no database_closed)', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await seedPersonalRebuildJob(
        runId: 'done-run',
        namespace: datasetKeyForOfficialId('user1'),
        state: RebuildStates.completed,
        phase: 'done',
        extra: {'list_complete': 1},
      );
      await saveSyntheticRebuildCommit(null, 'done-run', 'r-1');
      final personal = await LocalDbService.db;
      await personal.transaction((tx) async {
        final g = (await PersonalRebuildState.generation(tx))!;
        await PersonalRebuildState.acknowledge(
          tx,
          PersonalRebuildState.scopeKey(communityRebuildRequiredVersion, g, datasetKeyForOfficialId('user1')),
          '2026-11-30T00:00:00Z',
        );
      });
    });
    final runner = StandaloneRebuildRunner();
    addTearDown(runner.dispose);
    final provider = _StandaloneProvider();
    Future<int> pumpWith(CommunityStore shared) async {
      var done = 0;
      final gate = CommunityGate(
        store: shared,
        sharingStartup: SharingStartupPhase.ready,
        appMode: () => 'standalone',
        configStatus: () => 'ok',
      );
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ReportProvider>.value(value: provider),
              ChangeNotifierProvider<CommunityGate>.value(value: gate),
            ],
            child: MaterialApp(
              home: StandaloneRebuildGate(runner: runner, onDone: () => done++),
            ),
          ),
        );
        for (var i = 0; i < 400; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
          if (done > 0 || find.byType(StandaloneRebuildGuideScreen).evaluate().isNotEmpty) break; // 조건 대기(부하 flake 방지)
        }
      });
      expect(find.byType(StandaloneRebuildGuideScreen), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      return done;
    }

    expect(await pumpWith(store), 1);
    // 같은 세션에서 공유 store 를 닫고 새로 연다(T2 격리·changedFamily). 같은 runner 를 그대로 쓴다.
    await tester.runAsync(() => shareChange('T2b'));
    expect(await pumpWith(store), 1, reason: '닫힌 store 를 쥔 옛 객체를 재사용하면 database_closed 로 실패한다');
  });
}
