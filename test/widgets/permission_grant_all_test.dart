import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/permission_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ph = MethodChannel('flutter.baseflow.com/permissions/methods');
  const geo = MethodChannel('flutter.baseflow.com/geolocator');
  const own = MethodChannel('com.fentanest.mysafetyreport/permissions');
  final requested = <String>[];
  var locationIndex = 0; // LocationPermission.denied

  setUp(() {
    requested.clear();
    locationIndex = 0;
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(ph, (call) async {
      if (call.method == 'checkPermissionStatus') return 0;
      if (call.method == 'requestPermissions') {
        for (final p in call.arguments as List) {
          requested.add('ph:$p');
        }
        return {for (final p in call.arguments as List) p: 1};
      }
      return null;
    });
    m.setMockMethodCallHandler(geo, (call) async {
      if (call.method == 'checkPermission') return locationIndex;
      if (call.method == 'requestPermission') {
        requested.add('location');
        locationIndex = 2; // whileInUse
        return locationIndex;
      }
      return null;
    });
    m.setMockMethodCallHandler(own, (call) async => false);
  });

  testWidgets('모든 권한 한 번에 허용은 위치 권한도 요청한다', (tester) async {
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => ReportProvider(),
        child: const MaterialApp(home: PermissionScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('모든 권한 한 번에 허용하기'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('모든 권한 한 번에 허용하기'));
    await tester.pumpAndSettle();
    expect(requested, contains('location'));
    expect(requested.where((e) => e.startsWith('ph:')), isNotEmpty);
  });
}
