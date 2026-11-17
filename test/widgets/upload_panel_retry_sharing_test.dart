// 검수 2·3회차: 공유 카드의 '신고 내용 다시 보내기'는 판정 서비스가 없을 때 조용히 막히지
// 않고, 재시작을 처방하지도 않는다. 앱 안에서 회복(공용 저장소를 다시 열어 시작과 같은 조립)한 뒤
// 이어서 보내고, 회복하지 못하면 실제 상태를 보인다. 보내기 실패도 보인다.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/community/community_assembly.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
    SharingScope.resetForTest();
    CommunityAssembly.resetForTest();
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    RuntimeDiagnostics.sink = null;
    SharingScope.resetForTest();
  });

  Iterable<String> errorsWithCode(String code) => lines.where(
    (l) => l.contains('"stage":"error"') && l.contains('"code":"$code"'),
  );

  Future<void> pumpAndRetry(
    WidgetTester tester,
    UploadPanelSharing sharing, {
    Future<CommunityRecovery> Function(BuildContext context)? recover,
    Widget Function(Widget child)? wrap,
  }) async {
    final Widget panel = MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: CommunityUploadPanelHost(
            sharing: sharing,
            loader: _holds,
            recover: recover,
          ),
        ),
      ),
    );
    await tester.pumpWidget(wrap == null ? panel : wrap(panel));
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

  testWidgets('without a sharing service the retry recovers in the app, then '
      'sends with the installed judge', (tester) async {
    var recoveries = 0;
    await pumpAndRetry(
      tester,
      const UploadPanelSharingUnavailable(),
      recover: (_) async {
        recoveries++;
        // 회복이 시작 때와 같은 조립으로 판정을 설치한다.
        SharingScope.install(SharingStatusService());
        return const CommunityRecovered();
      },
    );
    expect(recoveries, 1);
    // 회복 뒤 설치된 판정으로 다시 보내기를 실제로 시도했다(시험 환경에는 공용 저장소가
    // 없어 그 시도가 실패하고, 그 실패가 보인다 — 회복 실패 안내가 아니다).
    expect(errorsWithCode('raw_backfill_retry_failed'), hasLength(1));
    expect(find.text('신고 내용을 다시 보내지 못했어요. 잠시 뒤 다시 시도해 주세요.'), findsOneWidget);
    expect(find.textContaining('공유 저장소를 열지 못했어요'), findsNothing);
    expect(find.textContaining('앱을 다시 열어'), findsNothing, reason: '재시작 처방 0');
  });

  testWidgets('when the store still cannot be opened it says so without '
      'prescribing a restart', (tester) async {
    await pumpAndRetry(
      tester,
      const UploadPanelSharingUnavailable(),
      recover: (_) async => const CommunityStoreStillUnavailable(),
    );
    expect(
      find.text(
        '휴대폰 안의 공유 저장소를 열지 못했어요. 신고 내용은 그대로예요. '
        "문제가 계속되면 설정의 '버그 제보하기'로 알려 주세요.",
      ),
      findsOneWidget,
    );
    expect(find.textContaining('앱을 다시 열어'), findsNothing, reason: '재시작 처방 0');
    expect(
      errorsWithCode('raw_backfill_retry_failed'),
      isEmpty,
      reason: '보내지 않는다',
    );
  });

  testWidgets('control restart needed asks for a full restart without '
      'deleting stored reports', (tester) async {
    await pumpAndRetry(
      tester,
      const UploadPanelSharingUnavailable(),
      recover: (_) async => const CommunityRecoveryControlRestartNeeded(),
    );
    expect(
      find.text(
        '공유를 다시 준비하지 못했어요. 앱을 완전히 종료한 뒤 다시 열어 주세요. '
        '휴대폰에 저장된 신고는 지우지 마세요.',
      ),
      findsOneWidget,
    );
    expect(
      errorsWithCode('raw_backfill_retry_failed'),
      isEmpty,
      reason: '보내지 않는다',
    );
  });

  testWidgets('control unverifiable stops sharing and points to bug report', (
    tester,
  ) async {
    await pumpAndRetry(
      tester,
      const UploadPanelSharingUnavailable(),
      recover: (_) async => const CommunityRecoveryControlUnverifiable(),
    );
    expect(
      find.text(
        '저장된 자료를 확인하지 못해 공유를 멈췄어요. 저장된 신고는 그대로예요. '
        "앱을 지우지 말고 설정의 '버그 제보하기'로 알려 주세요.",
      ),
      findsOneWidget,
    );
    expect(
      errorsWithCode('raw_backfill_retry_failed'),
      isEmpty,
      reason: '보내지 않는다',
    );
  });

  testWidgets('a failed retry is shown and recorded by its code', (
    tester,
  ) async {
    // 시험 환경에는 공용 저장소가 없어 실제 다시 시도가 실패한다(삼키지 않고 보인다).
    await pumpAndRetry(tester, UploadPanelSharingReady(SharingStatusService()));
    expect(find.text('신고 내용을 다시 보내지 못했어요. 잠시 뒤 다시 시도해 주세요.'), findsOneWidget);
    expect(errorsWithCode('raw_backfill_retry_failed'), hasLength(1));
  });

  testWidgets('a recovery step that throws is shown and recorded; nothing is '
      'swallowed and no restart is prescribed', (tester) async {
    await pumpAndRetry(
      tester,
      const UploadPanelSharingUnavailable(),
      recover: (_) async => throw StateError('assemble broke'),
    );
    expect(tester.takeException(), isNull, reason: '처리되지 않은 오류가 아니다');
    expect(
      find.text(
        '공유 기능을 준비하다 멈췄어요. 신고 내용은 그대로예요. 다시 누르면 이어서 준비해요. '
        "계속되면 설정의 '버그 제보하기'로 알려 주세요.",
      ),
      findsOneWidget,
    );
    expect(errorsWithCode('community_recovery_failed'), hasLength(1));
    expect(find.textContaining('앱을 다시 열어'), findsNothing);
  });

  testWidgets('the product recovery path reads the gate and provider from the '
      'app and reports a store that cannot be opened', (tester) async {
    // 주입 없이 제품 회복을 탄다: 앱의 게이트·ReportProvider를 찾아 공용 저장소를 다시 연다.
    // 이 시험 isolate에는 DB 엔진이 준비돼 있지 않아 열기가 실제로 실패한다.
    final gate = CommunityGate(configStatus: () => 'ok');
    addTearDown(gate.dispose);
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await pumpAndRetry(
      tester,
      const UploadPanelSharingUnavailable(),
      wrap: (child) => MultiProvider(
        providers: [
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
        ],
        child: child,
      ),
    );
    expect(
      find.text(
        '휴대폰 안의 공유 저장소를 열지 못했어요. 신고 내용은 그대로예요. '
        "문제가 계속되면 설정의 '버그 제보하기'로 알려 주세요.",
      ),
      findsOneWidget,
    );
    expect(errorsWithCode('community_db_open_failed'), hasLength(1));
    expect(errorsWithCode('community_recovery_failed'), isEmpty);
  });
}
