import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/secure_storage_migration.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  setUp(() async {
    f = FenceFixture();
    await f.open();
    SharedPreferences.setMockInitialValues({
      'appMode': 'standalone',
      'themeMode': 'dark',
    });
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode({
        'user_id': 'A',
        'login_instance': 'A-1',
        'access_token': 'token',
        'refresh_token': 'refresh',
        'state': 'active',
      }),
    });
  });
  tearDown(() async {
    AuthCommitFenceBindings.sessionTransitions = null;
    await f.close();
  });
  test('A27 migration reset native/deleteAll sees T_begin first', () async {
    AuthCommitFenceBindings.sessionTransitions = ControllerSessionTransitions(
      f.controller,
    );
    var calls = 0;
    await SecureStorageMigration.resetForReauthentication(
      isAndroid: true,
      clearAndroidStorage: () async {
        AuthCommitFence.requireOutsideSql();
        calls++;
        expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
        expect(f.protection.open, 1);
        expect(f.latch, isNotNull);
        FlutterSecureStorage.setMockInitialValues({});
        return true;
      },
    );
    expect(calls, 1);
    expect((await f.fence.readAuthority())!.phase, AuthPhase.loggedOut);
    expect((await f.fence.readAuthority())!.generation, 2);
    expect(
      (await SharedPreferences.getInstance()).getString('themeMode'),
      'dark',
    );
  });
  test(
    'A27 absent provider cannot reset native storage or change mode preferences',
    () async {
      var calls = 0;
      // 1591f403 이후: 전환자 없음 + 세션 잔존이면 전용 코드로 거절한다.
      // 보호(호출 0·세션 보존·authority 불변)는 그대로 검증한다.
      await expectLater(
        SecureStorageMigration.resetForReauthentication(
          isAndroid: true,
          clearAndroidStorage: () async {
            calls++;
            return true;
          },
        ),
        throwsA(waitCode('secure_reset_session_remaining')),
      );
      final provider = ReportProvider();
      await expectLater(
        provider.resetConfig(),
        throwsA(waitCode('transition_provider_unavailable')),
      );
      expect(calls, 0);
      expect(
        (await SharedPreferences.getInstance()).getString('appMode'),
        'standalone',
      );
      expect(
        await const FlutterSecureStorage().read(
          key: CommunityAuthService.sessionKey,
        ),
        isNotNull,
      );
      expect((await f.fence.readAuthority())!.generation, 1);
      provider.dispose();
    },
  );
}
