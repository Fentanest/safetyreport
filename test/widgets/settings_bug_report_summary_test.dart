// #65: 최근 오류 요약을 제보 본문에 첨부한다. 요약이 없으면 지금처럼 바로 열고,
// 있으면 확인 창에서 포함/미포함/취소를 고른다.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

class _Demo extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  bool get isStandaloneDemo => true;
  @override
  Future<void> refreshAll() async {}
}

class _Launcher extends UrlLauncherPlatform {
  Uri? opened;
  @override
  LinkDelegate? get linkDelegate => null;
  @override
  Future<bool> canLaunch(String url) async => true;
  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    opened = Uri.parse(url);
    return true;
  }
}

const _summary =
    '- 2026-12-09 10:30 | uploadStall/preflight | code=timeout (2건)';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const perm = MethodChannel('com.fentanest.mysafetyreport/permissions');
  late _Launcher launcher;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'safetyreport',
      packageName: 'x',
      version: '2.7.9',
      buildNumber: '272',
      buildSignature: '',
    );
    RecentFailureBuffer.resetForTest();
    RecentFailureBuffer.clock = () => DateTime(2026, 12, 9, 10, 30, 45);
    final previous = UrlLauncherPlatform.instance;
    launcher = _Launcher();
    UrlLauncherPlatform.instance = launcher;
    addTearDown(() => UrlLauncherPlatform.instance = previous);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          perm,
          (call) async => call.method == 'getDeviceModel'
              ? {'model': 'SM-S911N', 'release': '15'}
              : false,
        );
  });

  tearDown(() {
    RecentFailureBuffer.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(perm, null);
  });

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final provider = _Demo();
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('도움·문의 문구가 최근 오류 요약 첨부를 알린다', (tester) async {
    await pump(tester);
    expect(
      find.text(
        '앱이 이상하게 동작하면 알려 주세요. 앱 버전, 기기 정보와 최근 오류 요약이 미리 적힌 제보 양식이 열려요.',
      ),
      findsOneWidget,
    );
    expect(
      find.text('GitHub 계정이 필요하고, 제보는 공개됩니다. 아이디·차량번호 같은 개인정보는 적지 마세요.'),
      findsOneWidget,
    );
  });

  testWidgets('요약이 없으면 확인 창 없이 바로 제보 양식을 연다', (tester) async {
    await pump(tester);
    await tester.ensureVisible(find.text('버그 제보하기'));
    await tester.tap(find.text('버그 제보하기'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(launcher.opened, isNotNull);
    expect(launcher.opened!.queryParameters.containsKey('symptom'), isFalse);
  });

  testWidgets('요약이 있으면 세 버튼이 각각 맞는 URL을 연다', (tester) async {
    await pump(tester);
    RecentFailureBuffer.record({
      'event': 'uploadStall',
      'stage': 'error',
      'phase': 'preflight',
      'code': 'timeout',
    });
    RecentFailureBuffer.record({
      'event': 'uploadStall',
      'stage': 'error',
      'phase': 'preflight',
      'code': 'timeout',
    });

    Future<void> tapReport() async {
      await tester.ensureVisible(find.text('버그 제보하기'));
      await tester.tap(find.text('버그 제보하기'));
      await tester.pumpAndSettle();
      expect(find.text('오류 요약을 함께 보낼까요?'), findsOneWidget);
      expect(
        find.text(
          '최근 발생한 오류의 단계와 코드 요약이에요. 아이디·차량번호·신고 내용은 들어 있지 않아요. 확인한 뒤 제보 양식을 열어 주세요.',
        ),
        findsOneWidget,
      );
      expect(find.text(_summary), findsOneWidget);
      expect(find.text('취소'), findsOneWidget);
      expect(find.text('요약 없이 열기'), findsOneWidget);
      expect(find.text('요약 포함해서 열기'), findsOneWidget);
    }

    // 취소: 열지 않는다.
    launcher.opened = null;
    await tapReport();
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(launcher.opened, isNull);

    // 요약 없이 열기: symptom 없이 연다.
    launcher.opened = null;
    await tapReport();
    await tester.tap(find.text('요약 없이 열기'));
    await tester.pumpAndSettle();
    expect(launcher.opened, isNotNull);
    expect(launcher.opened!.queryParameters.containsKey('symptom'), isFalse);

    // 요약 포함: 본문에 미리보기와 같은 요약이 들어간다.
    launcher.opened = null;
    await tapReport();
    await tester.tap(find.text('요약 포함해서 열기'));
    await tester.pumpAndSettle();
    expect(launcher.opened, isNotNull);
    final symptom = launcher.opened!.queryParameters['symptom'];
    expect(symptom, isNotNull);
    expect(symptom, contains('(여기에 겪은 증상을 적어 주세요)'));
    expect(symptom, contains('[자동 첨부 오류 요약]'));
    expect(symptom, contains(_summary));
  });
}
