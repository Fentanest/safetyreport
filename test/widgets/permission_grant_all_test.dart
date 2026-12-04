import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/permission_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ph = MethodChannel('flutter.baseflow.com/permissions/methods');
  const geo = MethodChannel('flutter.baseflow.com/geolocator');
  const own = MethodChannel('com.fentanest.mysafetyreport/permissions');
  final requested = <int>[];
  final locationCalls = <String>[];
  var listenerSettingsOpened = false;

  setUp(() {
    requested.clear();
    locationCalls.clear();
    listenerSettingsOpened = false;
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(ph, (call) async {
      if (call.method == 'checkPermissionStatus') return 0;
      if (call.method == 'requestPermissions') {
        final permissions = (call.arguments as List).cast<int>();
        requested.addAll(permissions);
        return {for (final permission in permissions) permission: 1};
      }
      return null;
    });
    m.setMockMethodCallHandler(geo, (call) async {
      locationCalls.add(call.method);
      return 0; // LocationPermission.denied
    });
    m.setMockMethodCallHandler(own, (call) async {
      if (call.method == 'openNotificationListenerSettings') {
        listenerSettingsOpened = true;
      }
      return false;
    });
  });

  for (final isSetup in [true, false]) {
    final entry = isSetup ? '첫 실행' : '설정';
    testWidgets('$entry 권한 안내 화면은 위치를 요청하지 않는다', (tester) async {
      await tester.pumpWidget(
        ChangeNotifierProvider(
          create: (_) => ReportProvider(),
          child: MaterialApp(home: PermissionScreen(isSetup: isSetup)),
        ),
      );
      await tester.pumpAndSettle();
      final grantAll = find.text('모든 권한 한 번에 허용하기');
      await tester.ensureVisible(grantAll);
      await tester.pumpAndSettle();
      await tester.tap(grantAll);
      await tester.pumpAndSettle();

      expect(locationCalls, isEmpty, reason: '위치 권한을 확인하거나 요청하지 않는다');
      expect(find.textContaining('위치'), findsNothing);
      expect(requested, [
        Permission.notification.value,
        Permission.ignoreBatteryOptimizations.value,
      ]);
      expect(listenerSettingsOpened, isTrue);
    });
  }
}
