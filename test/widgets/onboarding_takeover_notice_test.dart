import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/theme/sr_colors.dart';

import '../community/fake_account.dart';

class _FailingTakeoverGate extends CommunityGate {
  _FailingTakeoverGate(StubAuthService auth)
      : super(auth: auth, appMode: () => 'standalone');

  static const noticeText = '옮기기 실패 시험 안내';

  @override
  WriterConflict? get writerConflict => const WriterConflict(
        deviceLabel: '다른 휴대폰',
        platform: 'android',
        sourceApp: 'test',
        createdAt: '',
      );

  @override
  String? get notice => noticeText;

  @override
  Future<WriterConflict?> prepareTakeoverTarget() async => null;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    CommunityOnboardingScreen.proofForTest = (policy) async => 'test-proof-id';
  });
  tearDown(() {
    CommunityOnboardingScreen.proofForTest = null;
  });

  testWidgets(
    'writer conflict takeover failure shows the notice through showSrSnack error',
    (tester) async {
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      final server = FakeAccountServer();
      final gate = _FailingTakeoverGate(auth);
      addTearDown(gate.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: MultiProvider(
            providers: [
              ChangeNotifierProvider.value(value: gate),
            ],
            child: CommunityOnboardingScreen(
              gate: gate,
              auth: auth,
              accountClient: server.accountClient(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final button = find.text('이 휴대폰으로 공유 옮기기');
      expect(button, findsOneWidget);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();

      expect(
        find.widgetWithText(SnackBar, _FailingTakeoverGate.noticeText),
        findsOneWidget,
      );
      final bar = tester.widget<SnackBar>(
        find.widgetWithText(
          SnackBar,
          _FailingTakeoverGate.noticeText,
        ),
      );
      expect(bar.backgroundColor, srSnackError);
    },
  );
}
