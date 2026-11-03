import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/ownership_upload_card.dart';
import 'package:safetyreport/community/ownership/support_summary.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import '../community/ownership/support_summary_test.dart'
    show blocked, summary, inquiry;

void main() {
  testWidgets(
    'required copy, buttons, no pause override or other-owner identifiers',
    (tester) async {
      var queries = 0, inquiries = 0, exports = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OwnershipUploadCard(
              control: AccountUploadControl.parse(blocked()),
              onInquiry: () => inquiries++,
              onSummary: () => exports++,
              onRefresh: () => queries++,
            ),
          ),
        ),
      );
      expect(find.text('공유 업로드가 보류되었습니다'), findsOneWidget);
      expect(find.textContaining('기기의 신고 자료는 삭제되지 않습니다.'), findsOneWidget);
      expect(find.text('문의 ID: $inquiry'), findsOneWidget);
      expect(find.text(ownershipPublicAttachmentGuide), findsOneWidget);
      expect(ownershipPublicAttachmentGuide, contains('스크린샷'));
      expect(ownershipPublicAttachmentGuide, contains('저장소 관리자'));
      expect(ownershipPublicAttachmentGuide, isNot(contains('누구나 삭제')));
      expect(find.text('차단 해제'), findsNothing);
      await tester.tap(find.text('문의하기'));
      await tester.tap(find.text('마스킹 요약 저장·공유'));
      await tester.tap(find.text('상태 다시 확인'));
      expect([inquiries, exports, queries], [1, 1, 1]);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'preview optional field removal, all evidence removal, cancellation',
    (tester) async {
      OwnershipSupportSummary? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await previewOwnershipSummary(
                  context,
                  OwnershipSupportSummary.parse(summary()),
                );
              },
              child: const Text('preview'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('preview'));
      await tester.pumpAndSettle();
      expect(find.text(ownershipPublicAttachmentGuide), findsOneWidget);
      await tester.tap(find.text('신고 날짜'));
      await tester.pumpAndSettle();
      final text = tester
          .widgetList<SelectableText>(find.byType(SelectableText))
          .map((w) => w.data ?? '')
          .join();
      expect(text, isNot(contains('report_day')));
      expect(text, contains('content_fingerprint'));
      await tester.tap(find.text('마스킹 근거 1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('이 요약 사용'));
      await tester.pumpAndSettle();
      expect(result!.evidence, isEmpty);
      result = null;
      await tester.tap(find.text('preview'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('취소'));
      await tester.pumpAndSettle();
      expect(result, isNull);
    },
  );
}
