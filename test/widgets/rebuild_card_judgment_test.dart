// RC 316 폴드: 첫 316 기동에서 판정이 끝나기 전의 빈 rebuild 객체가 대시보드에 「시작 대기」 카드로 그려졌다.
// 판정은 runner 에 붙이지 않은 객체로 먼저 하고, 판정이 「필요」로 끝난 뒤에만 카드([시작])가 보여야 한다.
// 원인·재현: .team/reports/RCA-FOLD-REBUILD-316-opus.md, .team/reports/rca-fold-rebuild-316-opus/.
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
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/community_rebuild_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/widgets/rebuild_progress_card.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/rebuild_personal_commit.dart' show personalRebuildJobRows, seedPersonalRebuildJob;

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

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('rebuild_card_judgment_');
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    CommunityRebuild.exclusiveWait = const Duration(milliseconds: 200);
  });
  tearDown(() async {
    CommunityRebuild.exclusiveWait = const Duration(seconds: 3);
    CommunityRebuildGuard.active = false;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  /// 2.7.17 이 남긴 상태: 공유 DB 의 완료 run 과 안내 확인, 개인 DB 의 신고(새 설치 아님). 개인 rebuild_v2 행은 없다.
  Future<void> seed2717Completed() async {
    final ds = await store.localDatasetId();
    final ns = datasetKeyForOfficialId('user1');
    await store.db.insert('rebuild_jobs', {
      'run_id': 'run-2717',
      'required_version': communityRebuildRequiredVersion,
      'local_dataset_id': ds,
      'source_account_namespace': ns,
      'state': RebuildStates.completed,
      'phase': 'done',
      'confirmed_at': '2026-11-01T00:00:00Z',
      'started_at': '2026-11-01T00:00:00Z',
      'updated_at': '2026-11-01T01:00:00Z',
      'completed_at': '2026-11-01T01:00:00Z',
      'list_complete': 1,
      'counts_json': '{}',
    });
    await store.setMeta(
      '$communityRebuildGuideAckPrefix$communityRebuildRequiredVersion|$ds|$ns',
      '2026-11-01T00:00:00Z',
    );
    await LocalDbService.upsertReport(
      Report.fromJson({'ID': 'r-1', '신고명': 'synthetic fixture', '상태': '처리완료'}),
      'other',
      '',
    );
  }

  final card = find.byKey(const Key('rebuildProgressCard'));
  final home = find.text('HOME-SCREEN');

  Future<({StandaloneRebuildRunner runner, List<int> done})> launch(
    WidgetTester tester,
  ) async {
    final done = <int>[0];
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
            home: StandaloneRebuildGate(
              runner: runner,
              lockRetryDelay: Duration.zero,
              onDone: () => done[0]++,
              home: Scaffold(
                body: ListView(
                  children: [
                    RebuildProgressCard(runner: runner),
                    const Text('HOME-SCREEN'),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    });
    return (runner: runner, done: done);
  }

  Future<void> pumpUntil(WidgetTester tester, bool Function() cond) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 400; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await tester.pump();
        if (cond()) break;
      }
    });
  }

  testWidgets('control: no other worker → card never shows, the completed run is adopted', (tester) async {
    await tester.runAsync(seed2717Completed);
    final l = await launch(tester);
    var cardSeen = false;
    await pumpUntil(tester, () {
      if (card.evaluate().isNotEmpty) cardSeen = true;
      return l.done[0] > 0;
    });
    expect(l.done[0], 1);
    expect(cardSeen, isFalse);
    expect(find.byType(StandaloneRebuildGuideScreen), findsNothing);
    expect((await tester.runAsync(personalRebuildJobRows))!, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
    l.runner.dispose();
  });

  testWidgets('another worker holds the personal lease at the first 316 start: home opens with no card and no [시작]', (tester) async {
    await tester.runAsync(() async {
      await seed2717Completed();
      expect(await store.acquireLease('personal_sync', 'other-worker', const Duration(minutes: 5)), isTrue);
    });
    final l = await launch(tester);
    var cardSeen = false;
    await pumpUntil(tester, () {
      if (card.evaluate().isNotEmpty) cardSeen = true;
      return home.evaluate().isNotEmpty;
    });
    // 판정 보류로 홈은 먼저 열리지만, 판정 전 객체를 붙이지 않으므로 카드도 [시작]도 없다.
    expect(home, findsOneWidget, reason: '판정 보류로 홈이 먼저 열렸다');
    expect(cardSeen, isFalse, reason: '판정 중에 카드가 떠서는 안 된다');
    expect(card, findsNothing);
    expect(find.text('시작 대기'), findsNothing);
    expect(find.byKey(const Key('rebuildCardResume')), findsNothing);
    expect(find.text('시작'), findsNothing);
    expect(l.done[0], 0, reason: '판정은 아직 끝나지 않았다');
    expect(l.runner.current, isNull, reason: '판정 전에는 runner 에 붙이지 않는다');
    expect((await tester.runAsync(personalRebuildJobRows))!, isEmpty, reason: '인계는 아직 안 됐다');

    // 다른 일꾼이 끝나면 인계가 되고 판정이 「필요 없음」으로 끝난다. 카드는 끝까지 없어야 한다.
    await tester.runAsync(() => store.releaseLease('personal_sync', 'other-worker'));
    await pumpUntil(tester, () => l.done[0] > 0);
    final jobs = (await tester.runAsync(personalRebuildJobRows))!;
    expect(cardSeen, isFalse);
    expect(card, findsNothing);
    expect(l.done[0], 1);
    expect(jobs, hasLength(1));
    expect(jobs.single.toString(), contains('run-2717'));
    await tester.pumpWidget(const SizedBox.shrink());
    l.runner.dispose();
  });

  testWidgets('deferRebuild path: home first, no card while the judgment is pending', (tester) async {
    await tester.runAsync(() async {
      await seed2717Completed();
      expect(await store.acquireLease('personal_sync', 'other-worker', const Duration(minutes: 5)), isTrue);
    });
    final defer = ValueNotifier<bool>(true);
    final provider = _StandaloneProvider();
    final gate = CommunityGate(
      store: store,
      sharingStartup: SharingStartupPhase.ready,
      appMode: () => 'standalone',
      configStatus: () => 'ok',
    );
    final runner = StandaloneRebuildRunner();
    final done = <int>[0];
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ReportProvider>.value(value: provider),
            ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ],
          child: MaterialApp(
            home: ValueListenableBuilder<bool>(
              valueListenable: defer,
              builder: (_, d, _) => StandaloneRebuildGate(
                runner: runner,
                deferRebuild: d,
                onDone: () => done[0]++,
                home: Scaffold(
                  body: ListView(
                    children: [
                      RebuildProgressCard(runner: runner),
                      const Text('HOME-SCREEN'),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    });
    await pumpUntil(tester, () => home.evaluate().isNotEmpty);
    expect(card, findsNothing, reason: '미루는 동안에는 판정도 카드도 없다');

    defer.value = false; // 공유 저장소 준비 → 판정 시작(홈은 이미 보인다)
    await tester.runAsync(() async {
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await tester.pump();
      }
    });
    expect(card, findsNothing, reason: '판정 중에는 카드가 없어야 한다');
    expect(find.text('시작 대기'), findsNothing);
    expect(find.byKey(const Key('rebuildCardResume')), findsNothing);
    expect(done[0], 0, reason: '판정은 아직 끝나지 않았다');
    expect(runner.current, isNull);

    await tester.runAsync(() => store.releaseLease('personal_sync', 'other-worker'));
    await pumpUntil(tester, () => done[0] > 0);
    expect(card, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    runner.dispose();
  });

  testWidgets('a real requirement still attaches after judgment and shows the card on home', (tester) async {
    await tester.runAsync(() async {
      final ns = datasetKeyForOfficialId('user1');
      final generation = await seedPersonalRebuildJob(
        runId: 'paused-run',
        namespace: ns,
        state: RebuildStates.paused,
        phase: 'collect',
        updatedAt: '2026-12-01T00:00:00Z',
        extra: {'last_error': 'user_paused', 'list_complete': 1},
      );
      final personal = await LocalDbService.db;
      await personal.transaction((tx) async {
        await PersonalRebuildState.acknowledge(
          tx,
          PersonalRebuildState.scopeKey(
            communityRebuildRequiredVersion,
            generation,
            ns,
          ),
          '2026-12-01T00:00:00Z',
        );
      });
    });
    final l = await launch(tester);
    await pumpUntil(tester, () => l.done[0] > 0);
    expect(l.done[0], 1);
    expect(card, findsOneWidget, reason: '실제로 필요하면 판정 뒤 카드가 보인다');
    expect(find.text('일시정지됨'), findsOneWidget);
    expect(find.text('이어서 진행'), findsOneWidget);
    expect(find.text('시작'), findsNothing, reason: '이미 run 이 있으면 [시작]이 아니다');
    expect(l.runner.current, isNotNull);
    expect(l.runner.visible, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    l.runner.dispose();
  });
}
