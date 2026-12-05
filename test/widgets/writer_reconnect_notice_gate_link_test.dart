// b41: 시작 때 홈을 게이트 연결보다 먼저 열어도 대시보드의 「다른 휴대폰에서 공유를
// 시작했어요」 안내가 게이트가 붙는 순간 나와야 한다. 게이트를 처음 읽을 때 null 이면
// 다시 그릴 계기가 없던 회귀를 고정한다.
import 'dart:async' show FutureOr;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/dashboard_screen.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import 'package:safetyreport/widgets/writer_reconnect_notice.dart';

import '../community/fake_account.dart';

class _Reports extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  Future<void> fetchSummary() async {}
  @override
  Future<void> refreshAll() async {}
}

class _SupersededGate extends CommunityGate {
  _SupersededGate() : super(config: testAuthConfig(), configStatus: () => 'ok');

  @override
  bool get writerSuperseded => true;

  @override
  FutureOr<GateState> get deviceSharingVerdict =>
      const GateState(state: 'writer_superseded', canEnter: false);

  @override
  GateState get state =>
      const GateState(state: 'verification_required', canEnter: false);

  @override
  void startPolling() {}

  @override
  Future<GateState> refreshNow({bool silent = false}) async => state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    CommunityWiring.gate = null;
  });

  tearDown(() => CommunityWiring.gate = null);

  testWidgets(
    'dashboard built before the gate is wired shows the notice once it is',
    (tester) async {
      final reports = _Reports();
      addTearDown(reports.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<ReportProvider>.value(
          value: reports,
          child: const MaterialApp(home: DashboardScreen()),
        ),
      );
      await tester.pump();
      // 게이트 연결 전: 게이트가 없으니 안내를 그리지 않는다.
      expect(find.text(WriterReconnectNotice.message), findsNothing);

      final gate = _SupersededGate();
      addTearDown(gate.dispose);
      // main 은 홈을 먼저 열고 그 뒤에 CommunityWiring.wire 로 게이트를 붙인다.
      CommunityWiring.gate = gate;
      await tester.pump();

      expect(find.text(WriterReconnectNotice.message), findsOneWidget);
      expect(find.text(WriterReconnectNotice.button), findsOneWidget);
    },
  );

  testWidgets(
    'notice follows a replaced gate instead of the first one it saw',
    (tester) async {
      final first = _SupersededGate();
      addTearDown(first.dispose);
      CommunityWiring.gate = first;
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: WriterReconnectNotice())),
      );
      expect(find.text(WriterReconnectNotice.message), findsOneWidget);

      CommunityWiring.gate = null;
      await tester.pump();
      expect(find.text(WriterReconnectNotice.message), findsNothing);

      final second = _SupersededGate();
      addTearDown(second.dispose);
      CommunityWiring.gate = second;
      await tester.pump();
      expect(find.text(WriterReconnectNotice.message), findsOneWidget);
    },
  );

  testWidgets(
    'settings guidance for a superseded phone uses the same words as the notice',
    (tester) async {
      final gate = _SupersededGate();
      addTearDown(gate.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CommunityAccountCard(gate: gate),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 지도·대시보드 안내와 같은 문구 하나를 쓴다(상태별 문구는 한 곳).
      expect(find.text(WriterReconnectNotice.message), findsOneWidget);
      expect(find.textContaining('지도 탭에서 공유를 연결해 주세요'), findsNothing);
    },
  );
}
