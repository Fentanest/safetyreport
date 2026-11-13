import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/permission_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';

class _Demo extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  bool get isStandaloneDemo => true;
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

void main() {
  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('platform row reflects $platform', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final previousLauncher = UrlLauncherPlatform.instance;
      final launcher = _Launcher();
      UrlLauncherPlatform.instance = launcher;
      addTearDown(() => UrlLauncherPlatform.instance = previousLauncher);
      final labelValue = platform == TargetPlatform.iOS ? 'iOS' : 'Android';
      final model = platform == TargetPlatform.iOS ? 'iPhone12,1' : 'SM-S911N';
      final release = platform == TargetPlatform.iOS ? '18.1' : '15';
      PackageInfo.setMockInitialValues(
        appName: 'test',
        packageName: 'test',
        version: '2.7.4',
        buildNumber: '214',
        buildSignature: '',
      );
      PermissionService.platformOverrideForTest = platform;
      addTearDown(() => PermissionService.platformOverrideForTest = null);
      const channel = MethodChannel('com.fentanest.mysafetyreport/permissions');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'getDeviceModel'
            ? {'model': model, 'release': release, 'name': 'Private phone'}
            : false,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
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
      final label = find.text('플랫폼');
      final row = find.ancestor(of: label, matching: find.byType(Row)).first;
      expect(
        find.descendant(
          of: row,
          matching: find.text(
            platform == TargetPlatform.iOS ? 'iOS' : 'Android',
          ),
        ),
        findsOneWidget,
      );
      expect(find.text('Android / iOS'), findsNothing);
      expect(
        find.text(
          platform == TargetPlatform.iOS
              ? '알림 표시와 위치 권한을 관리합니다.'
              : '알림 접근, 배터리 최적화 제외, 백그라운드 서비스 등 권한을 관리합니다.',
        ),
        findsOneWidget,
      );
      await tester.ensureVisible(find.text('버그 제보하기'));
      await tester.tap(find.text('버그 제보하기'));
      await tester.pumpAndSettle();
      expect(launcher.opened!.queryParameters['platform'], labelValue);
      expect(
        launcher.opened!.queryParameters['os-version'],
        '$labelValue $release',
      );
      expect(launcher.opened!.queryParameters['device-model'], model);
      expect(launcher.opened.toString(), isNot(contains('Private')));
      expect(tester.takeException(), isNull);
    });
  }
}
