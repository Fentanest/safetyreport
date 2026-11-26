import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 2026-09-24 제보: Standalone 에서 동기화하려는데 "토큰 만료"가 떴다.
/// 원인: 자동 재로그인의 모든 실패(네트워크·점검 포함)를 '토큰 만료'로 알렸고, 재로그인이 겹칠 수 있었다.
/// 실제 안전신문고 로그인은 호출하지 않는다(loginOverride).
void main() {
  late int loginCalls;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    StandaloneAuthService.invalidateOperations();
    loginCalls = 0;
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
    });
    StandaloneAuthService.passwordReaderOverride = () async => 'pw';
    StandaloneAuthService.transientRetryDelay = Duration.zero;
  });

  tearDown(() {
    StandaloneAuthService.loginOverride = null;
    StandaloneAuthService.passwordReaderOverride = null;
  });

  test('동시에 여러 곳에서 재로그인해도 로그인은 한 번만 한다', () async {
    final gate = Completer<void>();
    StandaloneAuthService.loginOverride = (u, p) async {
      loginCalls++;
      await gate.future;
      return 'token-1';
    };

    final a = StandaloneAuthService.relogin();
    final b = StandaloneAuthService.relogin();
    final c = StandaloneAuthService.refreshSessionIfNeeded(force: true);
    gate.complete();
    final results = await Future.wait([a, b]);
    await c;

    expect(loginCalls, 1);
    expect(results.map((r) => r.token), ['token-1', 'token-1']);
    final status = await StandaloneAuthService.lastReloginStatus();
    expect(status!.outcome, ReloginOutcome.success);
  });

  test(
    'old relogin cannot overwrite the new account result or clear its in-flight future',
    () async {
      final oldStarted = Completer<void>();
      final oldReply = Completer<String>();
      final newStarted = Completer<void>();
      final newReply = Completer<String>();
      StandaloneAuthService.loginOverride = (username, password) {
        if (username == 'tester') {
          oldStarted.complete();
          return oldReply.future;
        }
        if (!newStarted.isCompleted) newStarted.complete();
        loginCalls++;
        return newReply.future;
      };
      final old = StandaloneAuthService.relogin();
      await oldStarted.future;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'new-account');
      StandaloneAuthService.invalidateOperations();
      final current = StandaloneAuthService.relogin();
      await newStarted.future;
      oldReply.complete('old-token');
      expect((await old).outcome, ReloginOutcome.transient);
      final joined = StandaloneAuthService.relogin();
      newReply.complete('new-token');
      expect((await current).token, 'new-token');
      expect((await joined).token, 'new-token');
      expect(loginCalls, 1);
      expect(
        (await StandaloneAuthService.lastReloginStatus())!.outcome,
        ReloginOutcome.success,
      );
    },
  );

  test('네트워크·점검 오류는 한 번 더 시도하고, 재로그인 안내가 아닌 일시 오류로 알린다', () async {
    StandaloneAuthService.loginOverride = (u, p) async {
      loginCalls++;
      throw const AuthTemporarilyUnavailableException('점검 중');
    };

    final r = await StandaloneAuthService.relogin();
    expect(loginCalls, 2);
    expect(r.outcome, ReloginOutcome.transient);
    expect(r.needsManualLogin, isFalse);
    await expectLater(
      StandaloneAuthService.ensureValidToken(),
      throwsA(isA<AuthTemporarilyUnavailableException>()),
    );
    final status = await StandaloneAuthService.lastReloginStatus();
    expect(status!.outcome, ReloginOutcome.transient);
    expect(status.needsManualLogin, isFalse);
  });

  test('비밀번호 거부는 재시도하지 않고 재로그인 안내(TokenExpiredException)', () async {
    StandaloneAuthService.loginOverride = (u, p) async {
      loginCalls++;
      throw const LoginRejectedException(
        '아이디 또는 비밀번호가 올바르지 않습니다.',
        httpStatus: 401,
      );
    };

    final r = await StandaloneAuthService.relogin();
    expect(loginCalls, 1);
    expect(r.outcome, ReloginOutcome.rejected);
    expect(r.needsManualLogin, isTrue);
    final repeated = await StandaloneAuthService.relogin();
    expect(repeated.outcome, ReloginOutcome.rejected);
    expect(repeated.message, r.message);
    expect(repeated.httpStatus, 401);
    await expectLater(
      StandaloneAuthService.ensureValidToken(),
      throwsA(
        isA<TokenExpiredException>().having(
          (e) => e.message,
          'message',
          contains('재로그인'),
        ),
      ),
    );
    expect(loginCalls, 1);
  });

  test('changing the saved username releases the previous rejection', () async {
    StandaloneAuthService.loginOverride = (username, _) async {
      loginCalls++;
      if (username == 'tester') {
        throw const LoginRejectedException('로그인이 거부됐어요.', httpStatus: 401);
      }
      return 'new-token';
    };
    expect(
      (await StandaloneAuthService.relogin()).outcome,
      ReloginOutcome.rejected,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.standaloneUsername, 'other-account');
    expect(await StandaloneAuthService.lastReloginStatus(), isNull);
    expect((await StandaloneAuthService.relogin()).token, 'new-token');
    expect(loginCalls, 2);
  });

  test('저장된 비밀번호가 없거나 보안 저장소를 못 읽으면 로그인 시도 없이 재로그인 안내', () async {
    StandaloneAuthService.loginOverride = (u, p) async {
      loginCalls++;
      return 'unused';
    };
    StandaloneAuthService.passwordReaderOverride = () async =>
        throw Exception('keystore');

    final r = await StandaloneAuthService.relogin();
    expect(loginCalls, 0);
    expect(r.outcome, ReloginOutcome.noCredentials);
    expect(await StandaloneAuthService.tryAutoRelogin(), isNull);
  });

  test('유효한 토큰이 있으면 로그인하지 않는다', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.standaloneToken: 'cached',
      AppPrefsKeys.standaloneTokenUsername:
          'tester', // 토큰은 받은 아이디를 함께 기록한다(기술일지 A2-01)
      AppPrefsKeys.standaloneTokenExpiresAt: DateTime.now()
          .add(const Duration(minutes: 30))
          .millisecondsSinceEpoch,
    });
    StandaloneAuthService.loginOverride = (u, p) async {
      loginCalls++;
      return 'new';
    };

    await StandaloneAuthService.saveToken(
      'cached',
      username: 'tester',
      cookies: {'JSESSIONID': 'fixture'},
    );
    expect(await StandaloneAuthService.ensureValidToken(), 'cached');
    await StandaloneAuthService.refreshSessionIfNeeded();
    expect(loginCalls, 0);
  });

  // 2026-10-30: 포털 토큰이 10분짜리가 됐다. 남은 4분짜리 토큰은 그대로 쓰고, 60초 여유 안쪽이면 다시 로그인한다.
  test('10분 토큰은 만료 60초 전까지 재로그인 없이 쓴다', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
    });
    StandaloneAuthService.loginOverride = (u, p) async {
      loginCalls++;
      return 'new';
    };
    await StandaloneAuthService.saveToken(
      'cached',
      username: 'tester',
      cookies: {'JSESSIONID': 'fixture'},
      expiresAt: DateTime.now()
          .add(const Duration(minutes: 4))
          .millisecondsSinceEpoch,
    );
    expect(await StandaloneAuthService.isTokenValid(), isTrue);
    await StandaloneAuthService.saveToken(
      'cached',
      username: 'tester',
      cookies: {'JSESSIONID': 'fixture'},
      expiresAt: DateTime.now()
          .add(const Duration(seconds: 30))
          .millisecondsSinceEpoch,
    );
    expect(await StandaloneAuthService.isTokenValid(), isFalse);
    expect(loginCalls, 0);
  });

  // 기술일지 A2-01: 계정을 바꾼 뒤 이전 계정 토큰을 쓰지 않는다(서버 auth_token.json username 과 같은 규칙).
  test('다른 아이디로 받은 토큰은 쓰지 않고 다시 로그인한다', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.standaloneToken: 'old-account-token',
      AppPrefsKeys.standaloneTokenUsername: 'old-account',
      AppPrefsKeys.standaloneTokenExpiresAt: DateTime.now()
          .add(const Duration(minutes: 30))
          .millisecondsSinceEpoch,
    });
    StandaloneAuthService.loginOverride = (u, p) async {
      loginCalls++;
      expect(u, 'tester');
      return 'tester-token';
    };

    expect(await StandaloneAuthService.isTokenValid(), isFalse);
    expect(await StandaloneAuthService.getStoredToken(), isNull);
    expect(await StandaloneAuthService.ensureValidToken(), 'tester-token');
    expect(loginCalls, 1);
  });

  test('받은 아이디가 기록되지 않은 옛 토큰도 한 번 다시 로그인한다', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.standaloneToken: 'legacy-token',
      AppPrefsKeys.standaloneTokenExpiresAt: DateTime.now()
          .add(const Duration(minutes: 30))
          .millisecondsSinceEpoch,
    });
    expect(await StandaloneAuthService.isTokenValid(), isFalse);
  });

  test('자동 재로그인 저장은 그 사이 아이디가 바뀌었으면 쓰지 않는다(다른 isolate 의 계정 변경)', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'new-account',
    });
    await expectLater(
      StandaloneAuthService.saveToken(
        'old-account-token',
        expiresAt: DateTime.now()
            .add(const Duration(hours: 1))
            .millisecondsSinceEpoch,
        username: 'old-account',
        requireCurrentUsername: true,
      ),
      throwsA(isA<AuthTemporarilyUnavailableException>()),
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(AppPrefsKeys.standaloneToken), isNull);
    expect(prefs.getString(AppPrefsKeys.standaloneTokenUsername), isNull);

    await StandaloneAuthService.saveToken(
      'new-account-token',
      expiresAt: DateTime.now()
          .add(const Duration(hours: 1))
          .millisecondsSinceEpoch,
      username: 'new-account',
      requireCurrentUsername: true,
    );
    expect(await StandaloneAuthService.getStoredToken(), 'new-account-token');
  });
}
