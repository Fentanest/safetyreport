import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/report/report_env.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 하루 1회 백그라운드 로그인 점검. 실제 안전신문고 로그인은 호출하지 않는다(loginOverride).
void main() {
  late int loginCalls;
  late DateTime clock;
  final shown = <Map<String, Object?>>[];
  final previousShow = UserActionNotifier.show;
  final previousPermission = UserActionNotifier.permissionGranted;
  Future<bool> runAt(DateTime time) {
    clock = time;
    return BackgroundLoginCheck.run(now: time);
  }

  Future<void> setPrefs(Map<String, Object> extra) async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.secureStorageV10Migrated: true, // 포그라운드 앱이 보안 저장소 이관을 끝낸 설치본
      ...extra,
    });
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    loginCalls = 0;
    clock = DateTime.now();
    ReportEnv.now = () => clock;
    shown.clear();
    UserActionNotifier.show = (args) async => shown.add(args);
    UserActionNotifier.permissionGranted = () async => true;
    UserActionNotifier.items.value = const [];
    await setPrefs({});
    StandaloneAuthService.passwordReaderOverride = () async => 'pw';
    StandaloneAuthService.transientRetryDelay = Duration.zero;
  });

  tearDown(() {
    ReportEnv.reset();
    UserActionNotifier.show = previousShow;
    UserActionNotifier.permissionGranted = previousPermission;
    StandaloneAuthService.loginOverride = null;
    StandaloneAuthService.passwordReaderOverride = null;
  });

  void loginThrows(Object error) {
    StandaloneAuthService.loginOverride = (u, p) async {
      loginCalls++;
      throw error;
    };
  }

  Future<int?> alert() async => (await SharedPreferences.getInstance()).getInt(
    'standalone_auth_action_last_at',
  );

  test('비밀번호가 거부되면 재로그인 알림을 요청하고, 72시간 안에는 다시 알리지 않는다', () async {
    loginThrows(const LoginRejectedException('비밀번호 불일치'));
    final t0 = DateTime(2026, 9, 24, 3);

    expect(await runAt(t0), isTrue);
    expect(await alert(), t0.millisecondsSinceEpoch);
    expect(
      shown.single['body'],
      UserActionNotifier.notificationText(
        UserActionNotifier.reasonOfficialLogin,
      ),
    );

    expect(await runAt(t0.add(const Duration(hours: 24))), isFalse);
    expect(await runAt(t0.add(const Duration(hours: 73))), isTrue);
  });

  test('네트워크·점검 오류는 알리지 않는다(다음 날 다시)', () async {
    loginThrows(const AuthTemporarilyUnavailableException('점검 중'));
    expect(await BackgroundLoginCheck.run(), isFalse);
    expect(await alert(), isNull);
    expect(loginCalls, 2);
  });

  test('로그인 성공이면 알리지 않는다', () async {
    StandaloneAuthService.loginOverride = (u, p) async {
      loginCalls++;
      return 'token';
    };
    expect(await BackgroundLoginCheck.run(), isFalse);
    expect(loginCalls, 1);
    expect(await alert(), isNull);
  });

  test('Client 모드·데모·살아 있는 토큰이면 로그인하지 않는다', () async {
    loginThrows(const LoginRejectedException('x'));

    await setPrefs({AppPrefsKeys.appMode: 'server'});
    expect(await BackgroundLoginCheck.run(), isFalse);

    await setPrefs({AppPrefsKeys.standaloneDemoMode: true});
    expect(await BackgroundLoginCheck.run(), isFalse);

    await setPrefs({
      AppPrefsKeys.standaloneToken: 't',
      AppPrefsKeys.standaloneTokenUsername:
          'tester', // 토큰은 받은 아이디를 함께 기록한다(기술일지 A2-01)
      AppPrefsKeys.standaloneTokenExpiresAt: DateTime.now()
          .add(const Duration(minutes: 30))
          .millisecondsSinceEpoch,
    });
    await StandaloneAuthService.saveToken(
      't',
      username: 'tester',
      cookies: {'JSESSIONID': 'fixture'},
    );
    expect(await BackgroundLoginCheck.run(), isFalse);

    expect(loginCalls, 0);
  });
}
