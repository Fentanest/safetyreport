// 206을 거치지 않는 폰 DB 주인 확인(직접 카카오 로그인) 시험.
//
// 206·정부 서버를 쓰지 않는다. SDK 뒷면은 가짜, 저장은 SharedPreferences
// mock 이다. 번호·토큰·키 원문을 로그·산출물에 적지 않는다(고정 문구만 단언).
import '../support/kakao_owner.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:kakao_flutter_sdk_user/kakao_flutter_sdk_user.dart' as kakao;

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
  Future<kakao.OAuthToken> login(KakaoLoginMethod method, String nonce) async {
    calls.add(method.name);
    await onLogin?.call();
    final e = loginError;
    if (e != null) throw e;
    return fixtureKakaoToken(nonce);
  }

  @override
  Future<LocalOwnerAccount> account(
    kakao.OAuthToken token,
    KakaoLoginMethod method,
  ) async {
    calls.add('me');
    final e = meError;
    if (e != null) throw e;
    return LocalOwnerAccount(memberId: '$memberId', method: method);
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
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
  });

  group('DirectKakaoOwner.verify', () {
    test(
      'talk installed → talk login → verified numeric id, persisted',
      () async {
        final owner = DirectKakaoOwner(
          backend: _FakeBackend(),
          nativeAppKey: 'test-key',
        );
        final result = await owner.verify(
          interaction: acceptTestOwner,
          current: () => true,
        );
        expect(result, isA<LocalOwnerVerified>());
        expect((result as LocalOwnerVerified).memberId, '910001');
        expect(await owner.currentKakaoId(), isNull);
        expect(await owner.accept(result, current: () async => true), isTrue);
        expect(await owner.currentKakaoId(), '910001');
        // 재시작(새 인스턴스) 뒤에도 저장된 주인으로 이어진다.
        final reopened = DirectKakaoOwner(
          backend: _FakeBackend(),
          nativeAppKey: 'test-key',
        );
        expect(await reopened.currentKakaoId(), '910001');
      },
    );

    test('no talk → only direct account choice', () async {
      final backend = _FakeBackend(installed: false);
      final owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'k');
      final result = await owner.verify(
        interaction: acceptTestOwner,
        current: () => true,
      );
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
      expect(
        await owner.verify(interaction: acceptTestOwner, current: () => true),
        isA<LocalOwnerCancelled>(),
      );
      expect(await owner.currentKakaoId(), isNull);
    });

    test('empty key → notConfigured without touching SDK', () async {
      final backend = _FakeBackend();
      final owner = DirectKakaoOwner(backend: backend, nativeAppKey: '');
      final result = await owner.verify(
        interaction: acceptTestOwner,
        current: () => true,
      );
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
      final result = await owner.verify(
        interaction: acceptTestOwner,
        current: () => true,
      );
      expect(result, isA<LocalOwnerFailure>());
      expect(await owner.currentKakaoId(), isNull);
    });

    test('program error (Error) is not swallowed as login failure', () async {
      final owner = DirectKakaoOwner(
        backend: _FakeBackend(meError: StateError('code defect')),
        nativeAppKey: 'k',
      );
      await expectLater(
        owner.verify(interaction: acceptTestOwner, current: () => true),
        throwsStateError,
      );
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
        final result = await owner.verify(
          interaction: acceptTestOwner,
          current: () => true,
        );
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
      final result = await owner.verify(
        interaction: acceptTestOwner,
        current: () => true,
      );
      expect(result, isA<LocalOwnerFailure>());
      // 동시 실행의 새 확인을 덮어쓰지 않는다.
      expect(await owner.currentKakaoId(), '910002');
    });

    test('late A cannot become the candidate of a newer B attempt', () async {
      final started = Completer<void>();
      final delayed = Completer<void>();
      final a = DirectKakaoOwner(
        backend: _FakeBackend(
          onLogin: () {
            started.complete();
            return delayed.future;
          },
        ),
        nativeAppKey: 'test-key',
      );
      final b = DirectKakaoOwner(
        backend: _FakeBackend(memberId: 910002),
        nativeAppKey: 'test-key',
      );
      final first = a.verify(interaction: acceptTestOwner, current: () => true);
      await started.future;
      final second = b.verify(
        interaction: acceptTestOwner,
        current: () => true,
      );
      delayed.complete();
      expect(
        await first,
        isA<LocalOwnerFailure>().having(
          (failure) => failure.kind,
          'kind',
          LocalOwnerFailureKind.scopeChanged,
        ),
      );
      final accepted = await second as LocalOwnerVerified;
      expect(await b.currentKakaoId(), isNull);
      expect(await b.accept(accepted, current: () async => true), isTrue);
      expect(await b.currentKakaoId(), '910002');
    });

    test(
      'an import failure keeps the previously accepted credential',
      () async {
        final backend = FakeDirectKakaoBackend();
        final owner = DirectKakaoOwner(
          backend: backend,
          nativeAppKey: 'test-key',
        );
        final verified = await owner.verify(
          interaction: acceptTestOwner,
          current: () => true,
        ) as LocalOwnerVerified;
        expect(await owner.accept(verified, current: () async => true), isTrue);
        final old = await owner.acceptedCredential(testKakaoId);
        backend.memberId++;
        await expectLater(
          owner.verifyForImport(
            interaction: acceptTestOwner,
            current: () => true,
            purpose: ImportPurpose.backupRestore,
            sourcePath: '/nonexistent/source.db',
          ),
          throwsA(isA<LocalOwnerFailure>()),
        );
        final current = await owner.acceptedCredential(testKakaoId);
        expect(current != null && current.nonce == old?.nonce, isTrue);
        expect(await owner.acceptedCredential('${backend.memberId}'), isNull);
      },
    );

    test(
      'SDK cancellation and build/auth configuration failures stay distinct',
      () async {
        for (final error in [
          kakao.KakaoAuthException(kakao.AuthErrorCause.accessDenied, null),
          kakao.KakaoClientException(kakao.ClientErrorCause.cancelled, ''),
        ]) {
          final owner = DirectKakaoOwner(
            backend: _FakeBackend(loginError: error),
            nativeAppKey: 'test-key',
          );
          expect(
            await owner.verify(
              interaction: acceptTestOwner,
              current: () => true,
            ),
            isA<LocalOwnerCancelled>(),
          );
        }
        final owner = DirectKakaoOwner(
          backend: _FakeBackend(
            loginError: kakao.KakaoAuthException(
              kakao.AuthErrorCause.invalidClient,
              null,
            ),
          ),
          nativeAppKey: 'test-key',
        );
        expect(
          await owner.verify(interaction: acceptTestOwner, current: () => true),
          isA<LocalOwnerFailure>().having(
            (e) => e.kind,
            'kind',
            LocalOwnerFailureKind.notConfigured,
          ),
        );
      },
    );

    test('failure carries no id/token/key text', () async {
      final owner = DirectKakaoOwner(
        backend: _FakeBackend(
          loginError: Exception('boom kakao123 token=abc'),
        ),
        nativeAppKey: 'k',
      );
      final result = await owner.verify(
        interaction: acceptTestOwner,
        current: () => true,
      );
      expect(result, isA<LocalOwnerFailure>());
      final message = (result as LocalOwnerFailure).message;
      expect(message, isNot(contains('kakao123')));
      expect(message, isNot(contains('abc')));
    });

    test('synthetic SDK failures record closed step and code only', () async {
      final lines = <String>[];
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = null);

      Map<String, Object?> lastOwnerError() {
        final records = lines
            .where((line) => line.startsWith('${RuntimeDiagnostics.tag} '))
            .map(
              (line) =>
                  jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1))
                      as Map<String, Object?>,
            );
        return records.lastWhere(
          (record) =>
              record['event'] == 'owner' && record['stage'] == 'error',
        );
      }

      // 1) SDK 로그인 실패: 통신 끊김.
      var owner = DirectKakaoOwner(
        backend: _FakeBackend(
          memberId: 910007,
          loginError: const SocketException('canary-login-down'),
        ),
        nativeAppKey: 'k',
      );
      var result = await owner.verify(
        interaction: acceptTestOwner,
        current: () => true,
      );
      expect(
        result,
        isA<LocalOwnerFailure>().having(
          (failure) => failure.kind,
          'kind',
          LocalOwnerFailureKind.network,
        ),
      );
      var record = lastOwnerError();
      expect(record['phase'], 'login');
      expect(record['code'], 'fetch_failed_retryable');
      expect(lines.join(), isNot(contains('canary-login-down')));
      expect(lines.join(), isNot(contains('910007')));

      // 2) SDK 로그인 실패: 인가 콜백 설정 오류.
      owner = DirectKakaoOwner(
        backend: _FakeBackend(
          loginError: kakao.KakaoAuthException(
            kakao.AuthErrorCause.invalidClient,
            null,
          ),
        ),
        nativeAppKey: 'k',
      );
      result = await owner.verify(
        interaction: acceptTestOwner,
        current: () => true,
      );
      expect(
        result,
        isA<LocalOwnerFailure>().having(
          (failure) => failure.kind,
          'kind',
          LocalOwnerFailureKind.notConfigured,
        ),
      );
      record = lastOwnerError();
      expect(record['phase'], 'login');
      expect(record['code'], 'local_owner_not_configured');

      // 3) 로그인 방식 선택 콜백 실패.
      owner = DirectKakaoOwner(
        backend: _FakeBackend(memberId: 910007),
        nativeAppKey: 'k',
      );
      result = await owner.verify(
        interaction: (
          chooseMethod: (_) async => throw Exception('canary-choice-boom'),
          confirm: acceptTestOwner.confirm,
        ),
        current: () => true,
      );
      expect(
        result,
        isA<LocalOwnerFailure>().having(
          (failure) => failure.kind,
          'kind',
          LocalOwnerFailureKind.unknown,
        ),
      );
      record = lastOwnerError();
      expect(record['phase'], 'reauth');
      expect(record['code'], 'unknown');
      expect(lines.join(), isNot(contains('canary-choice-boom')));
      expect(lines.join(), isNot(contains('910007')));

      // 4) 주인 조회 실패: 번호 조회 호출 오류.
      owner = DirectKakaoOwner(
        backend: _FakeBackend(
          memberId: 910007,
          meError: const HttpException('canary-me-down'),
        ),
        nativeAppKey: 'k',
      );
      result = await owner.verify(
        interaction: acceptTestOwner,
        current: () => true,
      );
      expect(
        result,
        isA<LocalOwnerFailure>().having(
          (failure) => failure.kind,
          'kind',
          LocalOwnerFailureKind.network,
        ),
      );
      record = lastOwnerError();
      expect(record['phase'], 'local_check_failed');
      expect(record['code'], 'fetch_failed_retryable');
      expect(lines.join(), isNot(contains('canary-me-down')));
      expect(lines.join(), isNot(contains('910007')));

      // 5) 주인 조회 실패: 잘못된 번호 형식.
      owner = DirectKakaoOwner(
        backend: _FakeBackend(memberId: 0),
        nativeAppKey: 'k',
      );
      result = await owner.verify(
        interaction: acceptTestOwner,
        current: () => true,
      );
      expect(result, isA<LocalOwnerFailure>());
      record = lastOwnerError();
      expect(record['phase'], 'local_check_failed');
      expect(record['code'], 'unknown');

      // 6) 사용자 취소는 실패가 아니라 기록하지 않는다.
      final before = lines.length;
      owner = DirectKakaoOwner(
        backend: _FakeBackend(
          loginError: PlatformException(code: 'CANCELED'),
        ),
        nativeAppKey: 'k',
      );
      expect(
        await owner.verify(interaction: acceptTestOwner, current: () => true),
        isA<LocalOwnerCancelled>(),
      );
      expect(lines.length, before);
    });
  });

  test('a refused DB stamp restores the prior accepted credential', () async {
    final backend = FakeDirectKakaoBackend();
    final owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');
    Future<LocalOwnerVerified> verify() async => await owner.verify(
      interaction: acceptTestOwner, current: () => true,
    ) as LocalOwnerVerified;

    expect(await owner.accept(await verify(), current: () async => true), isTrue);
    final previous = await owner.acceptedCredential(testKakaoId);
    backend.memberId++;
    expect(await owner.accept(
      await verify(),
      current: () async => true,
      recordOwner: () async {
        expect(await owner.currentKakaoId(), '${backend.memberId}');
        return false;
      },
    ), isFalse);
    expect(await owner.currentKakaoId(), testKakaoId);
    final restored = await owner.acceptedCredential(testKakaoId);
    expect(restored != null && restored.reference == previous?.reference, isTrue);
  });

  group('verifyForImport', () {
    test('mints a ticket bound to member and generation', () async {
      final dir = await Directory.systemTemp.createTemp('sr_owner_verify_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/source.db';
      await File(path).writeAsString('fixture');
      final owner = DirectKakaoOwner(
        backend: _FakeBackend(),
        nativeAppKey: 'test-key',
      );
      final ticket = await owner.verifyForImport(
        interaction: acceptTestOwner,
        current: () => true,
        purpose: ImportPurpose.serverImport,
        sourcePath: path,
      );
      expect(ticket, isNotNull);
      // 같은 verify로 민 다음 가져오기는 이 티켓으로 통과한다(소모는 진입이 한다).
      await DirectKakaoOwner.instance.forgetForTest();
    });

    test('user cancel returns null (no ticket)', () async {
      final owner = DirectKakaoOwner(
        backend: _FakeBackend(
          loginError: PlatformException(code: 'CANCELED'),
        ),
        nativeAppKey: 'test-key',
      );
      expect(
        await owner.verifyForImport(
          interaction: acceptTestOwner,
          current: () => true,
          purpose: ImportPurpose.serverImport,
          sourcePath: 'test-source.db',
        ),
        isNull,
      );
    });

    test('missing source fails instead of minting', () async {
      SharedPreferences.setMockInitialValues({
        DirectKakaoOwner.prefsMemberIdKey: '910002',
      });
      final owner = DirectKakaoOwner(
        backend: _FakeBackend(),
        nativeAppKey: 'test-key',
      );
      await expectLater(
        owner.verifyForImport(
          interaction: acceptTestOwner,
          current: () => true,
          purpose: ImportPurpose.serverImport,
          sourcePath: '/nonexistent/source.db',
        ),
        throwsA(isA<LocalOwnerFailure>()),
      );
      expect(await owner.currentKakaoId(), '910002');
    });

    test('fake identity refuses to mint (real issuer only)', () async {
      final fake = FakeLocalOwnerIdentity(memberId: '910001');
      await expectLater(
        fake.verifyForImport(
          interaction: acceptTestOwner,
          current: () => true,
          purpose: ImportPurpose.serverImport,
          sourcePath: 'x',
        ),
        throwsUnsupportedError,
      );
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
      expect(
        await fake.verify(interaction: acceptTestOwner, current: () => true),
        isA<LocalOwnerFailure>(),
      );
      expect(await fake.currentKakaoId(), isNull);
      fake.setMemberId('910001');
      expect(
        (await fake.verify(
          interaction: acceptTestOwner,
          current: () => true,
        ) as LocalOwnerVerified).memberId,
        '910001',
      );
      fake.answer(const LocalOwnerCancelled());
      expect(
        await fake.verify(interaction: acceptTestOwner, current: () => true),
        isA<LocalOwnerCancelled>(),
      );
    });
  });

  group('LocalDbService default provider (206-free)', () {
    late Directory databaseDirectory;
    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      databaseDirectory = await Directory.systemTemp.createTemp('owner-reader-');
      await databaseFactory.setDatabasesPath(databaseDirectory.path);
    });
    tearDown(() => databaseDirectory.delete(recursive: true));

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
