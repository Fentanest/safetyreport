import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/report_list_screen.dart';
import 'package:safetyreport/screens/report_management_screen.dart';
import 'package:safetyreport/screens/duplicate_management_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/widgets/local_paged_report_list.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../tool/large_data_fixture.dart';

// main.dart와 같은 resumed -> checkAutoSyncOnResume 연결. 실제 Provider/SQLite를
// 사용하되 demo 설정으로 로그인·동기화·사진 backfill 없이 refreshAll만 실행한다.
class _ResumeObserver with WidgetsBindingObserver {
  _ResumeObserver(this.provider);
  final ReportProvider provider;
  Future<void>? resumed;
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      resumed = provider.checkAutoSyncOnResume();
    }
  }
}

Future<void> _ready(WidgetTester tester) async {
  for (var i = 0; i < 300; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 16));
    if (!LocalDbService.hasBackgroundWork &&
        find.byType(LinearProgressIndicator).evaluate().isEmpty &&
        find.byType(CustomScrollView).evaluate().isNotEmpty) {
      return;
    }
  }
  fail('page did not finish');
}

Future<ReportProvider> _fixture(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({
    'appMode': 'standalone',
    'standaloneUsername': 'fixture',
    'standalonePhoneNumber': 'fixture',
    'standaloneDemoMode': true,
    'standaloneExcludeWithdraw': false,
    'standaloneUseRepresentativeRecords': false,
  });
  final p = ReportProvider();
  late Directory dir;
  await tester.runAsync(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('detail-scroll-');
    await databaseFactory.setDatabasesPath(dir.path);
    final db = await LocalDbService.db;
    await seedLargeDataFixture(db, 900);
    // 각 분류·별점·감시·중복차량에 충분한 합성 행을 둔다.
    await db.rawUpdate(
      "UPDATE reports SET category = CASE CAST(substr(ID,9) AS INTEGER)%5 WHEN 0 THEN 'traffic' WHEN 1 THEN 'parking' WHEN 2 THEN 'safety' WHEN 3 THEN 'living' ELSE 'other' END, 처리상태='수용', 감시목록='Y', 차량번호=printf('12가%04d', CAST(substr(ID,9) AS INTEGER)/3)",
    );
    await p.init();
    await p.refreshAll(); // stamp를 먼저 확정한 뒤 변경 없는 복귀도 검증한다.
  });
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    // 실패 경로에서도 fake clock 안의 prefetch를 끝낸 뒤 실제 SQLite를 닫는다.
    for (var i = 0; i < 300 && LocalDbService.hasBackgroundWork; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(LocalDbService.hasBackgroundWork, isFalse);
    p.dispose();
    await tester.runAsync(() async {
      await LocalDbService.closeDb();
      await dir.delete(recursive: true);
    });
  });
  return p;
}

Finder _rows() => find.byWidgetPredicate(
  (w) =>
      w.key is ValueKey<String> &&
      (w.key! as ValueKey<String>).value.startsWith('row:'),
);
Widget _row(BuildContext context, Report r) => SizedBox(
  key: ValueKey('row:${r.id}'),
  height: 65 + int.parse(r.id.substring(8)) % 3 * 25,
  child: TextButton(
    onPressed: () => showReportDetailSheet(context, r),
    child: Text(r.id),
  ),
);

void main() {
  for (final config in [
    (category: 'traffic', scope: '', grouped: false),
    (category: 'parking', scope: '', grouped: false),
    (category: 'safety', scope: '', grouped: false),
    (category: 'living', scope: '', grouped: false),
    (category: 'other', scope: '', grouped: false),
    (category: 'all', scope: 'duplicates', grouped: true),
    (category: 'all', scope: 'rating', grouped: false),
    (category: 'all', scope: 'watchlist', grouped: false),
  ]) {
    testWidgets(
      'resume preserves ${config.category}/${config.scope} with sheet and new rows',
      (tester) async {
        final p = await _fixture(tester);
        final observer = _ResumeObserver(p);
        tester.binding.addObserver(observer);
        addTearDown(() => tester.binding.removeObserver(observer));
        var visible = true;
        var filter = const ReportFilter();
        late StateSetter change;
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: p,
            child: MaterialApp(
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) {
                    change = setState;
                    return TickerMode(
                      enabled: visible,
                      child: Offstage(
                        offstage: !visible,
                        child: LocalPagedReportList(
                          category: config.category,
                          scope: config.scope,
                          groupPage: config.grouped,
                          filter: filter,
                          itemBuilder: _row,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await _ready(tester);
        if (config.scope == 'rating' || config.grouped) {
          await tester.tap(find.byTooltip('다음 페이지'));
          await tester.pump();
          await _ready(tester);
          expect(find.textContaining('2 /'), findsOneWidget);
        }
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -650));
        await tester.pumpAndSettle();
        final viewport = tester.getRect(find.byType(CustomScrollView));
        final anchor = _rows()
            .evaluate()
            .map((e) => find.byWidget(e.widget))
            .firstWhere(
              (f) =>
                  tester.getRect(f).top >= viewport.top &&
                  tester.getRect(f).bottom < viewport.bottom,
            );
        final key = tester.widget(anchor).key!;
        final y = tester.getTopLeft(anchor).dy;
        final controller = tester
            .widget<CustomScrollView>(find.byType(CustomScrollView))
            .controller!;
        final offset = controller.offset;
        await tester.tap(
          find.descendant(of: anchor, matching: find.byType(TextButton)),
        );
        for (
          var i = 0;
          i < 100 && find.byType(ReportDetailSheet).evaluate().isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(find.byType(ReportDetailSheet), findsOneWidget);
        final revision = p.dataRevision;
        await tester.runAsync(() async {
          for (final state in [
            AppLifecycleState.inactive,
            AppLifecycleState.hidden,
            AppLifecycleState.paused,
            AppLifecycleState.hidden,
            AppLifecycleState.inactive,
            AppLifecycleState.resumed,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
          }
          await observer.resumed;
        });
        await tester.pumpAndSettle();
        expect(p.dataRevision, revision);
        expect(controller.offset, offset);
        final keepSheetOpen = config.category == 'traffic';
        if (!keepSheetOpen) {
          Navigator.of(tester.element(find.byType(ReportDetailSheet))).pop();
          await tester.pumpAndSettle();
        }
        expect(tester.getTopLeft(find.byKey(key)).dy, closeTo(y, 0.1));

        // 복귀 중 자료 변경: 새 신고가 정렬 맨 앞에 들어오고 기존 신고도 갱신된다.
        await tester.runAsync(() async {
          final db = await LocalDbService.db;
          await db.rawInsert(
            "INSERT INTO reports(ID, 신고번호, category, 신고명, 처리상태, 차량번호, 감시목록) SELECT 'fixture-999999999', 'SPP-999999999', category, '새 합성 신고', '수용', 차량번호, 'Y' FROM reports WHERE ID=?",
            [(key as ValueKey<String>).value.substring(4)],
          );
          if (config.scope == 'watchlist') {
            final batch = db.batch();
            for (var i = 0; i < 205; i++) {
              batch.rawInsert(
                "INSERT INTO reports(ID, 신고번호, category, 신고명, 처리상태, 감시목록) VALUES (?, ?, 'traffic', '새 합성 신고', '수용', 'Y')",
                ['fixture-${900000000 + i}', 'SPP-${900000000 + i}'],
              );
            }
            await batch.commit(noResult: true);
          }
          await db.rawUpdate("UPDATE reports SET 담당자='갱신 담당자' WHERE ID=?", [
            key.value.substring(4),
          ]);
        });
        await tester.runAsync(() async {
          for (final state in [
            AppLifecycleState.inactive,
            AppLifecycleState.hidden,
            AppLifecycleState.paused,
            AppLifecycleState.hidden,
            AppLifecycleState.inactive,
            AppLifecycleState.resumed,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
          }
          await observer.resumed;
        });
        await tester.pump();
        await _ready(tester);
        expect(p.dataRevision, greaterThan(revision));
        expect(tester.getTopLeft(find.byKey(key)).dy, closeTo(y, 0.1));

        if (keepSheetOpen) {
          expect(find.byType(ReportDetailSheet), findsOneWidget);
          Navigator.of(tester.element(find.byType(ReportDetailSheet))).pop();
          await tester.pumpAndSettle();
          expect(tester.getTopLeft(find.byKey(key)).dy, closeTo(y, 0.1));
        }

        // 알림 등 숨은 하단 탭에서 revision 변경 후 복귀해도 동일 카드가 보인다.
        change(() => visible = false);
        await tester.pump();
        p.markDataChanged();
        await tester.pump();
        change(() => visible = true);
        await tester.pump();
        await _ready(tester);
        expect(tester.getTopLeft(find.byKey(key)).dy, closeTo(y, 0.1));
        change(() => filter = const ReportFilter(name: '합성'));
        await tester.pump();
        await _ready(tester);
        expect(controller.offset, 0);
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(LocalDbService.closeDb);
      },
    );
  }

  testWidgets('six real category tabs retain their page state on return', (
    tester,
  ) async {
    final p = await _fixture(tester);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: p,
        child: const MaterialApp(home: ReportListScreen()),
      ),
    );
    await _ready(tester);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -600));
    await tester.pumpAndSettle();
    final controller = tester
        .widget<CustomScrollView>(find.byType(CustomScrollView))
        .controller!;
    final offset = controller.offset;
    // 이동 전후 필터/정렬 변경 없이 먼 분류까지 갔다 돌아온다.
    await tester.tap(find.text('기타').first);
    await tester.pump(const Duration(milliseconds: 400));
    await _ready(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.text('교통위반').first);
    await tester.pump(const Duration(milliseconds: 400));
    await _ready(tester);
    await tester.pumpAndSettle();
    expect(controller.hasClients, isTrue);
    expect(controller.offset, offset);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(LocalDbService.closeDb);
  });

  testWidgets(
    'management duplicate list keeps its viewport across tab switches and refreshAll',
    (tester) async {
      final p = await _fixture(tester);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: p,
          child: const MaterialApp(
            home: ReportManagementScreen(initialTabIndex: 2),
          ),
        ),
      );
      final panel = find.byType(DuplicateManagementPanel);
      final list = find.descendant(of: panel, matching: find.byType(ListView));
      for (var i = 0; i < 200 && list.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(list, findsOneWidget);
      await tester.drag(list, const Offset(0, -400));
      await tester.pumpAndSettle();
      final position = tester
          .state<ScrollableState>(
            find.descendant(of: list, matching: find.byType(Scrollable)),
          )
          .position;
      final offset = position.pixels;
      expect(offset, greaterThan(0));
      await tester.runAsync(p.refreshAll);
      await tester.pump();
      expect(position.pixels, offset);
      await tester.tap(find.text('별점').first);
      await tester.pump(const Duration(milliseconds: 400));
      await _ready(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.text('중복 신고').first);
      await tester.pumpAndSettle();
      expect(list, findsOneWidget);
      expect(position.pixels, offset);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(LocalDbService.closeDb);
    },
  );

  testWidgets(
    'refresh at the top preserves padding and does not start a settling jump',
    (tester) async {
      final p = await _fixture(tester);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: p,
          child: MaterialApp(
            home: Scaffold(
              body: LocalPagedReportList(
                category: 'traffic',
                itemBuilder: _row,
              ),
            ),
          ),
        ),
      );
      await _ready(tester);
      final first = _rows().first;
      final key = tester.widget(first).key!;
      final y = tester.getTopLeft(first).dy;
      p.markDataChanged();
      await tester.pump();
      await _ready(tester);
      expect(tester.getTopLeft(find.byKey(key)).dy, closeTo(y, 0.1));
      await tester.runAsync(() async {
        final db = await LocalDbService.db;
        await db.rawInsert(
          "INSERT INTO reports(ID, 신고번호, category, 신고명, 처리상태) VALUES ('fixture-999999999', 'SPP-999999999', 'traffic', '새 합성 신고', '수용')",
        );
        await p.refreshAll();
      });
      await tester.pump();
      await _ready(tester);
      expect(tester.getTopLeft(find.byKey(key)).dy, closeTo(y, 0.1));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.byKey(key)).dy, closeTo(y, 0.1));
    },
  );
}
