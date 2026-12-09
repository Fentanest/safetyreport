// 설정 화면 정리: 이 휴대폰에서 직접 쓰는 화면에는 '직접 쓰기' 카드와 '직접 사용' 배지가 없다.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/widgets/mode_badge.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Provider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('standalone 설정 화면에는 모드 카드와 배지가 없다', (tester) async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'safetyreport',
      packageName: 'x',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    final provider = _Provider();
    addTearDown(provider.dispose);
    await tester.binding.setSurfaceSize(const Size(900, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('이 휴대폰에서 직접 쓰기'), findsNothing);
    expect(find.text('직접 사용'), findsNothing);
    expect(find.text('도움·문의'), findsOneWidget);
    expect(find.textContaining('모드가 미리'), findsNothing);
    expect(
      find.textContaining('앱 버전, 기기 정보와 최근 오류 요약이 미리 적힌'),
      findsOneWidget,
    );

    // 공유 기록 저장은 저장 전에 확인창을 띄운다.
    await tester.tap(find.text('공유 기록 저장'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('공유 기록을 저장할까요?'), findsOneWidget);
    expect(find.textContaining('운영자에게만'), findsOneWidget);
    await tester.tap(find.text('취소'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('공유 기록을 저장할까요?'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('ModeBadge: 일반 직접 사용은 숨기고 체험(데모)만 보인다', (tester) async {
    Future<void> pump(bool demo) => tester.pumpWidget(
      MaterialApp(
        home: ModeBadge(mode: AppMode.standalone, isDemo: demo),
      ),
    );
    await pump(false);
    expect(find.byType(Text), findsNothing);
    await pump(true);
    expect(find.text('체험 중'), findsOneWidget);
  });
}
