import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/data_editor_screen.dart';
import 'package:safetyreport/services/report_filter_spec.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/search_filter_sheet.dart';

// 합성 자료로 실DB 전용 시험(test/widgets/real_report_text_input_test.dart)의
// 요구를 기본 실행에서 지킨다. 실제 신고 내용·번호·개인정보 없음.

// 손으로 만든 모양: 개행·인용부호·꺾쇠·특수문자·한글을 섞은 합성 문구.
const _multilineA = '합성 첫 줄 "인용"\n합성 둘째 줄 <메모>\n합성 셋째 줄 ★';
const _multilineB = '합성 앞줄\r\n합성 뒷줄 &quot;모양&quot; · →끝';
const _numberA = 'SYN-2026-0042';
const _numberB = '합성번호 12AB';
const _editorA = '합성 수정 첫 줄\n합성 수정 둘째 줄 "인용" <메모>';
const _editorB = '합성 한 줄 수정문 ★';

Future<void> _openSearch(
  WidgetTester tester,
  ReportProvider provider,
  ValueChanged<ReportFilter> onApply,
) async {
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  late BuildContext context;
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.build(Brightness.light),
      home: Builder(
        builder: (c) {
          context = c;
          return const Scaffold();
        },
      ),
    ),
  );
  expect(provider.isConfigured, isFalse);
  showSearchFilterSheet(context, provider: provider, onApply: onApply);
  await tester.pumpAndSettle();
}

String _queryValue(ReportFilter filter, String field) => switch (field) {
  '신고명' => filter.name,
  '신고내용' => filter.reportContent,
  '처리내용' => filter.processContent,
  '별점사유' => filter.ratingCause,
  _ => filter.reportNumber,
};

Future<void> _checkSearchField(
  WidgetTester tester,
  String field,
  String text,
) async {
  final provider = ReportProvider();
  addTearDown(provider.dispose);
  ReportFilter? applied;
  await _openSearch(tester, provider, (value) => applied = value);
  final more = find.byKey(const ValueKey('search-filter-more'));
  await tester.ensureVisible(more);
  await tester.tap(more);
  await tester.pumpAndSettle();
  final input = find.byKey(ValueKey('search-input-$field'));
  await tester.ensureVisible(input);
  await tester.enterText(input, text);
  await tester.pump();
  final widget = tester.widget<TextField>(input);
  expect(widget.controller!.text, text);
  expect(widget.minLines, 1);
  expect(widget.maxLines, 3);
  expect(widget.keyboardType, TextInputType.multiline);
  await tester.testTextInput.receiveAction(TextInputAction.search);
  await tester.pumpAndSettle();
  expect(applied != null, isTrue);
  expect(_queryValue(applied!, field), text.trim());
  expect(ReportFilterSpec.matchesText(text, _queryValue(applied!, field)), isTrue);
  expect(find.byType(SearchFilterSheet), findsNothing);
}

Future<void> _checkReportNumber(
  WidgetTester tester,
  String text,
) async {
  final provider = ReportProvider();
  addTearDown(provider.dispose);
  ReportFilter? applied;
  await _openSearch(tester, provider, (value) => applied = value);
  final input = find.byKey(const ValueKey('search-input-신고번호'));
  await tester.enterText(input, text);
  expect(tester.widget<TextField>(input).maxLines, 1);
  await tester.testTextInput.receiveAction(TextInputAction.search);
  await tester.pumpAndSettle();
  expect(applied?.reportNumber, text.trim());
}

Future<void> _checkEditorField(
  WidgetTester tester,
  String field,
  String text,
) async {
  final controller = TextEditingController(text: text);
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.build(Brightness.dark),
      home: Scaffold(
        body: ReportEditorTextField(
          field: field,
          controller: controller,
          decoration: InputDecoration(labelText: field),
        ),
      ),
    ),
  );
  final input = find.byKey(ValueKey('editor-input-$field'));
  await tester.enterText(input, text);
  await tester.pump();
  expect(
    tester.testTextInput.setClientArgs?['inputAction'],
    'TextInputAction.newline',
  );
  expect(controller.text, text);
  expect(tester.takeException(), isNull);
  await tester.pumpWidget(const SizedBox.shrink());
}

void main() {
  for (final field in ['신고명', '신고내용', '처리내용', '별점사유']) {
    testWidgets('합성 $field 개행 A를 검색 제출까지 보존한다', (tester) async {
      await _checkSearchField(tester, field, _multilineA);
    });
    testWidgets('합성 $field 개행 B를 검색 제출까지 보존한다', (tester) async {
      await _checkSearchField(tester, field, _multilineB);
    });
  }

  testWidgets('합성 신고번호 A의 단일행 검색 동선을 유지한다', (tester) async {
    await _checkReportNumber(tester, _numberA);
  });
  testWidgets('합성 신고번호 B의 단일행 검색 동선을 유지한다', (tester) async {
    await _checkReportNumber(tester, _numberB);
  });

  for (final field in ['신고내용', '처리내용', '첨부사진', '첨부파일', '위반법규']) {
    testWidgets('합성 $field 수정 입력 A는 줄바꿈 키와 원문을 유지한다', (
      tester,
    ) async {
      await _checkEditorField(tester, field, _editorA);
    });
    testWidgets('합성 $field 수정 입력 B는 줄바꿈 키와 원문을 유지한다', (
      tester,
    ) async {
      await _checkEditorField(tester, field, _editorB);
    });
  }
}
