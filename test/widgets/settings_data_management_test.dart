// #156 3-a: 개인 DB 파일 백업 버튼을 없애고, 예전 .db 복원과 나머지 데이터 관리
// 항목은 그대로 둔다.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Standalone extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  Future<void> refreshAll() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const perm = MethodChannel('com.fentanest.mysafetyreport/permissions');

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'app_mode': 'standalone',
    });
    PackageInfo.setMockInitialValues(
      appName: 'safetyreport',
      packageName: 'x',
      version: '2.7.9',
      buildNumber: '272',
      buildSignature: '',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(perm, (_) async => false);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(perm, null);
  });

  testWidgets('파일 백업은 없고 .db 복원과 나머지 데이터 관리 항목은 남는다', (tester) async {
    tester.view.physicalSize = const Size(900, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final provider = _Standalone();
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    // 없어진 것: 파일 백업 버튼과 그 안내문.
    expect(find.text('DB 백업 (다운로드)'), findsNothing);
    expect(
      find.textContaining('이 휴대폰의 데이터를 파일로 백업해요.'),
      findsNothing,
    );

    // 남긴 것: 예전 .db 복원 안내와 버튼.
    expect(
      find.text('예전에 저장해 둔 백업 파일(.db)이 있으면 아래에서 복원할 수 있어요.'),
      findsOneWidget,
    );
    expect(find.text('DB 복원 (업로드)'), findsOneWidget);

    // 유지 항목.
    expect(find.text('서버 백업에서 복원'), findsNWidgets(2));
    expect(find.text('파일 관리 (내보낸 파일 · Excel)'), findsOneWidget);
    expect(find.text('원본 응답 폴더'), findsOneWidget);
    expect(find.text('공유 기록 저장'), findsOneWidget);
    expect(find.textContaining('DB 복원에는 쓰지 않아요.'), findsOneWidget);
  });
}
