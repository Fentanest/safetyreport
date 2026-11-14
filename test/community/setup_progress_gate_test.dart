// P2-4(a): 동의 전 공식 로그인 단계 보고(SetupProgressReporter)는 공유 판정
// 문 뒤에 둔다. 옛 206 세션(토큰)이 남아 있어도 미선택 폰은 206 요청 0.
// 가짜 서버의 모든 요청(requests)이 0임을 단언한다.
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:safetyreport/community/report/report_env.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/pending_standalone_credentials.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'report/report_test_support.dart';

class _Provider extends ReportProvider {
  final List<String> events = [];

  @override
  Future<void> setStandaloneConfig(
    String username, {
    required String phoneNumber,
    bool isDemoMode = false,
    Future<bool> Function()? confirmAccountReset,
  }) async {
    events.add('activate:$username');
  }

  @override
  Future<void> refreshAll() async {}
}

void main() {
  late _Provider provider;
  late FakeNet net;
  late List<String> logins;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    provider = _Provider();
    logins = [];
    net = FakeNet((_) => http.Response('{}', 200));
    // 옛 206 세션이 남은 폰: 설정됨 + 토큰 있음.
    net.install(token: 'old-session-token');
    addTearDown(ReportEnv.reset);
    SetupScreen.standaloneLoginOverride = (u, p) async {
      logins.add('$u');
    };
    SetupScreen.localOwnerOverride = FakeLocalOwnerIdentity(
      memberId: 'k1',
      next: const LocalOwnerVerified('k1'),
    );
    SetupScreen.ownerCheckOverride = (_) async => 'ok';
    SetupScreen.ownerAdoptOverride = (_) async => 'ok';
    addTearDown(() {
      SetupScreen.standaloneLoginOverride = null;
      SetupScreen.localOwnerOverride = null;
      SetupScreen.ownerCheckOverride = null;
      SetupScreen.ownerAdoptOverride = null;
    });
  });

  Widget app() {
    return MultiProvider(
      providers: [ChangeNotifierProvider<ReportProvider>.value(value: provider)],
      child: MaterialApp(
        home: SetupScreen(
          initialMode: AppMode.standalone,
          onModeSelected: (_) {},
          credentials: PendingStandaloneCredentials(),
          localOwnerIdentity: FakeLocalOwnerIdentity(
            memberId: 'k1',
            next: const LocalOwnerVerified('k1'),
          ),
        ),
      ),
    );
  }

  testWidgets('unselected official login sends zero setup-progress requests', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw1');
    await tester.enterText(
      find.widgetWithText(TextField, '휴대폰번호'),
      '010-1234-5678',
    );
    await tester.tap(find.text('로그인'));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(logins, ['user'], reason: '공식 로그인이 실제로 돌았는지');
    expect(
      net.requests,
      isEmpty,
      reason: '미선택 폰의 공식 로그인 단계에서 206 요청 0 (옛 세션 토큰이 있어도)',
    );
  });
}
