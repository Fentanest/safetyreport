// 검수 2회차 P3: 공유 카드의 '신고 내용 다시 보내기'는 판정 서비스가 없을 때 조용히 막히지
// 않는다. 판정 인자는 비어 있을 수 없고(사유를 가진 값), 사유와 실패를 화면에 보인다.
// (예전: 서비스가 없으면 버튼의 onPressed가 null — 눌러도 아무 일도, 아무 안내도 없었다.)
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';

Future<CommunityPanelData> _holds({
  CommunityServerUploadClient? serverClient,
}) async => const CommunityPanelData(
  clientMode: false,
  rawBackfill: {
    'state': 'holds',
    'stats': {'total': 1, 'available': 1, 'holds': 1},
  },
);

void main() {
  late List<String> lines;

  setUp(() {
    lines = [];
    RuntimeDiagnostics.sink = lines.add;
  });

  tearDown(() => RuntimeDiagnostics.sink = null);

  Future<void> pumpAndRetry(
    WidgetTester tester,
    UploadPanelSharing sharing,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CommunityUploadPanelHost(sharing: sharing, loader: _holds),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ExpansionTile));
    await tester.pumpAndSettle();
    final retry = find.widgetWithText(TextButton, '신고 내용 다시 보내기');
    expect(retry, findsOneWidget);
    expect(
      tester.widget<TextButton>(retry).onPressed,
      isNotNull,
      reason: '판정이 없어도 버튼을 조용히 막지 않는다',
    );
    await tester.tap(retry);
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('without a sharing service the retry shows why and records it', (
    tester,
  ) async {
    await pumpAndRetry(tester, const UploadPanelSharingUnavailable());
    expect(
      find.text('공유 기능을 준비하지 못해 지금은 다시 보낼 수 없어요. 앱을 다시 열어 주세요.'),
      findsOneWidget,
    );
    expect(
      lines.where((l) => l.contains('"code":"store_unavailable"')),
      hasLength(1),
    );
  });

  testWidgets('a failed retry is shown and its error kind recorded', (
    tester,
  ) async {
    // 시험 환경에는 공용 저장소가 없어 실제 다시 시도가 실패한다(삼키지 않고 보인다).
    await pumpAndRetry(tester, UploadPanelSharingReady(SharingStatusService()));
    expect(find.text('신고 내용을 다시 보내지 못했어요. 잠시 뒤 다시 시도해 주세요.'), findsOneWidget);
    expect(lines.where((l) => l.contains('"stage":"error"')), hasLength(1));
  });
}
