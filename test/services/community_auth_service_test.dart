import '../support/auth_protocol_adapter.dart';
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../support/kakao_owner.dart';

import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _supabase = 'https://proj.supabase.test';
const _link = 'com.fentanest.mysafetyreport://auth/callback';
const _retryCode = '1176db42-6070-43cf-b520-90dd8545441f';
const _code = '0b6b2b1e-6f1c-4b8e-9d56-1d5e2f3a4b5c';

/// 가짜 Supabase Auth(GoTrue v2.197.0 모양). 실제 Supabase·카카오에는 닿지 않는다.
class _FakeAuth {
  final requests = <http.Request>[];
  var _serial = 0;
  String userId = 'user-a';
  String nickname = '테스터';
  /// 카카오 회원번호(identities[provider=kakao]). null 이면 카카오 identity 없음.
  String? kakaoId = '920001';
  /// 사용자가 고칠 수 있는 user_metadata 에 넣는 가짜 번호 — 쓰이면 안 된다.
  String? metadataProviderId;
  DateTime Function() now;
  http.Response Function(http.Request req)? pkceOverride;
  http.Response Function(http.Request req)? oidcOverride;
  http.Response Function(http.Request req)? refreshOverride;
  Completer<void>? refreshGate;
  Completer<void>? userEntered;
  Completer<void>? userRelease;
  bool throwOnRefresh = false;

  _FakeAuth(this.now);

  int count(String path, [String? grant]) => requests
      .where(
        (r) =>
            r.url.path == path &&
            (grant == null || r.url.queryParameters['grant_type'] == grant),
      )
      .length;

  http.Response _tokens() {
    _serial++;
    final exp = now().millisecondsSinceEpoch ~/ 1000 + 3600;
    return http.Response(
      jsonEncode({
        'access_token': 'acc-$_serial',
        'refresh_token': 'ref-$_serial',
        'token_type': 'bearer',
        'expires_in': 3600,
        'expires_at': exp,
        'user': {'id': userId},
      }),
      200,
    );
  }

  late final client = MockClient((req) async {
    requests.add(req);
    expect(req.url.origin, _supabase, reason: 'Supabase 외 주소 호출 금지');
    expect(req.headers['apikey'], 'sb_publishable_test');
    switch (req.url.path) {
      case '/auth/v1/token':
        final grant = req.url.queryParameters['grant_type'];
        if (grant == 'pkce') {
          if (pkceOverride != null) return pkceOverride!(req);
          return _tokens();
        }
        if (grant == 'id_token') return oidcOverride?.call(req) ?? _tokens();
        if (grant == 'refresh_token') {
          if (refreshGate != null) await refreshGate!.future;
          if (throwOnRefresh) throw http.ClientException('offline');
          if (refreshOverride != null) return refreshOverride!(req);
          return _tokens();
        }
        return http.Response('{}', 400);
      case '/auth/v1/user':
        userEntered?.complete();
        await userRelease?.future;
        // 헤더에 charset 이 없어도 UTF-8 로 읽어야 한다(한글 닉네임).
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'id': userId,
              'email': 'hidden@example.test',
              'user_metadata': {
                'nickname': nickname,
                'provider_id': ?metadataProviderId,
                'sub': ?metadataProviderId,
              },
              'identities': [
                if (kakaoId != null)
                  {
                    'provider': 'kakao',
                    'id': kakaoId,
                    'identity_data': {'provider_id': kakaoId, 'sub': kakaoId},
                  },
              ],
            }),
          ),
          200,
        );
      case '/auth/v1/logout':
        return http.Response('', 204);
    }
    return http.Response('not found', 404);
  });
}

/// 세션 키 첫 쓰기를 실패시키는 보안 저장소(서버 기술일지 2026-10-04 D2-05 회귀).
class _FailFirstSessionWrite extends FlutterSecureStorage {
  _FailFirstSessionWrite() : super();
  int failures = 1;

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    if (key == CommunityAuthService.sessionKey && failures > 0) {
      failures--;
      throw PlatformException(code: 'io', message: 'keystore busy');
    }
    return super.write(key: key, value: value);
  }
}

void main() {
  setUp(installAuthProtocolAdapter);
  tearDown(clearAuthProtocolAdapter);
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, String> secure;
  late DateTime now;
  late _FakeAuth fake;
  late List<Uri> launched;
  late CommunityAuthService svc;
  final config = CommunityAuthConfig.validate(
    url: _supabase,
    key: 'sb_publishable_test',
  );

  CommunityAuthService build({CommunityAuthConfig? cfg, CommunityRefreshLock? lock}) =>
      CommunityAuthService(
        config: cfg ?? config,
        refreshLock: lock,
        client: fake.client,
        storage: const FlutterSecureStorage(),
        launcher: (u) async {
          // 브라우저를 열기 전에 대기 로그인이 이미 저장되어 있어야 한다.
          expect(
            secure.containsKey(CommunityAuthService.pendingLoginKey),
            isTrue,
          );
          launched.add(u);
          return true;
        },
        now: () => now,
      );

  void seedSession({
    String userId = 'user-a',
    String name = '기존계정',
    required DateTime expiresAt,
    String access = 'acc-old',
    String refresh = 'ref-old',
    String? kakaoId,
  }) {
    secure[CommunityAuthService.sessionKey] = jsonEncode({
      'kakao_id': ?kakaoId,
      'v': 1,
      'access_token': access,
      'refresh_token': refresh,
      'expires_at': expiresAt.millisecondsSinceEpoch ~/ 1000,
      'user_id': userId,
      'login_instance':'protocol-fixture-login',
      'display_name': name,
      'has_email': false,
      'connected_at': '2026-09-20T01:00:00Z',
      'state': 'active',
    });
  }

  Map<String, dynamic>? stored() {
    final raw = secure[CommunityAuthService.sessionKey];
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  setUp(() {
    secure = <String, String>{};
    FlutterSecureStorage.setMockInitialValues(secure);
    SharedPreferences.setMockInitialValues({});
    now = DateTime(2026, 9, 25, 10);
    fake = _FakeAuth(() => now);
    launched = [];
    svc = build();
  });

  group('sharing setup with accepted Kakao credentials', () {
    late FakeDirectKakaoBackend backend;
    late DirectKakaoOwner owner;
    bool screen() => true;
    var scope = true;
    Future<SharingOwnerLogin> prepare() => svc.prepareSharingOwnerLogin(
      memberId: testKakaoId,
      current: screen,
      scopeCurrent: () async => scope,
      localOwner: owner,
    );

    Future<void> authenticate() async {
      final candidate = await owner.verify(
        interaction: acceptTestOwner,
        current: screen,
      ) as LocalOwnerVerified;
      expect(await owner.accept(candidate, current: () async => scope), isTrue);
    }

    setUp(() {
      backend = FakeDirectKakaoBackend();
      owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');
      fake.kakaoId = testKakaoId;
      scope = true;
    });

    test(
      'restart exchanges the original issuing tokens without opening any login',
      () async {
        await authenticate();
        expect(fake.requests, isEmpty);
        final originalNonceHash = backend.attempts.single.$2;
        backend = FakeDirectKakaoBackend();
        owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');
        fake.oidcOverride = (request) {
          final body = jsonDecode(request.body) as Map;
          expect(body['provider'] == 'kakao', isTrue);
          final nonce = body['nonce'] as String;
          expect(
            sha256.convert(utf8.encode(nonce)).toString() == originalNonceHash,
            isTrue,
          );
          final issued = fixtureKakaoToken(originalNonceHash);
          expect(body['id_token'] == issued.idToken, isTrue);
          expect(body['access_token'] == issued.accessToken, isTrue);
          return fake._tokens();
        };
        expect(await prepare(), SharingOwnerLogin.candidate);
        expect(backend.attempts.length, 0);
        expect(launched.length, 0);
        expect(fake.count('/auth/v1/token', 'id_token'), 1);
        expect(fake.count('/auth/v1/user'), 1);
        final candidate = svc.sharingSetupCandidate(screen)!;
        expect(svc.state.value.generalCandidate, isNull);
        expect(stored(), isNull);
        expect(
          await svc.confirmSharingCandidate(
            candidate,
            owner: screen,
            current: screen,
          ),
          isTrue,
        );
        expect(stored()?['kakao_id'], testKakaoId);
      },
    );

    test(
      'an existing same-owner session refreshes before using Kakao credentials',
      () async {
        await authenticate();
        seedSession(
          kakaoId: testKakaoId,
          expiresAt: now.subtract(const Duration(minutes: 1)),
        );
        expect(await prepare(), SharingOwnerLogin.reused);
        expect(fake.count('/auth/v1/token', 'id_token'), 0);
        expect(fake.count('/auth/v1/token', 'refresh_token'), 1);
        expect(backend.attempts.length, 1);
        expect(launched.length, 0);
      },
    );

    test(
      'definitive refresh refusal uses the accepted Kakao credential next',
      () async {
        await authenticate();
        seedSession(
          kakaoId: testKakaoId,
          expiresAt: now.subtract(const Duration(minutes: 1)),
        );
        fake.refreshOverride = (_) =>
            http.Response('{"error_code":"refresh_token_not_found"}', 400);
        expect(await prepare(), SharingOwnerLogin.candidate);
        expect(fake.count('/auth/v1/token', 'refresh_token'), 1);
        expect(fake.count('/auth/v1/token', 'id_token'), 1);
        expect(backend.attempts.length, 1);
        expect(launched.length, 0);
      },
    );

    test('Kakao expiry and server outage have different outcomes', () async {
      await authenticate();
      fake.oidcOverride = (_) => http.Response('{}', 503);
      expect(await prepare(), SharingOwnerLogin.unavailable);
      expect(fake.count('/auth/v1/token', 'id_token'), 1);
      now = DateTime.utc(2100);
      expect(await prepare(), SharingOwnerLogin.reauthRequired);
      expect(fake.count('/auth/v1/token', 'id_token'), 1);
      expect(backend.attempts.length, 1);
      expect(stored(), isNull);
    });

    for (final error in ['unacceptable_aud', 'invalid_nonce']) {
      test(
        'the server rejecting $error cannot create a candidate or request another login',
        () async {
          await authenticate();
          seedSession(
            kakaoId: '929929',
            expiresAt: now.add(const Duration(hours: 1)),
          );
          final before = stored();
          fake.oidcOverride = (_) =>
              http.Response(jsonEncode({'error_code': error}), 400);
          expect(await prepare(), SharingOwnerLogin.rejected);
          expect(fake.count('/auth/v1/user'), 0);
          expect(fake.count('/auth/v1/logout'), 0);
          expect(stored(), before);
          expect(launched.length, 0);
        },
      );
    }

    test(
      'a different verified Kakao identity closes only its candidate session',
      () async {
        await authenticate();
        seedSession(
          kakaoId: '929929',
          expiresAt: now.add(const Duration(hours: 1)),
        );
        final before = stored();
        fake.kakaoId = '929929';
        expect(await prepare(), SharingOwnerLogin.rejected);
        expect(fake.count('/auth/v1/logout'), 1);
        expect(stored(), before);
        expect(svc.sharingSetupCandidate(screen), isNull);
      },
    );

    test('a scope change during user verification discards only the pending session', () async {
      await authenticate();
      fake.userEntered = Completer<void>();
      fake.userRelease = Completer<void>();
      final attempt = prepare();
      await fake.userEntered!.future;
      scope = false;
      fake.userRelease!.complete();
      expect(await attempt, SharingOwnerLogin.stale);
      expect(fake.count('/auth/v1/logout'), 1);
      expect(stored(), isNull);
    });
  });

  group('sharing setup OAuth ownership', () {
    test(
      'only the originating screen can use or cancel the sharing candidate',
      () async {
        bool origin() => true;
        bool otherScreen() => true;
        await svc.startSharingSetupLogin(current: origin);
        expect(
          await svc.handleCallbackLink('$_link?code=$_code'),
          CommunityLinkOutcome.confirmRequired,
        );
        final candidate = svc.sharingSetupCandidate(origin)!;
        expect(svc.sharingSetupCandidate(otherScreen), isNull);
        expect(svc.state.value.generalCandidate, isNull);
        expect(await svc.confirmCandidate(expected: candidate), isFalse);
        await svc.cancelCandidate(expected: candidate);
        await svc.cancelSharingSetupLogin(otherScreen);
        expect(svc.sharingSetupCandidate(origin), same(candidate));
        expect(
          await svc.confirmSharingCandidate(
            candidate,
            owner: otherScreen,
            current: () => true,
          ),
          isFalse,
        );
        expect(stored(), isNull);
        expect(fake.count('/auth/v1/logout'), 0);

        await svc.cancelSharingSetupLogin(origin);
        expect(fake.count('/auth/v1/logout'), 1);
        expect(svc.state.value.phase, CommunityAccountPhase.disconnected);
      },
    );

    test(
      'a recreated service removes a pending attempt with no sharing screen',
      () async {
        await svc.startSharingSetupLogin(current: () => true);
        expect(
          secure.containsKey(CommunityAuthService.pendingLoginKey),
          isTrue,
        );
        final restarted = build();
        await restarted.load();
        expect(
          secure.containsKey(CommunityAuthService.pendingLoginKey),
          isFalse,
        );
        expect(
          await restarted.handleCallbackLink('$_link?code=$_code'),
          CommunityLinkOutcome.ignoredNoPending,
        );
        expect(fake.count('/auth/v1/token'), 0);
        expect(restarted.state.value.candidate, isNull);
        expect(stored(), isNull);

        bool nextScreen() => true;
        await restarted.startSharingSetupLogin(current: nextScreen);
        expect(
          await restarted.handleCallbackLink('$_link?code=$_retryCode'),
          CommunityLinkOutcome.confirmRequired,
        );
        expect(restarted.sharingSetupCandidate(nextScreen), isNotNull);
        await restarted.cancelSharingSetupLogin(nextScreen);
      },
    );

    test(
      'a cold callback before loading also discards the ownerless request',
      () async {
        await svc.startSharingSetupLogin(current: () => true);
        final restarted = build();
        expect(
          await restarted.handleCallbackLink('$_link?code=$_code'),
          CommunityLinkOutcome.ignoredNoPending,
        );
        expect(
          secure.containsKey(CommunityAuthService.pendingLoginKey),
          isFalse,
        );
        expect(fake.count('/auth/v1/token'), 0);
        expect(restarted.state.value.candidate, isNull);
      },
    );

    test(
      'browser cancellation clears the sharing request and allows retry',
      () async {
        bool screen() => true;
        await svc.startSharingSetupLogin(current: screen);
        expect(
          await svc.handleCallbackLink('$_link?error=access_denied'),
          CommunityLinkOutcome.cancelled,
        );
        expect(secure.containsKey(CommunityAuthService.pendingLoginKey), isFalse);
        expect(svc.state.value.phase, CommunityAccountPhase.disconnected);
        expect(fake.count('/auth/v1/token'), 0);

        await svc.startSharingSetupLogin(current: screen);
        expect(
          await svc.handleCallbackLink('$_link?code=$_retryCode'),
          CommunityLinkOutcome.confirmRequired,
        );
        expect(svc.sharingSetupCandidate(screen), isNotNull);
        await svc.cancelSharingSetupLogin(screen);
      },
    );

    test(
      'closing after exchange starts retires its token and leaves the next request',
      () async {
        bool firstScreen() => true;
        bool nextScreen() => true;
        await svc.startSharingSetupLogin(current: firstScreen);
        final entered = fake.userEntered = Completer<void>();
        final release = fake.userRelease = Completer<void>();
        final callback = svc.handleCallbackLink('$_link?code=$_code');
        await entered.future;
        await svc.cancelSharingSetupLogin(firstScreen);
        expect(svc.state.value.phase, CommunityAccountPhase.disconnected);
        await svc.startSharingSetupLogin(current: nextScreen);
        await svc.cancelSharingSetupLogin(firstScreen);
        expect(svc.state.value.phase, CommunityAccountPhase.awaitingBrowser);
        expect(secure.containsKey(CommunityAuthService.pendingLoginKey), isTrue);

        fake.userEntered = null;
        fake.userRelease = null;
        try {
          expect(
            await svc.handleCallbackLink('$_link?code=$_retryCode'),
            CommunityLinkOutcome.confirmRequired,
          );
        } finally {
          release.complete();
        }
        expect(await callback, CommunityLinkOutcome.ignoredNoPending);
        expect(fake.count('/auth/v1/logout'), 1);
        expect(stored(), isNull);
        expect(svc.sharingSetupCandidate(nextScreen), isNotNull);
        await svc.cancelSharingSetupLogin(nextScreen);
      },
    );
  });

  group('로그인 시작', () {
    test('대기 로그인을 먼저 저장하고 authorize 주소를 외부 브라우저로 연다', () async {
      final r = await svc.startLogin();
      expect(r, CommunityStartOutcome.launched);
      expect(launched, hasLength(1));
      final url = launched.single;
      expect(url.toString(), startsWith('$_supabase/auth/v1/authorize?'));
      expect(
        url.toString(),
        contains(
          'redirect_to=com.fentanest.mysafetyreport%3A%2F%2Fauth%2Fcallback',
        ),
      );
      expect(url.queryParameters['provider'], 'kakao');
      expect(url.queryParameters['code_challenge_method'], 's256');
      expect(url.queryParameters['code_challenge'], hasLength(43));
      final pending =
          jsonDecode(secure[CommunityAuthService.pendingLoginKey]!) as Map;
      expect(pending['verifier'], hasLength(43));
      // verifier 는 URL 에 없다.
      expect(url.toString(), isNot(contains(pending['verifier'] as String)));
      expect(svc.state.value.phase, CommunityAccountPhase.awaitingBrowser);
      expect(fake.requests, isEmpty);
    });

    test('설정되지 않은 빌드는 브라우저를 열지 않는다', () async {
      svc = build(
        cfg: CommunityAuthConfig.validate(url: '', key: ''),
      );
      expect(await svc.startLogin(), CommunityStartOutcome.unconfigured);
      expect(launched, isEmpty);
      expect(svc.state.value.phase, CommunityAccountPhase.unconfigured);
    });

    test('브라우저를 못 열면 대기 로그인을 지운다', () async {
      svc = CommunityAuthService(
        config: config,
        client: fake.client,
        storage: const FlutterSecureStorage(),
        launcher: (_) async => false,
        now: () => now,
      );
      expect(await svc.startLogin(), CommunityStartOutcome.launchFailed);
      expect(secure.containsKey(CommunityAuthService.pendingLoginKey), isFalse);
    });
  });

  group('복귀 링크', () {
    test('대기 로그인이 없으면 무시하고 교환하지 않는다', () async {
      final r = await svc.handleCallbackLink('$_link?code=$_code');
      expect(r, CommunityLinkOutcome.ignoredNoPending);
      expect(fake.requests, isEmpty);
      expect(svc.state.value.notice, contains('다시 시작'));
    });

    test('우리 링크가 아니면 아무것도 하지 않는다', () async {
      await svc.startLogin();
      final r = await svc.handleCallbackLink(
        'appsafetyreport://auth/callback?code=$_code',
      );
      expect(r, CommunityLinkOutcome.notOurs);
      expect(fake.requests, isEmpty);
      expect(secure.containsKey(CommunityAuthService.pendingLoginKey), isTrue);
    });

    test('10분 지난 대기 로그인은 무시하고 지운다', () async {
      await svc.startLogin();
      now = now.add(const Duration(minutes: 11));
      final r = await svc.handleCallbackLink('$_link?code=$_code');
      expect(r, CommunityLinkOutcome.ignoredExpired);
      expect(fake.requests, isEmpty);
      expect(secure.containsKey(CommunityAuthService.pendingLoginKey), isFalse);
    });

    test('중복 링크(동시·연속·새 로그인 뒤 재전달)에도 교환은 한 번 (M02)', () async {
      await svc.startLogin();
      final results = await Future.wait([
        svc.handleCallbackLink('$_link?code=$_code'),
        svc.handleCallbackLink('$_link?code=$_code'),
      ]);
      expect(results, contains(CommunityLinkOutcome.confirmRequired));
      expect(results, contains(CommunityLinkOutcome.ignoredDuplicate));
      expect(fake.count('/auth/v1/token', 'pkce'), 1);

      // 같은 링크가 나중에 다시 와도(콜드 스타트 재전달) 교환하지 않는다.
      expect(
        await svc.handleCallbackLink('$_link?code=$_code'),
        CommunityLinkOutcome.ignoredDuplicate,
      );
      // 사용자가 새 로그인을 시작한 뒤 옛 링크가 와도 새 대기 로그인을 소비하지 않는다.
      await svc.cancelCandidate();
      await svc.startLogin();
      expect(
        await svc.handleCallbackLink('$_link?code=$_code'),
        CommunityLinkOutcome.ignoredDuplicate,
      );
      expect(secure.containsKey(CommunityAuthService.pendingLoginKey), isTrue);
      expect(fake.count('/auth/v1/token', 'pkce'), 1);
    });

    test('verifier 를 교환에 쓰고, 확인 전에는 저장하지 않는다', () async {
      await svc.startLogin();
      final verifier =
          (jsonDecode(secure[CommunityAuthService.pendingLoginKey]!)
                  as Map)['verifier']
              as String;
      final r = await svc.handleCallbackLink('$_link?code=$_code');
      expect(r, CommunityLinkOutcome.confirmRequired);
      final pkce = fake.requests.firstWhere(
        (q) => q.url.queryParameters['grant_type'] == 'pkce',
      );
      expect(jsonDecode(pkce.body), {
        'auth_code': _code,
        'code_verifier': verifier,
      });
      expect(fake.count('/auth/v1/user'), 1);
      final userReq = fake.requests.firstWhere(
        (q) => q.url.path == '/auth/v1/user',
      );
      expect(userReq.headers['Authorization'], 'Bearer acc-1');
      expect(secure.containsKey(CommunityAuthService.pendingLoginKey), isFalse);
      expect(stored(), isNull);
      final st = svc.state.value;
      expect(st.phase, CommunityAccountPhase.confirmRequired);
      expect(st.candidate!.displayName, '테스터');
      expect(st.candidate!.isDifferentAccount, isFalse);
    });

    test('확인하면 보안 저장소에만 저장, SharedPreferences 에 토큰 없음 (M08)', () async {
      await svc.startLogin();
      await svc.handleCallbackLink('$_link?code=$_code');
      expect(await svc.confirmCandidate(), isTrue);
      final s = stored()!;
      expect(s['access_token'], 'acc-1');
      expect(s['refresh_token'], 'ref-1');
      expect(s['display_name'], '테스터');
      expect(svc.state.value.phase, CommunityAccountPhase.connected);
      expect(svc.state.value.account!.displayName, '테스터');

      final prefs = await SharedPreferences.getInstance();
      for (final k in prefs.getKeys()) {
        final v = '${prefs.get(k)}';
        expect(v, isNot(contains('acc-1')), reason: k);
        expect(v, isNot(contains('ref-1')), reason: k);
      }
      // 확인은 한 번만.
      expect(await svc.confirmCandidate(), isFalse);
    });

    test('D2-05: 새 세션 저장이 실패하면 후보와 확인 화면을 유지하고 다시 누르면 연결된다', () async {
      final failing = _FailFirstSessionWrite();
      svc = CommunityAuthService(
        config: config,
        client: fake.client,
        storage: failing,
        launcher: (u) async {
          launched.add(u);
          return true;
        },
        now: () => now,
      );
      await svc.startLogin();
      await svc.handleCallbackLink('$_link?code=$_code');
      expect(await svc.confirmCandidate(), isFalse);
      expect(stored(), isNull);
      expect(svc.state.value.phase, CommunityAccountPhase.confirmRequired);
      expect(svc.state.value.candidate, isNotNull);
      expect(svc.state.value.notice, contains('저장하지 못했어요'));

      expect(
        await svc.confirmCandidate(),
        isTrue,
        reason: '후보가 남아 있어 다시 누르면 저장된다',
      );
      expect(stored()!['access_token'], 'acc-1');
      expect(svc.state.value.phase, CommunityAccountPhase.connected);
    });

    test('취소하면 새 세션을 logout?scope=local 로 닫고 저장하지 않는다', () async {
      await svc.startLogin();
      await svc.handleCallbackLink('$_link?code=$_code');
      await svc.cancelCandidate();
      final logout = fake.requests.singleWhere(
        (q) => q.url.path == '/auth/v1/logout',
      );
      expect(logout.url.queryParameters['scope'], 'local');
      expect(logout.headers['Authorization'], 'Bearer acc-1');
      expect(stored(), isNull);
      expect(svc.state.value.phase, CommunityAccountPhase.disconnected);
    });

    test('다른 계정이면 교체 경고, 확인하면 옛 세션만 local 로그아웃', () async {
      seedSession(
        userId: 'user-old',
        expiresAt: now.add(const Duration(hours: 1)),
      );
      await svc.load();
      expect(svc.state.value.phase, CommunityAccountPhase.connected);
      await svc.startLogin();
      await svc.handleCallbackLink('$_link?code=$_code');
      final st = svc.state.value;
      expect(st.candidate!.isDifferentAccount, isTrue);
      expect(st.account!.displayName, '기존계정');
      // 확인 전에는 옛 연결이 그대로다.
      expect(stored()!['user_id'], 'user-old');
      await svc.confirmCandidate();
      await pumpEventQueue();
      expect(stored()!['user_id'], 'user-a');
      final logout = fake.requests.singleWhere(
        (q) => q.url.path == '/auth/v1/logout',
      );
      expect(logout.url.queryParameters['scope'], 'local');
      expect(logout.headers['Authorization'], 'Bearer acc-old');
    });

    // D282-1: 카카오 연결 끊기로 서버 계정이 지워지면 같은 카카오로 다시 로그인할 때 사용자 id 가 새로 생긴다.
    // 같은 회원번호면 같은 사람이다 — 계정 교체 경고를 내지 않는다. 회원번호가 다르거나 한쪽이라도 모르면 경고한다.
    for (final (label, oldMember, newMember, warns) in [
      ('같은 회원번호·새 사용자 id', '920001', '920001', false),
      ('다른 회원번호', '920009', '920001', true),
      ('옛 세션 회원번호 모름', null, '920001', true),
      ('새 로그인 회원번호 모름', '920001', null, true),
    ]) {
      test('$label → 계정 교체 경고 ${warns ? '있음' : '없음'}', () async {
        seedSession(
          userId: 'user-deleted',
          kakaoId: oldMember,
          expiresAt: now.add(const Duration(hours: 1)),
        );
        fake.kakaoId = newMember;
        await svc.load();
        await svc.startLogin();
        expect(
          await svc.handleCallbackLink('$_link?code=$_code'),
          CommunityLinkOutcome.confirmRequired,
        );
        final candidate = svc.state.value.candidate!;
        expect(candidate.isDifferentAccount, warns);
        expect(candidate.kakaoId, newMember);
        // 확인 전에는 옛 연결이 그대로다(판정만 바뀌고 저장 절차는 같다).
        expect(stored()!['user_id'], 'user-deleted');
        expect(await svc.confirmCandidate(), isTrue);
        expect(stored()!['user_id'], 'user-a');
      });
    }

    test('access_denied → 취소, 교환 없음, 대기 로그인 삭제', () async {
      await svc.startLogin();
      final r = await svc.handleCallbackLink(
        '$_link?error=access_denied&error_description=cancel',
      );
      expect(r, CommunityLinkOutcome.cancelled);
      expect(fake.requests, isEmpty);
      expect(secure.containsKey(CommunityAuthService.pendingLoginKey), isFalse);
    });

    test('교환 거부(bad_code_verifier) → 실패, 세션 없음, 재교환 없음', () async {
      fake.pkceOverride = (_) => http.Response(
        jsonEncode({
          'code': 400,
          'error_code': 'bad_code_verifier',
          'msg': 'code challenge does not match previously saved code verifier',
        }),
        400,
      );
      await svc.startLogin();
      final r = await svc.handleCallbackLink('$_link?code=$_code');
      expect(r, CommunityLinkOutcome.failed);
      expect(stored(), isNull);
      expect(svc.state.value.notice, contains('다시 시작'));
      expect(
        await svc.handleCallbackLink('$_link?code=$_code'),
        CommunityLinkOutcome.ignoredDuplicate,
      );
      expect(fake.count('/auth/v1/token', 'pkce'), 1);
    });
  });

  group('세션 공급', () {
    for (final entry in ['load', 'token']) {
      test('이전 서버 세션은 $entry 에서 재로그인으로 전환한다', () async {
        final payload = base64Url
            .encode(
              utf8.encode(jsonEncode({'iss': 'https://old.example/auth/v1'})),
            )
            .replaceAll('=', '');
        seedSession(
          expiresAt: now.add(const Duration(hours: 1)),
          access: 'e30.$payload.signature',
        );
        if (entry == 'load') await svc.load();
        final result = await svc.getAccessTokenResult();
        expect(result.status, CommunityTokenStatus.reauthRequired);
        expect(result.accessToken, isNull);
        expect(svc.state.value.phase, CommunityAccountPhase.reauthRequired);
        expect(stored()!['access_token'], '');
        expect(stored()!['refresh_token'], '');
        expect(stored()!['user_id'], 'user-a');
        expect(fake.requests, isEmpty);
      });
    }

    for (final issuer in [
      '$_supabase/auth/v1',
      '$_supabase/auth/v1/',
      null,
      '',
    ]) {
      test('같은 발급처 또는 발급처 없음은 유지: $issuer', () async {
        final payload = base64Url
            .encode(
              utf8.encode(jsonEncode(issuer == null ? {} : {'iss': issuer})),
            )
            .replaceAll('=', '');
        final token = 'e30.$payload.signature';
        seedSession(
          expiresAt: now.add(const Duration(hours: 1)),
          access: token,
        );
        await svc.load();
        expect(await svc.getAccessToken(), token);
        expect(svc.state.value.phase, CommunityAccountPhase.connected);
        expect(stored()!['refresh_token'], 'ref-old');
        expect(fake.requests, isEmpty);
      });
    }

    test('만료가 멀면 갱신하지 않는다', () async {
      seedSession(expiresAt: now.add(const Duration(minutes: 30)));
      expect(await svc.getAccessToken(), 'acc-old');
      expect(fake.requests, isEmpty);
    });

    test('동시 두 호출 → 갱신 한 번, 회전된 access+refresh 함께 저장', () async {
      seedSession(expiresAt: now.add(const Duration(seconds: 30)));
      fake.refreshGate = Completer<void>();
      final a = svc.getAccessToken();
      final b = svc.getAccessToken();
      await pumpEventQueue();
      fake.refreshGate!.complete();
      expect(await a, 'acc-1');
      expect(await b, 'acc-1');
      expect(fake.count('/auth/v1/token', 'refresh_token'), 1);
      final req = fake.requests.single;
      expect(jsonDecode(req.body), {'refresh_token': 'ref-old'});
      expect(stored()!['access_token'], 'acc-1');
      expect(stored()!['refresh_token'], 'ref-1');
    });

    for (final code in [
      'refresh_token_not_found',
      'refresh_token_already_used',
      'session_not_found',
      'session_expired',
    ]) {
      test('$code → 다시 로그인 필요, 토큰 삭제', () async {
        seedSession(expiresAt: now.subtract(const Duration(minutes: 1)));
        fake.refreshOverride = (_) => http.Response(
          jsonEncode({'code': 400, 'error_code': code, 'msg': 'x'}),
          400,
        );
        final r = await svc.getAccessTokenResult();
        expect(r.status, CommunityTokenStatus.reauthRequired);
        expect(r.accessToken, isNull);
        expect(stored()!['state'], 'reauth_required');
        expect(stored()!['refresh_token'], '');
        expect(stored()!['display_name'], '기존계정');
        expect(svc.state.value.phase, CommunityAccountPhase.reauthRequired);
      });
    }

    test('네트워크 오류: 아직 유효하면 기존 토큰, 만료면 일시 오류 — 세션 유지', () async {
      fake.throwOnRefresh = true;
      seedSession(expiresAt: now.add(const Duration(seconds: 30)));
      expect(await svc.getAccessToken(), 'acc-old');
      seedSession(expiresAt: now.subtract(const Duration(seconds: 1)));
      final r = await svc.getAccessTokenResult();
      expect(r.status, CommunityTokenStatus.temporarilyUnavailable);
      expect(stored()!['refresh_token'], 'ref-old');
      expect(stored()!['state'], 'active');
    });

    test('5xx 는 다시 로그인 필요로 바꾸지 않는다', () async {
      seedSession(expiresAt: now.subtract(const Duration(seconds: 1)));
      fake.refreshOverride = (_) => http.Response('{"code":500}', 503);
      final r = await svc.getAccessTokenResult();
      expect(r.status, CommunityTokenStatus.temporarilyUnavailable);
      expect(stored()!['state'], 'active');
    });

    test('401 로 거절된 토큰은 만료 전이어도 실제로 갱신한다(같은 토큰을 다시 주지 않음)', () async {
      seedSession(expiresAt: now.add(const Duration(minutes: 30)));
      final r = await svc.getAccessTokenResult(rejected: 'acc-old');
      expect((r.status, r.accessToken), (CommunityTokenStatus.ok, 'acc-1'));
      expect(fake.count('/auth/v1/token', 'refresh_token'), 1);
      expect(stored()!['refresh_token'], 'ref-1');
    });

    test('다른 isolate 가 이미 바꾼 토큰이면 갱신 없이 그 토큰', () async {
      seedSession(expiresAt: now.add(const Duration(minutes: 30)), access: 'acc-new');
      final r = await svc.getAccessTokenResult(rejected: 'acc-old');
      expect((r.status, r.accessToken), (CommunityTokenStatus.ok, 'acc-new'));
      expect(fake.requests, isEmpty);
    });

    test('강제 갱신의 네트워크 실패는 거절된 토큰을 돌려주지 않고 일시 오류', () async {
      seedSession(expiresAt: now.add(const Duration(minutes: 30)));
      fake.throwOnRefresh = true;
      final r = await svc.getAccessTokenResult(rejected: 'acc-old');
      expect((r.status, r.accessToken), (CommunityTokenStatus.temporarilyUnavailable, null));
      expect(stored()!['state'], 'active');
      expect(stored()!['refresh_token'], 'ref-old');
    });

    test('두 isolate(서비스 둘)가 같은 저장소로 갱신해도 refresh 는 한 번 — 잠금 뒤 다시 읽는다', () async {
      seedSession(expiresAt: now.add(const Duration(seconds: 30)));
      // community.db lease 대신 같은 뜻의 직렬 잠금(프로세스 안 두 서비스 = 두 isolate 흉내)
      Future<void> tail = Future.value();
      Future<CommunityTokenResult> lock(Future<CommunityTokenResult> Function() body) {
        final result = tail.then((_) => body());
        tail = result.then((_) {}, onError: (_) {});
        return result;
      }

      final app = build(lock: lock);
      final background = build(lock: lock);
      fake.refreshGate = Completer<void>();
      final a = app.getAccessTokenResult();
      final b = background.getAccessTokenResult();
      await pumpEventQueue();
      fake.refreshGate!.complete();
      expect((await a).accessToken, 'acc-1');
      expect((await b).accessToken, 'acc-1');
      expect(fake.count('/auth/v1/token', 'refresh_token'), 1, reason: '회전된 refresh token 을 다른 쪽이 옛 값으로 덮지 않는다');
      expect(stored()!['refresh_token'], 'ref-1');
      expect(stored()!['state'], 'active');
    });

    test('연결 안 됨이면 토큰 없음', () async {
      final r = await svc.getAccessTokenResult();
      expect(r.status, CommunityTokenStatus.notConnected);
      expect(fake.requests, isEmpty);
    });
  });

  // 2026-09-27: 신고 자료의 주인 = 카카오 회원번호(서버가 관리하는 identities 에서만 읽는다, PC kakao_member_id 와 같음).
  group('카카오 회원번호', () {
    test('identities 의 카카오 번호만 읽는다(user_metadata·잘못된 값 무시)', () {
      Map<String, dynamic> kakao(Map<String, Object?> data, {Object? id}) =>
          {'provider': 'kakao', 'id': id, 'identity_data': data};
      expect(kakaoMemberId({'identities': [kakao({'provider_id': '920003', 'sub': '920003'})]}), '920003');
      expect(kakaoMemberId({'identities': [kakao({'sub': '920004'})]}), '920004');
      expect(kakaoMemberId({'identities': [kakao({}, id: '920005')]}), '920005');
      expect(
        kakaoMemberId({
          'identities': [
            {'provider': 'google', 'identity_data': {'provider_id': '1'}},
            kakao({'provider_id': '7'}),
          ],
        }),
        '7',
      );
      expect(kakaoMemberId({'user_metadata': {'provider_id': '920003', 'sub': '920003'}}), isNull);
      expect(kakaoMemberId({'identities': [kakao({'provider_id': 'abc'})]}), isNull);
      expect(kakaoMemberId({'identities': [kakao({'provider_id': true})]}), isNull);
      expect(kakaoMemberId({'identities': 'x'}), isNull);
      expect(kakaoMemberId(<String, dynamic>{}), isNull);
    });

    test('로그인하면 세션에 카카오 번호가 저장되고 네트워크 없이 읽힌다', () async {
      fake.metadataProviderId = '999999';
      await svc.startLogin();
      await svc.handleCallbackLink('$_link?code=$_code');
      await svc.confirmCandidate();
      expect(stored()?['kakao_id'], '920001', reason: 'user_metadata 의 번호가 아니라 identities 의 번호');
      final before = fake.requests.length;
      expect(await svc.sessionKakaoId(), '920001');
      expect(await svc.currentKakaoId(), '920001');
      expect(fake.requests.length, before);
    });

    test('이 기능 전에 연결한 세션은 한 번 받아 채운다; 실패는 코드로 알린다(fail-closed)', () async {
      seedSession(expiresAt: now.add(const Duration(hours: 1)));
      expect(await svc.sessionKakaoId(), isNull);
      expect(await svc.currentKakaoId(), '920001');
      expect(stored()?['kakao_id'], '920001');
      expect(fake.count('/auth/v1/user'), 1);
      expect(await svc.currentKakaoId(), '920001');
      expect(fake.count('/auth/v1/user'), 1);

      secure.remove(CommunityAuthService.sessionKey);
      seedSession(expiresAt: now.add(const Duration(hours: 1)));
      fake.kakaoId = null;
      await expectLater(svc.currentKakaoId(),
          throwsA(isA<CommunityKakaoIdUnavailable>().having((e) => e.code, 'code', 'kakao_id_missing')));
      fake.kakaoId = '920001';
      fake.userId = 'user-b';
      await expectLater(svc.currentKakaoId(),
          throwsA(isA<CommunityKakaoIdUnavailable>().having((e) => e.code, 'code', 'user_mismatch')));
      expect(stored()?['kakao_id'], isNull);
    });

    test('재로그인 필요로 바뀌어도 번호는 남는다(로그아웃 판단용), 연결 안 됨이면 null', () async {
      seedSession(expiresAt: now.add(const Duration(hours: 1)));
      await svc.currentKakaoId();
      final raw = stored()!..['state'] = 'reauth_required';
      secure[CommunityAuthService.sessionKey] = jsonEncode(raw);
      expect(await svc.sessionKakaoId(), '920001');
      expect(await svc.currentKakaoId(), isNull);
      secure.remove(CommunityAuthService.sessionKey);
      expect(await svc.sessionKakaoId(), isNull);
      expect(await svc.currentKakaoId(), isNull);
    });
  });

  group('연결 해제 / 모드 분리', () {
    test('disconnect 는 logout?scope=local 후 로컬 세션 삭제', () async {
      seedSession(expiresAt: now.add(const Duration(hours: 1)));
      final r = await svc.disconnect();
      expect(r.hadSession, isTrue);
      expect(r.serverLogoutConfirmed, isTrue);
      final logout = fake.requests.single;
      expect(logout.url.path, '/auth/v1/logout');
      expect(logout.method, 'POST');
      expect(logout.url.queryParameters['scope'], 'local');
      expect(logout.headers['Authorization'], 'Bearer acc-old');
      expect(stored(), isNull);
      expect(svc.state.value.phase, CommunityAccountPhase.disconnected);
    });

    test('서버 로그아웃 실패여도 로컬은 지우고 미확인으로 알린다', () async {
      seedSession(expiresAt: now.add(const Duration(hours: 1)));
      final offline = CommunityAuthService(
        config: config,
        client: MockClient((_) async => throw http.ClientException('off')),
        storage: const FlutterSecureStorage(),
        now: () => now,
      );
      final r = await offline.disconnect();
      expect(r.serverLogoutConfirmed, isFalse);
      expect(stored(), isNull);
    });

    test(
      'ReportProvider.resetConfig 가 Standalone 커뮤니티 세션·대기 로그인을 지운다 (M05)',
      () async {
        const perm = MethodChannel('com.fentanest.mysafetyreport/permissions');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(perm, (_) async => true);
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(perm, null),
        );
        BackgroundLoginCheck.schedulingEnabled = false;
        addTearDown(() => BackgroundLoginCheck.schedulingEnabled = true);
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
        });
        seedSession(expiresAt: now.add(const Duration(hours: 1)));
        secure[CommunityAuthService.pendingLoginKey] = '{"v":1}';
        secure[AppPrefsKeys.standalonePassword] = 'pw';
        CommunityAuthService.instance = svc;

        await ReportProvider().resetConfig();
        await pumpEventQueue();

        expect(secure.containsKey(CommunityAuthService.sessionKey), isFalse);
        expect(
          secure.containsKey(CommunityAuthService.pendingLoginKey),
          isFalse,
        );
        // 기존 동작 유지: 안전신문고 비밀번호도 지운다(StandaloneAuthService.clearToken).
        expect(secure.containsKey(AppPrefsKeys.standalonePassword), isFalse);
        // 세션은 다른 곳으로 옮겨지지 않는다.
        final prefs = await SharedPreferences.getInstance();
        for (final k in prefs.getKeys()) {
          expect('${prefs.get(k)}', isNot(contains('acc-old')));
        }
        expect(svc.state.value.phase, CommunityAccountPhase.disconnected);
      },
    );
  });
}
