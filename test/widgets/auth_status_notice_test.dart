import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/auth_status_notice.dart';

class _ModeProvider extends ReportProvider {
  _ModeProvider(this._mode, {this.demo = false});
  final AppMode _mode;
  final bool demo;

  @override
  AppMode get appMode => _mode;

  @override
  bool get isStandaloneDemo => demo;
}

Future<void> _pump(WidgetTester tester, ReportProvider provider) =>
    tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: MaterialApp(
          theme: AppTheme.build(Brightness.light),
          home: const Scaffold(body: ReloginRequiredBanner()),
        ),
      ),
    );

void main() {
  tearDown(() {
    StandaloneAuthService.status.value = null;
    StandaloneAuthService.manualLoginFailure.value = null;
  });

  ReloginStatus status(ReloginOutcome o) =>
      ReloginStatus(DateTime(2026, 9, 24, 9), o, '사유 메시지');

  testWidgets('비밀번호 거부·로그인 정보 없음일 때만 재로그인 경고를 보인다', (tester) async {
    final provider = _ModeProvider(AppMode.standalone);
    addTearDown(provider.dispose);
    await _pump(tester, provider);
    expect(find.text('안전신문고에 다시 로그인해야 해요'), findsNothing);

    StandaloneAuthService.status.value = status(ReloginOutcome.transient);
    await tester.pump();
    expect(find.text('안전신문고에 다시 로그인해야 해요'), findsNothing);

    StandaloneAuthService.status.value = status(ReloginOutcome.rejected);
    await tester.pump();
    expect(find.text('안전신문고에 다시 로그인해야 해요'), findsOneWidget);
    expect(find.text('사유 메시지'), findsOneWidget);
    expect(find.text('재로그인'), findsOneWidget);
  });

  testWidgets('데모·Client 모드에서는 보이지 않는다', (tester) async {
    StandaloneAuthService.status.value = status(ReloginOutcome.rejected);
    for (final provider in [
      _ModeProvider(AppMode.standalone, demo: true),
      _ModeProvider(AppMode.server),
    ]) {
      addTearDown(provider.dispose);
      await _pump(tester, provider);
      expect(find.text('안전신문고에 다시 로그인해야 해요'), findsNothing);
    }
  });

  testWidgets('계정 카드는 예전 자동 거부 대신 직접 시도한 실패를 보여 준다', (tester) async {
    StandaloneAuthService.status.value = ReloginStatus(
      DateTime(2026, 11, 26),
      ReloginOutcome.rejected,
      '저장된 비밀번호를 확인해 주세요. (401)',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.build(Brightness.light),
        home: const Scaffold(body: AuthStatusLine()),
      ),
    );
    expect(find.textContaining('(401)'), findsOneWidget);
    StandaloneAuthService.manualLoginFailure.value = '잠시 후 다시 시도해 주세요. (503)';
    await tester.pump();
    expect(find.textContaining('다시 로그인하지 못했어요.'), findsOneWidget);
    expect(find.textContaining('(503)'), findsOneWidget);
    expect(find.textContaining('(401)'), findsNothing);
  });
}
