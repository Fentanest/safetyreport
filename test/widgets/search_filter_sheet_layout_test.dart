import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/search_filter_layout.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/widgets/search_filter_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SearchFilterLayoutStore.resetCache();
  });

  Future<void> openSheet(
    WidgetTester tester,
    ReportProvider provider, {
    ReportFilter? initialFilter,
    ValueChanged<ReportFilter>? onApply,
  }) async {
    tester.view.physicalSize = const Size(420, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSearchFilterSheet(
                context,
                provider: provider,
                initialFilter: initialFilter,
                onApply: onApply,
              ),
              child: const Text('열기'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('열기'));
    await tester.pumpAndSettle();
  }

  List<String> labels(WidgetTester tester) => tester
      .widgetList<TextField>(find.byType(TextField))
      .map((field) => field.decoration?.labelText)
      .whereType<String>()
      .toList();

  Future<void> tapLayoutEditor(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('search-filter-edit-layout')));
    await tester.pumpAndSettle();
  }

  Future<void> toggleSlot(WidgetTester tester, String name) async {
    final checkbox = find.byKey(ValueKey('search-filter-layout-check-$name'));
    await tester.ensureVisible(checkbox);
    await tester.tap(checkbox);
    await tester.pumpAndSettle();
  }

  testWidgets('기본 구성은 기존 주요 4칸과 조건 더 보기 순서를 유지한다', (tester) async {
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await openSheet(tester, provider);

    expect(labels(tester), ['차량번호', '신고번호', '처리기관']);
    expect(find.text('처리상태'), findsOneWidget);
    expect(find.text('ID'), findsNothing);
    expect(find.text('조건 더 보기'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('신고번호')).dy,
      lessThan(tester.getTopLeft(find.text('처리상태')).dy),
    );
    expect(
      tester.getTopLeft(find.text('처리상태')).dy,
      lessThan(tester.getTopLeft(find.text('처리기관')).dy),
    );
  });

  testWidgets('편집한 주요 검색 구성과 순서가 저장되고 다시 열어도 유지된다', (tester) async {
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await openSheet(tester, provider);
    await tapLayoutEditor(tester);

    expect(find.text('주요 검색 편집'), findsWidgets);
    expect(find.textContaining('체크한 항목은 주요 검색에 바로 보이고'), findsOneWidget);

    // 신고번호를 조건 더 보기로 내리고, 신고내용·위반장소를 주요 검색으로 올린다.
    await toggleSlot(tester, 'reportNumber');
    await toggleSlot(tester, 'reportContent');
    await toggleSlot(tester, 'location');
    // 위반장소를 신고내용보다 위로 올린다.
    final up = find.byKey(const ValueKey('search-filter-layout-up-location'));
    await tester.ensureVisible(up);
    await tester.tap(up);
    await tester.pumpAndSettle();

    await tester.tap(find.text('저장'));
    await tester.pumpAndSettle();

    expect(labels(tester), ['차량번호', '처리기관', '위반장소', '신고내용']);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(AppPrefsKeys.searchFilterPrimarySlots), [
      'carNumber',
      'statuses',
      'agency',
      'location',
      'reportContent',
    ]);

    // 시트를 닫고 캐시를 비운 뒤 다시 열어 저장값에서 복원되는지 본다.
    await tester.ensureVisible(find.text('검색 적용'));
    await tester.tap(find.text('검색 적용'));
    await tester.pumpAndSettle();
    SearchFilterLayoutStore.resetCache();
    await tester.tap(find.text('열기'));
    await tester.pumpAndSettle();

    expect(labels(tester), ['차량번호', '처리기관', '위반장소', '신고내용']);
    await tester.tap(find.byKey(const ValueKey('search-filter-more')));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, '신고번호'), findsOneWidget);
  });

  testWidgets('주요 검색에만 값이 있으면 조건 더 보기는 접힌 채로 둔다', (tester) async {
    SharedPreferences.setMockInitialValues({
      'searchFilterPrimarySlotsV1': [
        'carNumber',
        'location',
        'statuses',
        'agency',
      ],
    });
    SearchFilterLayoutStore.resetCache();
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await openSheet(
      tester,
      provider,
      initialFilter: const ReportFilter(location: '서울'),
    );

    expect(find.text('조건 더 보기'), findsOneWidget);
    expect(find.widgetWithText(TextField, '위반장소'), findsOneWidget);
    expect(find.text('ID'), findsNothing);
  });

  testWidgets('조건 더 보기로 내린 항목에 값이 있으면 자동으로 펼친다', (tester) async {
    SharedPreferences.setMockInitialValues({
      'searchFilterPrimarySlotsV1': [
        'carNumber',
        'statuses',
        'agency',
        'location',
      ],
    });
    SearchFilterLayoutStore.resetCache();
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await openSheet(
      tester,
      provider,
      initialFilter: const ReportFilter(reportNumber: '12345'),
    );

    expect(find.text('조건 접기'), findsOneWidget);
    expect(find.widgetWithText(TextField, '신고번호'), findsOneWidget);
  });

  testWidgets('기본 구성으로를 누르면 기본 주요 4칸 선택으로 돌아간다', (tester) async {
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await openSheet(tester, provider);
    await tapLayoutEditor(tester);

    await toggleSlot(tester, 'reportNumber');
    await toggleSlot(tester, 'location');
    await tester.tap(find.text('기본 구성으로'));
    await tester.pumpAndSettle();

    bool checked(String name) =>
        tester
            .widget<Checkbox>(
              find.byKey(ValueKey('search-filter-layout-check-$name')),
            )
            .value ??
        false;
    expect(checked('carNumber'), isTrue);
    expect(checked('reportNumber'), isTrue);
    expect(checked('statuses'), isTrue);
    expect(checked('agency'), isTrue);
    expect(checked('location'), isFalse);

    await tester.tap(find.text('저장'));
    await tester.pumpAndSettle();
    expect(labels(tester), ['차량번호', '신고번호', '처리기관']);
  });

  testWidgets('주요 검색을 모두 해제하려 하면 1개 이상 남기라고 안내한다', (tester) async {
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await openSheet(tester, provider);
    await tapLayoutEditor(tester);

    await toggleSlot(tester, 'reportNumber');
    await toggleSlot(tester, 'statuses');
    await toggleSlot(tester, 'agency');
    await toggleSlot(tester, 'carNumber');

    expect(find.text('주요 검색 항목은 1개 이상 남겨 주세요.'), findsOneWidget);
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey('search-filter-layout-check-carNumber')),
          )
          .value,
      isTrue,
    );
  });
}
