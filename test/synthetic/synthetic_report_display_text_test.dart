import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/utils/report_display_text.dart';
import 'package:safetyreport/widgets/report_list_card.dart';

// 합성 자료로 실DB 전용 시험(test/real_data/report_display_text_real_test.dart)의
// 요구를 기본 실행에서 지킨다. 실제 신고 내용·번호·개인정보 없음.

Report _syntheticReport(String name) => Report.fromJson({
  'ID': 'synthetic-text-1',
  '신고번호': 'SYN-0001',
  '신고명': name,
  '신고내용': '합성 본문',
  'category': 'traffic',
});

Future<void> _pumpCard(
  WidgetTester tester,
  Report report,
  Brightness brightness,
  double scale,
) async {
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.build(brightness),
      home: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: Scaffold(
          body: ListView(
            children: [
              ReportListCard(
                report: report,
                selectionMode: false,
                isSelected: false,
                onTap: () {},
                onLongPress: () {},
                metaItems: const [],
              ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  test('합성 문구의 엔터티·br만 복원하고 본문 개행과 꺾쇠 문구를 보존한다', () {
    const raws = [
      // 손으로 만든 모양: 엔터티·br·개행·꺾쇠·빈 줄·한글·특수문자·긴 본문.
      '서울시 &quot;합성로&quot; 12 &lt;3층&gt;에서\n두 번째 줄',
      '첫 줄<br>둘째 줄<BR/>셋째 줄<br />넷째 줄',
      '꺾쇠는 태그가 아니다: <div> 그대로 &amp; 유지',
      '작은따옴표 &apos;와 &#39;는 둘 다 복원',
      'CRLF 유지\r\n다음 줄과 CR 유지\r다음 줄',
      '빈 줄 유지\n\n다음 단락, 한글·특수문자 ★→← 123',
      '이중 복원 금지: &amp;lt;는 &lt;까지만',
      '엔터티 없는 평문은 그대로: 보도블록 파손 신고합니다!',
    ];
    const entities = {
      '&quot;': '"',
      '&apos;': "'",
      '&#39;': "'",
      '&lt;': '<',
      '&gt;': '>',
      '&amp;': '&',
    };
    final br = RegExp(r'<br\s*/?>', caseSensitive: false);
    final entity = RegExp(r'&(?:quot|apos|lt|gt|amp|#39);');
    var entityHit = 0, brHit = 0, angleHit = 0;
    for (final raw in raws) {
      final shown = reportDisplayText(raw);
      final expected = raw
          .replaceAll(br, '\n')
          .replaceAllMapped(entity, (m) => entities[m[0]]!);
      expect(shown, expected, reason: '표시 변환이 한 번 치환 규칙과 다름');
      if (entity.hasMatch(raw)) entityHit++;
      if (br.hasMatch(raw)) brHit++;
      for (final m in RegExp(r'<[^>]+>').allMatches(raw)) {
        if (br.hasMatch(m[0]!)) continue;
        expect(shown.contains(m[0]!), isTrue, reason: '꺾쇠 문구가 사라짐');
        angleHit++;
      }
      expect(
        '\n'.allMatches(shown).length,
        '\n'.allMatches(raw).length + br.allMatches(raw).length,
        reason: '기존 본문 개행을 늘리거나 줄이면 안 됨',
      );
    }
    expect(entityHit > 0 && brHit > 0 && angleHit > 0, isTrue);
  });

  test('합성 제목의 빈 줄만 미리보기에서 제거하고 상세용 제목은 유지한다', () {
    const raws = [
      '첫 줄\n\n둘째 줄',
      '\n\n앞 빈 줄 제목\n뒷 내용',
      '빈 줄 없는 제목은 그대로',
      '여러\n\n\n빈 줄\n사이 내용',
      '  \n공백 줄\n다음 줄',
    ];
    var blankHit = 0;
    final lineEnd = RegExp(r'\r\n|\r|\n');
    for (final raw in raws) {
      final shown = reportDisplayText(raw);
      final preview = reportTitlePreview(raw);
      expect(
        preview,
        shown.split(lineEnd).where((l) => l.trim().isNotEmpty).join('\n'),
        reason: '비어있지 않은 줄을 변경하면 안 됨',
      );
      if (shown
          .split(lineEnd)
          .any((l) => l.trim().isEmpty && shown.trim().isNotEmpty)) {
        blankHit++;
        expect(preview.contains('\n\n'), isFalse);
      }
      // 상세용 제목은 빈 줄을 유지한다.
      expect(shown.contains('\n\n') || !raw.contains('\n\n'), isTrue);
    }
    expect(blankHit > 0, isTrue);
  });

  test('긴 합성 본문도 한 번만 복원하고 개행 수를 유지한다', () {
    final raw = List.generate(
      40,
      (i) => '합성 $i행 &quot;인용&quot; <메모> 끝<br>다음',
    ).join('\n');
    final shown = reportDisplayText(raw);
    expect('\n'.allMatches(shown).length, '\n'.allMatches(raw).length + 40);
    expect(shown.contains('&quot;'), isFalse);
    expect(shown.contains('<메모>'), isTrue);
    expect(shown.contains('"인용"'), isTrue);
  });

  for (final brightness in Brightness.values) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('합성 빈 줄 제목 카드 렌더 ${brightness.name}/$scale', (
        tester,
      ) async {
        final errors = <FlutterErrorDetails>[];
        final oldHandler = FlutterError.onError;
        FlutterError.onError = errors.add;
        try {
          const name = '합성 제목 첫 줄\n\n합성 제목 둘째 줄';
          final report = _syntheticReport(name);
          final expected = reportTitlePreview(name);
          expect(expected, '합성 제목 첫 줄\n합성 제목 둘째 줄');
          await _pumpCard(tester, report, brightness, scale);
          final titles = tester
              .widgetList<Text>(find.byType(Text))
              .where((t) => t.data == expected && t.maxLines == 2);
          expect(titles.length, 1, reason: '카드에 표시용 제목이 없음');
          expect(report.name, name, reason: '모델 원문 변경 금지');
          expect(errors, isEmpty, reason: '합성 제목 카드 렌더 오류');
          await tester.pumpWidget(const SizedBox.shrink());
        } finally {
          FlutterError.onError = oldHandler;
        }
      });
    }
  }
}
