import '../support/pump_until.dart';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/models/report_sort.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/widgets/local_paged_report_list.dart';
import '../../tool/large_data_fixture.dart';

void main() {
  testWidgets(
    'changing sort returns from next page to page one and scrolls to top',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'appMode': 'standalone',
        'standaloneUsername': 'fixture',
        'standalonePhoneNumber': 'fixture',
        'standaloneExcludeWithdraw': false,
        'standaloneUseRepresentativeRecords': false,
      });
      late Directory dir;
      final provider = ReportProvider();
      await tester.runAsync(() async {
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;
        dir = await Directory.systemTemp.createTemp('sort-scroll-');
        await databaseFactory.setDatabasesPath(dir.path);
        await seedLargeDataFixture(await LocalDbService.db, 2100);
        await provider.init();
      });
      addTearDown(() async {
        provider.dispose();
        await LocalDbService.closeDb();
        await dir.delete(recursive: true);
      });
      var sort = ReportSort.defaults;
      await tester.pumpWidget(
        ChangeNotifierProvider<ReportProvider>.value(
          value: provider,
          child: MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) => Column(
                  children: [
                    TextButton(
                      onPressed: () => setState(
                        () => sort = const ReportSort(
                          field: ReportSortField.reportDate,
                          ascending: true,
                        ),
                      ),
                      child: const Text('change sort'),
                    ),
                    Expanded(
                      child: LocalPagedReportList(
                        category: 'traffic',
                        sort: sort,
                        itemBuilder: (_, r) =>
                            SizedBox(height: 70, child: Text(r.id)),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> ready() async {
        await pumpUntil(
          tester,
          () =>
              find.byType(LinearProgressIndicator).evaluate().isEmpty &&
              find.byType(CustomScrollView).evaluate().isNotEmpty,
          reason: 'list loaded',
        );
      }

      await ready();
      await tester.tap(find.byTooltip('다음 페이지'));
      await tester.pump();
      await ready();
      expect(find.textContaining('2 / 4 페이지'), findsOneWidget);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -350));
      await tester.pumpAndSettle();
      final controller = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      expect(controller.offset, greaterThan(0));
      await tester.tap(find.text('change sort'));
      await tester.pump();
      await ready();
      expect(find.textContaining('1 / 4 페이지'), findsOneWidget);
      expect(controller.offset, 0);
      await tester.runAsync(() async {
        final db = await LocalDbService.db;
        await db.transaction((_) async {});
      });
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'non-empty filter without async lookups does not deadlock next-page prefetch',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'appMode': 'standalone',
        'standaloneUsername': 'fixture',
        'standalonePhoneNumber': 'fixture',
        'standaloneExcludeWithdraw': false,
        'standaloneUseRepresentativeRecords': false,
      });
      late Directory dir;
      final provider = ReportProvider();
      await tester.runAsync(() async {
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;
        dir = await Directory.systemTemp.createTemp('sort-no-lookup-');
        await databaseFactory.setDatabasesPath(dir.path);
        await seedLargeDataFixture(await LocalDbService.db, 2100);
        await provider.init();
      });
      addTearDown(() async {
        provider.dispose();
        await LocalDbService.closeDb();
        await dir.delete(recursive: true);
      });
      var sort = ReportSort.defaults;
      const filter = ReportFilter(reportDateStart: '2020-01-01');
      await tester.pumpWidget(
        ChangeNotifierProvider<ReportProvider>.value(
          value: provider,
          child: MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) => Column(
                  children: [
                    TextButton(
                      onPressed: () => setState(
                        () => sort = const ReportSort(
                          field: ReportSortField.reportDate,
                          ascending: true,
                        ),
                      ),
                      child: const Text('change sort'),
                    ),
                    Expanded(
                      child: LocalPagedReportList(
                        category: 'traffic',
                        sort: sort,
                        filter: filter,
                        itemBuilder: (_, r) =>
                            SizedBox(height: 70, child: Text(r.id)),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> ready() async {
        await pumpUntil(
          tester,
          () =>
              find.byType(LinearProgressIndicator).evaluate().isEmpty &&
              find.byType(CustomScrollView).evaluate().isNotEmpty,
          reason: 'list loaded',
        );
      }

      await ready();
      await tester.tap(find.byTooltip('다음 페이지'));
      await tester.pump();
      await ready();
      expect(find.textContaining('2 / 4 페이지'), findsOneWidget);
      await tester.tap(find.text('change sort'));
      await tester.pump();
      await ready();
      // 비동기 lookup 이 없는 필터는 트랜잭션 안에서 동기로 질의를 완성해야 한다.
      // 완료된 Future 를 await 하면 FakeAsync microtask 에서 멈춰 아래 트랜잭션이
      // sqflite 락을 영원히 기다린다.
      await tester.runAsync(() async {
        final db = await LocalDbService.db;
        await db.transaction((_) async {});
      });
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
    },
  );
}
