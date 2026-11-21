// D361: App Store 주소가 없을 때 iPhone 필수 업데이트 화면은 버튼 대신 출시 준비 안내를 보인다.
// Android(주소가 있음)는 기존과 똑같이 버튼을 보인다. 네트워크 없음.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/update_requirement.dart';
import 'package:safetyreport/screens/update_required_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community/fake_account.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    setUpSecureStorage();
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() {
    UpdateRequiredScreen.installerForTest = null;
    UpdateRequiredScreen.immediateUpdateForTest = null;
    UpdateRequiredScreen.launcherForTest = null;
  });

  testWidgets('iOS without store address hides button and shows notice', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final auth = StubAuthService()
      ..setPhase(CommunityAccountPhase.connected);
    await tester.pumpWidget(
      MaterialApp(
        home: UpdateRequiredScreen(
          auth: auth,
          requirement: const UpdateRequirement(
            locked: true,
            minVersion: '2.5.1',
            message: '안내',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('updateRequiredButton')), findsNothing);
    expect(
      find.byKey(const Key('updateRequiredNoStoreNotice')),
      findsOneWidget,
    );
    expect(
      find.text('App Store 출시를 준비하고 있어요. 출시되면 이 화면에서 바로 업데이트할 수 있어요.'),
      findsOneWidget,
    );
    expect(find.text('앱을 업데이트해 주세요'), findsOneWidget);
    expect(
      find.textContaining('휴대폰에 저장된 신고 내용은 그대로 남아 있어요.'),
      findsOneWidget,
    );
    expect(find.text('필요한 버전: 2.5.1 이상'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    debugDefaultTargetPlatformOverride = null;
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android keeps button and hides the notice', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    UpdateRequiredScreen.installerForTest = () async => 'com.android.vending';
    UpdateRequiredScreen.immediateUpdateForTest = () async => false;
    final opened = <Uri>[];
    UpdateRequiredScreen.launcherForTest = (uri) async {
      opened.add(uri);
      return true;
    };
    final auth = StubAuthService()
      ..setPhase(CommunityAccountPhase.connected);
    await tester.pumpWidget(
      MaterialApp(
        home: UpdateRequiredScreen(
          auth: auth,
          requirement: const UpdateRequirement(
            locked: true,
            minVersion: '2.5.1',
            message: '안내',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('updateRequiredButton')), findsOneWidget);
    expect(
      find.byKey(const Key('updateRequiredNoStoreNotice')),
      findsNothing,
    );
    await tester.tap(find.text('업데이트'));
    await tester.pumpAndSettle();
    expect(opened.single.toString(), playStoreUrl);
    await tester.pumpWidget(const SizedBox.shrink());
    debugDefaultTargetPlatformOverride = null;
    expect(tester.takeException(), isNull);
  });
}
