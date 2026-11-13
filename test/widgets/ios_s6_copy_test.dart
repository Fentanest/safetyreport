import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/permission_screen.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/screens/work_log_screen.dart';
import 'package:safetyreport/services/app_store_links.dart';
import 'package:safetyreport/services/permission_service.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/widgets/notification_sources_card.dart';
import 'package:safetyreport/widgets/official_account_reset_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'flutter.baseflow.com/permissions/methods',
      'flutter.baseflow.com/geolocator',
      'com.fentanest.mysafetyreport/permissions',
    ]) {
      m.setMockMethodCallHandler(
        MethodChannel(name),
        (call) async => switch (call.method) {
          'checkPermissionStatus' => 0,
          'checkPermission' => 0,
          _ => false,
        },
      );
    }
  });
  tearDown(() => PermissionService.platformOverrideForTest = null);
  test(
    'platform store targets preserve Android URLs and never send iOS to Play',
    () {
      const play =
          'https://play.google.com/store/apps/details?id=com.fentanest.mysafetyreport';
      expect(AppStoreLinks.play, play);
      expect(
        AppStoreLinks.updateTarget(
          null,
          platform: TargetPlatform.android,
        ).toString(),
        play,
      );
      expect(
        AppStoreLinks.updateTarget(
          'https://example.com/update',
          platform: TargetPlatform.android,
        ).toString(),
        'https://example.com/update',
      );
      expect(
        AppStoreLinks.noticeTarget(
          'javascript:x',
          platform: TargetPlatform.android,
        )?.scheme,
        'javascript',
      );
      expect(
        AppStoreLinks.noticeTarget(play, platform: TargetPlatform.iOS),
        isNull,
      );
      for (final url in [null, play, 'https://example.com/update']) {
        expect(
          AppStoreLinks.updateTarget(url, platform: TargetPlatform.iOS),
          isNull,
        );
      }
    },
  );
  for (final size in [
    const Size(390, 844),
    const Size(834, 1194),
    const Size(1194, 834),
  ]) {
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      testWidgets('$platform $size permission copy and sources', (
        tester,
      ) async {
        PermissionService.platformOverrideForTest = platform;
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          ChangeNotifierProvider(
            create: (_) => ReportProvider(),
            child: const MaterialApp(home: PermissionScreen()),
          ),
        );
        await tester.pumpAndSettle();
        if (platform == TargetPlatform.iOS) {
          expect(find.text('알림 표시 권한'), findsOneWidget);
          expect(find.textContaining('다른 앱의 알림은 읽을 수 없어요.'), findsOneWidget);
          expect(find.text('배터리 최적화 제외'), findsNothing);
          expect(find.text('알림 접근 권한'), findsNothing);
        } else {
          expect(find.text('알림 표시 권한 (Android 13+)'), findsOneWidget);
          expect(find.text('배터리 최적화 제외'), findsOneWidget);
          expect(find.text('알림 접근 권한'), findsOneWidget);
          expect(
            find.text(
              '선택한 공식 앱·카카오톡·문자 알림에서 신고번호를 자동으로 찾고,\n동기화 결과를 알림으로 받으려면\n아래 권한이 모두 필요합니다.',
            ),
            findsOneWidget,
          );
        }
        expect(
          find.text(
            platform == TargetPlatform.iOS
                ? '알림 표시 권한이 꺼져 있어 동기화 결과 알림을 받을 수 없어요.'
                : '허용되지 않은 권한이 있어 알림 자동 처리가 제한될 수 있어요.',
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(child: NotificationSourcesCard()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text('이 기기에서는 다른 앱의 알림을 직접 읽을 수 없어요.'),
          platform == TargetPlatform.iOS ? findsOneWidget : findsNothing,
        );
        expect(
          find.text(
            platform == TargetPlatform.iOS
                ? '알림에서 찾은 신고번호를 받아 동기화할 때 사용할 설정입니다.'
                : '선택한 곳의 알림에서 신고번호를 찾아 해당 신고를 동기화합니다.',
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    }
  }
  for (final size in [
    const Size(390, 844),
    const Size(834, 1194),
    const Size(1194, 834),
  ]) {
    testWidgets('iOS login input width at $size', (tester) async {
      PermissionService.platformOverrideForTest = TargetPlatform.iOS;
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ChangeNotifierProvider(
          create: (_) => ReportProvider(),
          child: const MaterialApp(home: SetupScreen()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNWidgets(3));
      for (final field in find.byType(TextField).evaluate()) {
        final box = field.renderObject! as RenderBox;
        expect(box.size.width, lessThanOrEqualTo(560));
        expect(
          box.size.width,
          closeTo(size.width < 608 ? size.width - 48 : 560, 1),
        );
      }
      expect(tester.takeException(), isNull);
    });
  }
  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('$platform account backup guide', (tester) async {
      PermissionService.platformOverrideForTest = platform;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => confirmOfficialAccountReset(context),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Documents/mysafetyreport'),
        platform == TargetPlatform.android ? findsOneWidget : findsNothing,
      );
      expect(
        find.textContaining('앱 안의 파일 목록에 백업합니다.'),
        platform == TargetPlatform.iOS ? findsOneWidget : findsNothing,
      );
    });
  }
  testWidgets(
    'iOS work log explicitly unsupported without calling Android channel',
    (tester) async {
      PermissionService.platformOverrideForTest = TargetPlatform.iOS;
      var ownerReads = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: WorkLogScreen(
            owner: () async {
              ownerReads++;
              return 'synthetic';
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('이 기기에서는 작동 기록을 아직 지원하지 않아요.'), findsOneWidget);
      expect(find.textContaining('최근 14일'), findsNothing);
      expect(ownerReads, 0);
    },
  );
  testWidgets('iOS granted notification copy describes display permission', (
    tester,
  ) async {
    PermissionService.platformOverrideForTest = TargetPlatform.iOS;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (call) async => call.method == 'checkPermissionStatus' ? 1 : null,
    );
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => ReportProvider(),
        child: const MaterialApp(home: PermissionScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('동기화 결과를 알림으로 받을 수 있도록 권한을 허용했어요.'), findsOneWidget);
    expect(find.text('필수 권한이 모두 허용됐어요. 알림 자동 처리가 켜집니다.'), findsNothing);
  });
  test('unsupported file guidance fits iPhone and iPad', () {
    expect(
      const OfficialIosTransportException('unsupported_host').userMessage,
      '이 파일은 이 기기에서 아직 불러올 수 없어요.',
    );
  });
}
