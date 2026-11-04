// 지도 탭 패널 위젯 테스트 (가짜 데이터 — 네트워크 없음).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';

CommunityPanelData data({
  bool client = false,
  int pending = 0,
  int blocked = 0,
  int dead = 0,
  int reshare = 0,
  String? projection,
}) =>
    CommunityPanelData(
      clientMode: client,
      pending: pending,
      blocked: blocked,
      deadLetter: dead,
      reshareCandidates: reshare,
      lastProjection: projection,
    );

Future<void> pumpPanel(WidgetTester tester, CommunityPanelData d) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
        body: SingleChildScrollView(
            child: CommunityUploadPanel(
                data: d, onUploadNow: () {}, onReshare: () {}))),
  ));
  await tester.pumpAndSettle();
  // 접이식 카드를 펼친다.
  await tester.tap(find.byType(ExpansionTile).first);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('legacy_ui_separates_seal_wait_storage_and_completion', (tester) async {
    await pumpPanel(tester,const CommunityPanelData(clientMode:false,pending:2,stored:10,
      legacy:LegacySummary(sealed:3,waiting:4,transferred:5,closedUnsent:1)));
    expect(find.text('보내기 대기 2건'),findsWidgets);
    expect(find.text('이전 버전에서 보낸 기록 3건은 그대로 두었어요. 신고는 휴대폰에 저장된 내용으로 다시 확인해서 올려요.'),findsOneWidget);
    expect(find.text('이전 버전에서 보낸 기록 4건은 서버 확인을 기다리고 있어요.'),findsOneWidget);
    expect(find.text('이전 버전에서 보낸 기록 5건을 새 방식으로 이어서 올리고 있어요.'),findsOneWidget);
    expect(find.text('이전 버전에서 보낸 기록 1건은 더 올리지 않기로 했어요.'),findsOneWidget);
    expect(find.text('서버에 저장된 기록 없음'),findsNothing);
    expect(find.textContaining('저장된 시각 기록 없음'),findsOneWidget);
    expect(find.textContaining('보내기 대기 9건'),findsNothing);
  });

  group('CommunityUploadPanel', () {
    testWidgets('전송 대기 건수와 투영 문구', (tester) async {
      await pumpPanel(
          tester, data(pending: 3, projection: 'published'));
      expect(find.text('보내기 대기 3건'), findsWidgets);
      expect(find.text('최근: 지도에 나왔어요'), findsOneWidget);
      expect(find.text('지금 공유'), findsOneWidget);
    });

    testWidgets('보류·전송 불가 표시', (tester) async {
      await pumpPanel(tester, data(blocked: 2, dead: 1));
      expect(find.text('보류된 신고 2건(이유는 아래에 있어요)'), findsOneWidget);
      expect(find.text('보낼 수 없는 자료 1건'), findsOneWidget);
    });

    testWidgets('reshare 버튼은 후보 있을 때만', (tester) async {
      await pumpPanel(tester, data(reshare: 0));
      expect(find.textContaining('다시 공유'), findsNothing);
      await pumpPanel(tester, data(reshare: 5));
      expect(find.text('이전에 모은 신고 다시 공유 (5건)'), findsOneWidget);
    });

    testWidgets('Client 모드 문구', (tester) async {
      await pumpPanel(tester, data(client: true));
      expect(find.text('공유(서버)'), findsOneWidget);
      expect(find.text('공유는 연결한 서버가 해요'), findsOneWidget);
      expect(find.text('지금 공유'), findsNothing);
    });

    testWidgets('라이트·다크 모두 빌드', (tester) async {
      for (final mode in [ThemeMode.light, ThemeMode.dark]) {
        await tester.pumpWidget(MaterialApp(
          themeMode: mode,
          theme: ThemeData.light(),
          darkTheme: ThemeData.dark(),
          home: Scaffold(
              body: SingleChildScrollView(
                  child: CommunityUploadPanel(
                      data: data(pending: 1),
                      onUploadNow: () {},
                      onReshare: () {}))),
        ));
        await tester.pumpAndSettle();
        expect(find.byType(CommunityUploadPanel), findsOneWidget);
      }
    });
  });
}
