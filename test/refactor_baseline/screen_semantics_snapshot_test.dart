import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/agency_stats.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report_sort.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/file_manager_screen.dart';
import 'package:safetyreport/screens/rating_management_panel.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/file_export_service.dart';
import 'package:safetyreport/services/file_manager_service.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';
import 'package:safetyreport/widgets/report_sort_button.dart';
import 'package:safetyreport/models/search_filter_layout.dart';
import 'package:safetyreport/widgets/search_filter_sheet.dart';
import 'package:safetyreport/widgets/stats_fine_breakdown.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/pump_until.dart';
import '../support/ui_harness.dart';
import 'support/ui_semantics_snapshot_helper.dart';

const _snapshotPath =
    'test/refactor_baseline/snapshots/screen_semantics_snapshot.json';

class _StandaloneProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  bool get isLoading => false;
  @override
  Future<void> refreshAll() async {}
  @override
  Future<void> fetchCategoryReports(String category) async {}
  @override
  Future<void> ensureCategoryReportsLoaded({bool forceRefresh = false}) async {}
  @override
  Future<void> fetchDuplicateReports() async {}
}

class _ExportSource extends FileManagerSource {
  _ExportSource(this.entries);
  final List<ManagedFile> entries;

  @override
  Future<FileInventory> scan() async => FileInventory(entries);

  @override
  Future<List<ManagedFile>> query(
    FileInventory inventory, {
    FileFolder? folder,
    String? parent,
    String search = '',
    FileSort sort = FileSort.recent,
    bool ascending = false,
  }) async => queryManagedFiles(
    entries,
    folder: folder,
    parent: parent,
    search: search,
    sort: sort,
    ascending: ascending,
  );
}

class _ControlledExporter extends FileExportService {
  final result = Completer<Map<Object?, Object?>?>();
  final List<int> progress = [];

  @override
  Future<Map<Object?, Object?>?> export(
    List<ManagedFile> files,
    void Function(int, int) onProgress,
  ) {
    onProgress(1, files.length);
    return result.future;
  }

  @override
  Future<void> cancel() async {}
}

void main() {
  late Directory dir;
  late Map<String, dynamic> expected;

  setUpAll(() async {
    expected =
        jsonDecode(File(_snapshotPath).readAsStringSync())
            as Map<String, dynamic>;
    dir = await prepareSnapshotDatabase();
  });

  setUp(() => prepareSnapshotPlatform());

  tearDownAll(() async {
    await disposeSnapshotDatabase(dir);
  });

  group('기준 화면 semantics 스냅샷', () {
    for (final spec in screenSnapshotSpecs) {
      testWidgets('${spec.id} 라이트·다크', (tester) async {
        final actual = await captureScreenSpec(tester, spec);
        expect(actual, equals(expected[spec.id]));
      });
    }
  });

  group('제품 불변 요소', () {
    testWidgets('상세 시트와 설정에 정부 원문 주소와 비공식 고지가 있다', (tester) async {
      final provider = _StandaloneProvider();
      addTearDown(provider.dispose);
      await pumpScreen(
        tester,
        const Size(360, 2600),
        Brightness.light,
        Scaffold(
          body: ReportDetailSheet(report: longFieldReport(status: '수용')),
        ),
        provider: provider,
      );
      await tester.pumpAndSettle();
      final url = find.byWidgetPredicate(
        (w) =>
            w is SelectableText &&
            w.data == 'https://www.safetyreport.go.kr/',
      );
      expect(url, findsOneWidget);
      expect(find.text('정부 정보 원문 출처'), findsOneWidget);
      expect(
        find.text('이 앱은 안전신문고의 공식 앱이 아니며 행정안전부 또는 정부기관을 대표하지 않습니다.'),
        findsOneWidget,
      );
      expect(
        find.text('안전신문고 데이터를 사용자의 편의를 위해 조회·정리해 보여주는 비공식 도구입니다.'),
        findsOneWidget,
      );

      await resetScreen(tester);
      final settingsProvider = _DemoSettingsProvider();
      addTearDown(settingsProvider.dispose);
      SharedPreferences.setMockInitialValues({
        'appMode': 'standalone',
        'standaloneUsername': 'demo',
      });
      await pumpScreen(
        tester,
        const Size(412, 4000),
        Brightness.dark,
        const SettingsScreen(),
        provider: settingsProvider,
      );
      await tester.pumpAndSettle();
      expect(find.text('안전신문고 공식 사이트 열기'), findsOneWidget);
      expect(
        find.text('이 앱은 안전신문고의 공식 앱이 아니며 행정안전부 또는 정부기관을 대표하지 않습니다.'),
        findsOneWidget,
      );
    });

    testWidgets('확정 과태료와 추정 과태료를 다른 표기로 나눠 보여 준다', (tester) async {
      const row = AgencyStatRow(
        agency: '합성 기관',
        person: '',
        total: 4,
        fines: 3,
        finesPct: 75,
        warnings: 0,
        warningsPct: 0,
        rejects: 1,
        rejectsPct: 25,
        unconfirmed: 0,
        unconfirmedPct: 0,
        totalFineAmount: 1234000,
        fineAmountUnknown: 1,
        estimatedFineAmount: 50000,
        estimatedFineCount: 1,
      );
      await pumpScreen(
        tester,
        const Size(360, 400),
        Brightness.light,
        const MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: EdgeInsets.all(12),
              child: StatsFineBreakdown(row: row),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('확정 1,234,000원 (2건)'), findsOneWidget);
      expect(find.text('금액 미확인 1건'), findsOneWidget);
      expect(find.text('추정'), findsOneWidget);
      expect(find.text('50,000원 (1건)'), findsOneWidget);
      expect(find.text('1,284,000원'), findsNothing);
    });

    testWidgets('설정에 2.8.0 자동 별점 카드가 있다', (tester) async {
      SharedPreferences.setMockInitialValues({
        'appMode': 'standalone',
        'standaloneUsername': 'demo',
      });
      final provider = _DemoSettingsProvider();
      addTearDown(provider.dispose);
      await pumpScreen(
        tester,
        const Size(412, 4000),
        Brightness.light,
        const SettingsScreen(),
        provider: provider,
      );
      await tester.pumpAndSettle();
      expect(find.text('동기화 후 자동 별점'), findsOneWidget);
      expect(
        find.text(
          '켜고 규칙을 추가하면, 직접 동기화할 때 아직 별점을 주지 않은 신고에 자동으로 별점을 보내요.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('별점 탭에 규칙대로 별점 주기 일괄 버튼이 있다', (tester) async {
      final provider = _StandaloneProvider();
      addTearDown(provider.dispose);
      await pumpScreen(
        tester,
        const Size(360, 800),
        Brightness.light,
        const Scaffold(body: RatingManagementPanel()),
        provider: provider,
      );
      await pumpUntil(
        tester,
        () => find.text('규칙대로 별점 주기').evaluate().isNotEmpty,
        reason: 'rating bulk button',
      );
      expect(find.byKey(const ValueKey('rating-apply-auto-rules')), findsOneWidget);
      expect(find.text('규칙대로 별점 주기'), findsOneWidget);
    });

    testWidgets('보완 요청 목록은 보완요청일 정렬과 오래된 요청부터를 고를 수 있다', (tester) async {
      ReportSort chosen = ReportSort.defaults;
      await pumpScreen(
        tester,
        const Size(420, 800),
        Brightness.light,
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: ReportSortButton(
                sort: ReportSort.defaults,
                supplementMode: true,
                onChanged: (value) => chosen = value,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('reportSortButton')));
      await tester.pumpAndSettle();
      expect(find.text('보완요청 정렬'), findsOneWidget);
      expect(find.text('오래된 요청부터'), findsOneWidget);
      expect(find.text('보완요청일'), findsOneWidget);
      await tester.tap(find.text('오래된 요청부터'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('적용'));
      await tester.pumpAndSettle();
      expect(
        chosen,
        const ReportSort(
          field: ReportSortField.supplementRequestedAt,
          ascending: true,
        ),
      );
    });

    testWidgets('검색 필터 기본 배치는 차량번호·신고번호·처리기관 순서다', (tester) async {
      SearchFilterLayoutStore.resetCache();
      final provider = ReportProvider();
      addTearDown(provider.dispose);
      await pumpScreen(
        tester,
        const Size(420, 2400),
        Brightness.light,
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showSearchFilterSheet(
                  context,
                  provider: provider,
                ),
                child: const Text('열기'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('열기'));
      await tester.pumpAndSettle();
      final labels = tester
          .widgetList<TextField>(find.byType(TextField))
          .map((field) => field.decoration?.labelText)
          .whereType<String>()
          .toList();
      expect(labels, ['차량번호', '신고번호', '처리기관']);
      expect(
        tester.getTopLeft(find.text('신고번호')).dy,
        lessThan(tester.getTopLeft(find.text('처리상태')).dy),
      );
      expect(
        tester.getTopLeft(find.text('처리상태')).dy,
        lessThan(tester.getTopLeft(find.text('처리기관')).dy),
      );
      expect(find.text('조건 더 보기'), findsOneWidget);
    });

    for (final (label, result, expectedMessage)
        in <(String, Map<Object?, Object?>?, String)>[
          ('성공', {'exported': 2, 'failed': 0}, '2개 내보냈어요'),
          (
            '일부 실패',
            {
              'exported': 1,
              'failed': 1,
              'errors': ['fixture failure'],
            },
            '1개는 내보내지 못했어요: fixture failure',
          ),
          (
            '취소',
            {'exported': 2, 'failed': 0, 'cancelled': true},
            '2개 내보냈어요 · 취소됨',
          ),
        ]) {
      testWidgets('파일 내보내기 $label 안내', (tester) async {
        final exporter = _ControlledExporter();
        await pumpScreen(
          tester,
          const Size(360, 800),
          Brightness.light,
          Scaffold(
            body: FileManagerScreen(
              folder: FileFolder.raw,
              source: _ExportSource([
                snapshotFile('A.json', FileFolder.raw),
                snapshotFile('B.json', FileFolder.raw),
              ]),
              exporter: exporter,
              reportLoader: (_) async => null,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.longPress(find.text('A.json'));
        await tester.tap(find.text('전체 선택'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('내보내기'));
        await tester.pump();
        exporter.result.complete(result);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.textContaining(expectedMessage), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
      });
    }

    testWidgets('파일 내보내기 권한 거절 안내', (tester) async {
      final exporter = _ControlledExporter();
      await pumpScreen(
        tester,
        const Size(360, 800),
        Brightness.light,
        Scaffold(
          body: FileManagerScreen(
            folder: FileFolder.raw,
            source: _ExportSource([
              snapshotFile('A.json', FileFolder.raw),
            ]),
            exporter: exporter,
            reportLoader: (_) async => null,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('A.json'));
      await tester.tap(find.text('전체 선택'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('내보내기'));
      await tester.pump();
      exporter.result.completeError(
        StateError('저장 권한이 거절되었습니다'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(
        find.text('내보내지 못했어요. 저장 위치와 파일 권한을 확인해 주세요.'),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 5));
    });
  });
}

class _DemoSettingsProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  bool get isStandaloneDemo => true;
  @override
  String get standaloneUsername => 'demo';
  @override
  bool get isLoading => false;
  @override
  Future<void> refreshAll() async {}
  @override
  Future<void> fetchSummary() async {}
}
