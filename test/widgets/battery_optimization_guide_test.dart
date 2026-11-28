// 묶음 2 배터리 최적화 제외 안내: 업로드 상태 칸의 표시 조건·버튼 동작.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/permission_service.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';

Widget _panel({
  required int pending,
  required bool sharingEnabled,
  Future<bool> Function()? isIgnored,
  Future<void> Function()? requestIgnore,
}) => MaterialApp(
  home: Scaffold(
    body: SingleChildScrollView(
      child: CommunityUploadPanel(
        data: CommunityPanelData(clientMode: false, pending: pending),
        sharingEnabled: sharingEnabled,
        isBatteryIgnored: isIgnored,
        requestBatteryIgnore: requestIgnore,
      ),
    ),
  ),
);

Future<void> _openCard(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.tap(find.byType(ExpansionTile));
  await tester.pumpAndSettle();
}

const _guide =
    '화면을 꺼도 신고가 계속 올라가려면 이 앱의 배터리 최적화를 꺼 주세요. '
    '끄지 않으면 화면을 꺼 둔 동안 전송이 멈출 수 있어요.';
const _later = '화면을 켜 둔 동안에만 꾸준히 올라가요';

void main() {
  setUp(() {
    PermissionService.platformOverrideForTest = TargetPlatform.android;
  });

  tearDown(() {
    PermissionService.platformOverrideForTest = null;
  });

  testWidgets('제외 꺼짐·공유 켜짐·대기 있음 → 안내 보임', (tester) async {
    await tester.pumpWidget(
      _panel(pending: 2, sharingEnabled: true, isIgnored: () async => false),
    );
    await _openCard(tester);
    expect(find.text(_guide), findsOneWidget);
    expect(find.text('설정하기'), findsOneWidget);
    expect(find.text('나중에'), findsOneWidget);
  });

  testWidgets('제외 켜짐 → 안 보임', (tester) async {
    await tester.pumpWidget(
      _panel(pending: 2, sharingEnabled: true, isIgnored: () async => true),
    );
    await _openCard(tester);
    expect(find.text(_guide), findsNothing);
    expect(find.text('설정하기'), findsNothing);
  });

  testWidgets('공유 꺼짐 또는 대기 0 → 안 보임', (tester) async {
    await tester.pumpWidget(
      _panel(pending: 2, sharingEnabled: false, isIgnored: () async => false),
    );
    await _openCard(tester);
    expect(find.text(_guide), findsNothing);

    await tester.pumpWidget(
      _panel(pending: 0, sharingEnabled: true, isIgnored: () async => false),
    );
    await _openCard(tester);
    expect(find.text(_guide), findsNothing);
  });

  testWidgets('iOS → 안 보임', (tester) async {
    PermissionService.platformOverrideForTest = TargetPlatform.iOS;
    await tester.pumpWidget(
      _panel(pending: 2, sharingEnabled: true, isIgnored: () async => false),
    );
    await _openCard(tester);
    expect(find.text(_guide), findsNothing);
  });

  testWidgets('[설정하기] → 요청 함수 호출 뒤 다시 읽기', (tester) async {
    var requests = 0;
    var reads = 0;
    Future<bool> isIgnored() async {
      reads++;
      return reads >= 2; // 처음엔 꺼짐, 요청 뒤엔 켜짐
    }

    await tester.pumpWidget(
      _panel(
        pending: 2,
        sharingEnabled: true,
        isIgnored: isIgnored,
        requestIgnore: () async => requests++,
      ),
    );
    await _openCard(tester);
    expect(find.text(_guide), findsOneWidget);
    await tester.tap(find.text('설정하기'));
    await tester.pumpAndSettle();
    expect(requests, 1);
    expect(reads, greaterThanOrEqualTo(2));
    expect(find.text(_guide), findsNothing);
  });

  testWidgets('[나중에] → 한 줄로 바뀜', (tester) async {
    await tester.pumpWidget(
      _panel(pending: 2, sharingEnabled: true, isIgnored: () async => false),
    );
    await _openCard(tester);
    expect(find.text(_guide), findsOneWidget);
    await tester.tap(find.text('나중에'));
    await tester.pumpAndSettle();
    expect(find.text(_guide), findsNothing);
    expect(find.text(_later), findsOneWidget);
    // 같은 화면에서 다시 묻지 않는다.
    expect(find.text('설정하기'), findsNothing);
  });
}
