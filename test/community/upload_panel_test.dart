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
}) => CommunityPanelData(
  clientMode: client,
  pending: pending,
  blocked: blocked,
  deadLetter: dead,
  reshareCandidates: reshare,
  lastProjection: projection,
);

Future<void> pumpPanel(WidgetTester tester, CommunityPanelData d) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: CommunityUploadPanel(
            data: d,
            onUploadNow: () {},
            onReshare: () {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  // 접이식 카드를 펼친다.
  await tester.tap(find.byType(ExpansionTile).first);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'old receipt and task counts are hidden, including a finished backfill',
    (tester) async {
      await pumpPanel(
        tester,
        const CommunityPanelData(
          clientMode: false,
          stored: 3104,
          published: 0,
          lastProjection: 'parse_pending',
          lastResult: 'success',
          lastRequest: 'internal-request',
          rawBackfill: {
            'state': 'done',
            'stats': {
              'filled': 4978,
              'unfilled': 2794,
              'sent': 2065,
              'available': 2065,
            },
          },
          legacy: LegacySummary(
            sealed: 3,
            waiting: 4,
            transferred: 5,
            closedUnsent: 1,
          ),
        ),
      );
      expect(find.text('보내기 대기 없음'), findsOneWidget);
      for (final hidden in [
        '3104',
        '4978',
        '2794',
        '지도에',
        '기다리는 중',
        'internal-request',
        '이전 버전',
      ]) {
        expect(find.textContaining(hidden), findsNothing);
      }
    },
  );

  testWidgets(
    'narrow screen with large text has no overflow and no raw errors',
    (tester) async {
      tester.view.physicalSize = const Size(320, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(
            body: SingleChildScrollView(
              child: CommunityUploadPanel(
                data: const CommunityPanelData(
                  clientMode: false,
                  blocked: 2,
                  blockedReasons: {'context_mismatch': 851},
                  reshareCandidates: 2939,
                  lastCentralAckAt: '2026-11-06T01:00:00Z',
                ),
                onUploadNow: () {},
                onReshare: () {},
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(ExpansionTile));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('확인이 필요한 신고 2건'), findsOneWidget);
      expect(find.textContaining('context_mismatch'), findsNothing);
      expect(find.textContaining('851'), findsNothing);
      expect(find.textContaining('다시 공유'), findsNothing);
      expect(find.textContaining('마지막 저장 확인:'), findsOneWidget);
    },
  );

  testWidgets(
    'unread source count gives plain notice without claiming automatic retries',
    (tester) async {
      await pumpPanel(
        tester,
        const CommunityPanelData(clientMode: false, unreadSources: 2),
      );
      expect(find.text('확인이 필요한 신고가 있어요'), findsOneWidget);
      expect(find.text('휴대폰에서 내용을 읽지 못한 신고가 있어요'), findsOneWidget);
      expect(find.textContaining('다시 시도하고 있어요'), findsNothing);
    },
  );

  testWidgets(
    'historical v3 outcome counts are never presented as current report counts',
    (tester) async {
      await pumpPanel(
        tester,
        const CommunityPanelData(
          clientMode: false,
          countsAreReports: false,
          pending: 3104,
          blocked: 851,
          stored: 3104,
          published: 0,
          lastCentralAckAt: '2026-11-06T01:00:00Z',
        ),
      );
      expect(find.textContaining('3104'), findsNothing);
      expect(find.textContaining('851'), findsNothing);
      expect(find.text('보내기 대기 없음'), findsNothing);
      expect(find.textContaining('마지막 저장 확인:'), findsOneWidget);
    },
  );

  group('CommunityUploadPanel', () {
    testWidgets('전송 대기 건수만 표시하고 과거 투영 문구는 숨김', (tester) async {
      await pumpPanel(tester, data(pending: 3, projection: 'published'));
      expect(find.text('보내기 대기 3건'), findsWidgets);
      expect(find.textContaining('지도에 나왔어요'), findsNothing);
      expect(find.text('지금 공유'), findsOneWidget);
    });

    testWidgets('보류·전송 불가 표시', (tester) async {
      await pumpPanel(tester, data(blocked: 2, dead: 1));
      expect(find.text('확인이 필요한 신고 3건'), findsOneWidget);
    });

    testWidgets(
      '확인할 신고만 있으면 보내기 대기 0건을 숨긴다',
      (tester) async {
        await pumpPanel(tester, data(blocked: 3));
        expect(find.text('확인이 필요한 신고 3건'), findsOneWidget);
        expect(find.text('보내기 대기 0건'), findsNothing);
        expect(
          find.text('신고는 휴대폰에 그대로 있어요. 문제가 계속되면 설정에서 문의해 주세요.'),
          findsOneWidget,
        );
      },
    );

    testWidgets('확인할 신고가 없으면 보내기 대기 0건을 보여 준다', (tester) async {
      await pumpPanel(tester, data());
      expect(find.text('보내기 대기 0건'), findsOneWidget);
      expect(find.text('확인이 필요한 신고 0건'), findsNothing);
    });

    testWidgets('reshare 후보와 무관하게 버튼 숨김', (tester) async {
      await pumpPanel(tester, data(reshare: 0));
      expect(find.textContaining('다시 공유'), findsNothing);
      await pumpPanel(tester, data(reshare: 5));
      expect(find.textContaining('다시 공유'), findsNothing);
    });

    testWidgets('Client 모드 문구', (tester) async {
      await pumpPanel(tester, data(client: true));
      expect(find.text('공유(서버)'), findsOneWidget);
      expect(find.text('공유는 연결한 서버가 해요'), findsOneWidget);
      expect(find.text('지금 공유'), findsNothing);
    });

    testWidgets('라이트·다크 모두 빌드', (tester) async {
      for (final mode in [ThemeMode.light, ThemeMode.dark]) {
        await tester.pumpWidget(
          MaterialApp(
            themeMode: mode,
            theme: ThemeData.light(),
            darkTheme: ThemeData.dark(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: CommunityUploadPanel(
                  data: data(pending: 1),
                  onUploadNow: () {},
                  onReshare: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(CommunityUploadPanel), findsOneWidget);
      }
    });
  });
}
