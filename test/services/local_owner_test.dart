// 206을 거치지 않는 폰 DB 주인 확인(직접 카카오 로그인) 시험.
//
// 206·정부 서버를 쓰지 않는다. SDK 뒷면은 가짜, 저장은 SharedPreferences
// mock 이다. 번호·토큰·키 원문을 로그·산출물에 적지 않는다(고정 문구만 단언).
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeBackend implements DirectKakaoBackend {
  _FakeBackend({
    this.installed = true,
    this.memberId = 910001,
    this.loginError,
    this.meError,
    this.onLogin,
  });

  final bool installed;
  final int memberId;
  final Object? loginError;
  final Object? meError;
  final Future<void> Function()? onLogin;
  final List<String> calls = [];
  bool initialized = false;

  @override
  Future<void> ensureInitialized(String nativeAppKey) async {
    if (nativeAppKey.isEmpty) throw StateError('key required');
    initialized = true;
  }

  @override
  Future<bool> isKakaoTalkInstalled() async {
    calls.add('installed');
    return installed;
  }

  @override
  Future<void> loginWithTalk() async {
    calls.add('talk');
    await onLogin?.call();
    final e = loginError;
    if (e != null) throw e;
  }

  @override
  Future<void> loginWithAccount() async {
    calls.add('account');
    await onLogin?.call();
    final e = loginError;
    if (e != null) throw e;
  }

  @override
  Future<int> myMemberId() async {
    calls.add('me');
    final e = meError;
    if (e != null) throw e;
    return memberId;
  }
}

class _NoHttp {
  static Future<T> run<T>(Future<T> Function() body) =>
      HttpOverrides.runZoned(body, createHttpClient: (_) {
        throw const SocketException('blocked: no network in owner check');
      });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
  });

  group('DirectKakaoOwner.verify', () {
    test('talk installed → talk login → verified numeric id, persisted', () async {
      final owner = DirectKakaoOwner(
        backend: _FakeBackend(),
        nativeAppKey: 'test-key',
      );
      final result = await owner.verify();
      expect(result, isA<LocalOwnerVerified>());
      expect((result as LocalOwnerVerified).memberId, '910001');
      expect(await owner.currentKakaoId(), '910001');
      // 재시작(새 인스턴스) 뒤에도 저장된 주인으로 이어진다.
      final reopened = DirectKakaoOwner(
        backend: _FakeBackend(),
        nativeAppKey: 'test-key',
      );
      expect(await reopened.currentKakaoId(), '910001');
    });

    test('no talk → account login fallback', () async {
      final backend = _FakeBackend(installed: false);
      final owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'k');
      final result = await owner.verify();
      expect(result, isA<LocalOwnerVerified>());
      expect(backend.calls, ['installed', 'account', 'me']);
    });

    test('user cancel → cancelled, nothing stored', () async {
      final owner = DirectKakaoOwner(
        backend: _FakeBackend(
          loginError: PlatformException(code: 'CANCELED'),
        ),
        nativeAppKey: 'k',
      );
      expect(await owner.verify(), isA<LocalOwnerCancelled>());
      expect(await owner.currentKakaoId(), isNull);
    });

    test('empty key → notConfigured without touching SDK', () async {
      final backend = _FakeBackend();
      final owner = DirectKakaoOwner(backend: backend, nativeAppKey: '');
      final result = await owner.verify();
      expect(result, isA<LocalOwnerFailure>());
      expect(
        (result as LocalOwnerFailure).kind,
        LocalOwnerFailureKind.notConfigured,
      );
      expect(backend.initialized, isFalse);
      expect(backend.calls, isEmpty);
    });

    test('invalid id → failure, nothing stored', () async {      final owner = DirectKakaoOwner(
        backend: _FakeBackend(memberId: 0),
        nativeAppKey: 'k',
      );
      final result = await owner.verify();
      expect(result, isA<LocalOwnerFailure>());
      expect(await owner.currentKakaoId(), isNull);
    });

    test('program error (Error) is not swallowed as login failure', () async {
      final owner = DirectKakaoOwner(
        backend: _FakeBackend(meError: StateError('code defect')),
        nativeAppKey: 'k',
      );
      await expectLater(owner.verify(), throwsStateError);
      expect(await owner.currentKakaoId(), isNull);
    });

    test('network error → network kind', () async {
      for (final error in [
        const SocketException('down'),
        TimeoutException('t'),
        const HttpException('h'),
      ]) {
        SharedPreferences.setMockInitialValues({});
        final owner = DirectKakaoOwner(
          backend: _FakeBackend(meError: error),
          nativeAppKey: 'k',
        );
        final result = await owner.verify();
        expect(result, isA<LocalOwnerFailure>());
        expect(
          (result as LocalOwnerFailure).kind,
          LocalOwnerFailureKind.network,
        );
      }
    });

    test('concurrent write mid-flight → own result discarded', () async {
      final backend = _FakeBackend(
        onLogin: () async {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, '910002');
        },
      );
      final owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'k');
      final result = await owner.verify();
      expect(result, isA<LocalOwnerFailure>());
      // 동시 실행의 새 확인을 덮어쓰지 않는다.
      expect(await owner.currentKakaoId(), '910002');
    });

    test('failure carries no id/token/key text', () async {
      final owner = DirectKakaoOwner(
        backend: _FakeBackend(
          loginError: Exception('boom kakao123 token=abc'),
        ),
        nativeAppKey: 'k',
      );
      final result = await owner.verify();
      expect(result, isA<LocalOwnerFailure>());
      final message = (result as LocalOwnerFailure).message;
      expect(message, isNot(contains('kakao123')));
      expect(message, isNot(contains('abc')));
    });
  });

  group('import ticket', () {
    test('verify mints a ticket bound to member and generation', () async {
      final owner = DirectKakaoOwner(
        backend: _FakeBackend(),
        nativeAppKey: 'test-key',
      );
      expect(await DirectKakaoOwner.instance.peekImportTicket(), isNull);
      expect(await owner.verify(), isA<LocalOwnerVerified>());
      final ticket = await DirectKakaoOwner.instance.peekImportTicket();
      expect(ticket, isNotNull);
      expect(ticket!.memberId, '910001');
      expect(ticket.nonce, isNotEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(
        ticket.generation,
        prefs.getInt('native_config_generation') ?? 0,
      );
      await DirectKakaoOwner.instance.consumeImportTicket();
      expect(await DirectKakaoOwner.instance.peekImportTicket(), isNull);
      await DirectKakaoOwner.instance.forgetForTest();
    });
  });

  group('sameLocalOwner', () {
    test('equal non-empty only', () {
      expect(sameLocalOwner('910001', '910001'), isTrue);
      expect(sameLocalOwner('910001', '910002'), isFalse);
      expect(sameLocalOwner(null, '910001'), isFalse);
      expect(sameLocalOwner('910001', null), isFalse);
      expect(sameLocalOwner('', ''), isFalse);
    });
  });

  group('FakeLocalOwnerIdentity', () {
    test('preset id verifies; empty fails; answer overrides', () async {
      final fake = FakeLocalOwnerIdentity();
      expect(await fake.verify(), isA<LocalOwnerFailure>());
      expect(await fake.currentKakaoId(), isNull);
      fake.setMemberId('910001');
      expect(
        (await fake.verify() as LocalOwnerVerified).memberId,
        '910001',
      );
      fake.answer(const LocalOwnerCancelled());
      expect(await fake.verify(), isA<LocalOwnerCancelled>());
    });
  });

  group('LocalDbService default provider (206-free)', () {
    test('no stored id → null without any HTTP', () async {
      await DirectKakaoOwner.instance.forgetForTest();
      await _NoHttp.run(() async {
        expect(await LocalDbService.currentKakaoId(), isNull);
      });
    });

    test('stored id → returned without any HTTP', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, '910001');
      await _NoHttp.run(() async {
        expect(await LocalDbService.currentKakaoId(), '910001');
      });
      await DirectKakaoOwner.instance.forgetForTest();
    });
  });
}
