import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import 'package:safetyreport/widgets/external_link.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('동의 버튼 종류(설정 > 신고내용 공유)', () {
    test('정상이면 동의 내용 보기만 항상 보인다', () {
      expect(consentEntryKind('ok', false), ConsentEntryKind.view);
    });
    test('다시 동의가 필요하면 공유 동의 확인을 강조한다', () {
      expect(consentEntryKind('consent_required', false), ConsentEntryKind.needsConsent);
      expect(consentEntryKind('server_consent_required', false), ConsentEntryKind.needsConsent);
      expect(consentEntryKind('kakao_required', false), ConsentEntryKind.needsConsent);
    });
    test('서버 연결 대기·확인 전이면 동의가 아니라 다시 확인으로 안내한다', () {
      expect(consentEntryKind('verification_required', false), ConsentEntryKind.waiting);
      expect(consentEntryKind('ok', true), ConsentEntryKind.waiting);
    });
  });

  group('외부 링크 열기 실패', () {
    Future<BuildContext> pump(WidgetTester t) async {
      late BuildContext ctx;
      await t.pumpWidget(MaterialApp(
        home: Scaffold(body: Builder(builder: (c) { ctx = c; return const SizedBox(); })),
      ));
      return ctx;
    }

    testWidgets('열지 못하면 안내를 보이고 주소를 복사한다', (t) async {
      String? copied;
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
        if (c.method == 'Clipboard.setData') copied = (c.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final ctx = await pump(t);
      final r = await openExternalOrCopy(ctx, Uri.parse('https://example.com/a'), launcher: (_) async => false);
      await t.pump();
      expect(r, isFalse);
      expect(copied, 'https://example.com/a');
      expect(find.textContaining('브라우저를 열지 못했어요'), findsOneWidget);
    });

    testWidgets('예외가 나도 같은 안내를 보인다', (t) async {
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (c) async => null);
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final ctx = await pump(t);
      await openExternalOrCopy(ctx, Uri.parse('https://example.com/'), launcher: (_) async => throw Exception('x'));
      await t.pump();
      expect(find.textContaining('브라우저를 열지 못했어요'), findsOneWidget);
    });

    testWidgets('열리면 안내가 없다', (t) async {
      final ctx = await pump(t);
      expect(await openExternalOrCopy(ctx, Uri.parse('https://example.com/'), launcher: (_) async => true), isTrue);
      await t.pump();
      expect(find.textContaining('열지 못했어요'), findsNothing);
    });
  });
}
