import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_link_channel.dart';
import 'package:safetyreport/services/community_auth_pkce.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/staging/staging_auth_service.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import '../support/auth_protocol_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final config = CommunityAuthConfig.validate(
    url: 'https://v3-staging.worklazy.net',
    key: 'sb_publishable_test',
  );
  late Map<String, String> secure;
  late List<http.Request> requests;
  late List<Uri> launched;
  var user = 'fixture-O';
  String? foreignToken;
  setUp(() {
    if (isStagingBuild) installAuthProtocolAdapter();
    SharedPreferences.setMockInitialValues({});
    secure = {};
    FlutterSecureStorage.setMockInitialValues(secure);
    requests = [];
    launched = [];
    user = 'fixture-O';
    foreignToken = null;
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CommunityAuthLinkChannel.channel, null);
    if (isStagingBuild) clearAuthProtocolAdapter();
  });
  StagingAuthService build({bool launch = true}) => StagingAuthService(
    config: config,
    launcher: (uri) async {
      expect(secure[CommunityAuthService.pendingLoginKey], isNotNull);
      launched.add(uri);
      return launch;
    },
    client: MockClient((r) async {
      requests.add(r);
      expect(r.url.origin, config.supabaseUrl);
      if (r.url.path.endsWith('/token')) {
        expect(r.url.queryParameters['grant_type'], 'pkce');
        expect(jsonDecode(r.body)['code_verifier'], isNotEmpty);
        return http.Response(
          jsonEncode({
            'access_token': foreignToken ?? 'synthetic-access',
            'refresh_token': 'synthetic-refresh',
            'expires_in': 3600,
          }),
          200,
        );
      }
      if (r.url.path.endsWith('/user')) {
        return http.Response(
          jsonEncode({
            'id': user,
            'user_metadata': {'nickname': '합성 시험자'},
            'identities': [
              {
                'provider': 'kakao',
                'identity_data': {
                  'provider_id': user == 'fixture-O' ? '1234567' : '7654321',
                },
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('', 204);
    }),
  );
  Future<CommunityLinkOutcome> offer(
    StagingAuthService auth,
    String code,
  ) async {
    expect(await auth.startLogin(), CommunityStartOutcome.launched);
    return auth.handleCallbackLink(
      '${CommunityAuthConfig.redirectUri}?code=$code',
    );
  }

  if (!isStagingBuild) {
    test('production cannot instantiate the staging login provider', () {
      expect(() => build(), throwsStateError);
      expect(appSecureStorageOptions.storageNamespace, isNull);
    });
    return;
  }
  test('staging origin guard rejects production configuration', () {
    expect(
      () => StagingAuthService(
        config: CommunityAuthConfig.validate(
          url: 'https://production.invalid',
          key: 'sb_publishable_test',
        ),
      ),
      throwsStateError,
    );
    expect(appSecureStorageOptions.storageNamespace, 'staging');
  });
  test(
    'PKCE persists verifier before browser and propagates account switching',
    () async {
      final auth = build();
      await auth.startLogin();
      final pending =
          jsonDecode(secure[CommunityAuthService.pendingLoginKey]!) as Map;
      final uri = launched.single;
      expect(uri.origin, config.supabaseUrl);
      expect(uri.path, '/auth/v1/authorize');
      expect(uri.queryParameters['provider'], 'kakao');
      expect(
        uri.queryParameters['redirect_to'],
        CommunityAuthConfig.redirectUri,
      );
      expect(uri.queryParameters['code_challenge_method'], 's256');
      expect(
        uri.queryParameters['code_challenge'],
        CommunityPkce.challengeFor(pending['verifier'] as String),
      );
      expect(uri.queryParameters.containsKey('prompt'), isFalse);
      await auth.startLogin(switchAccount: true);
      expect(launched.last.queryParameters['prompt'], 'login');
      expect(requests, isEmpty);
    },
  );
  test(
    'cold native callback uses restored pending login; duplicate exchanges once',
    () async {
      await build().startLogin();
      final restored = build();
      await restored.load();
      String? pending =
          '${CommunityAuthConfig.redirectUri}?code=synthetic-cold';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(CommunityAuthLinkChannel.channel, (
            call,
          ) async {
            if (call.method != 'takePendingLink') return null;
            final link = pending;
            pending = null;
            return link;
          });
      CommunityAuthLinkChannel.start(restored.handleCallbackLink);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(restored.state.value.phase, CommunityAccountPhase.confirmRequired);
      expect(await restored.sessionUserId(), isNull);
      expect(
        await restored.handleCallbackLink(
          '${CommunityAuthConfig.redirectUri}?code=synthetic-cold',
        ),
        CommunityLinkOutcome.ignoredDuplicate,
      );
      expect(
        requests.where((r) => r.url.path.endsWith('/token')),
        hasLength(1),
      );
      expect(await restored.confirmCandidate(), isTrue);
      expect(await restored.sessionUserId(), 'fixture-O');
    },
  );
  test(
    'switch O to T offers a candidate; cancellation keeps O until explicit confirmation',
    () async {
      final auth = build();
      expect(
        await offer(auth, 'synthetic-first'),
        CommunityLinkOutcome.confirmRequired,
      );
      expect(await auth.confirmCandidate(), isTrue);
      user = 'fixture-T';
      await auth.startLogin(switchAccount: true);
      await auth.handleCallbackLink(
        '${CommunityAuthConfig.redirectUri}?code=synthetic-switch',
      );
      expect(auth.state.value.candidate!.isDifferentAccount, isTrue);
      expect(await auth.sessionUserId(), 'fixture-O');
      await auth.cancelCandidate();
      expect(await auth.sessionUserId(), 'fixture-O');
      expect(
        await offer(auth, 'synthetic-second'),
        CommunityLinkOutcome.confirmRequired,
      );
      expect(await auth.confirmCandidate(), isTrue);
      expect(await auth.sessionUserId(), 'fixture-T');
    },
  );
  testWidgets(
    'warm callback shows the shared candidate dialog without password fields',
    (tester) async {
      final auth = build();
      await auth.load();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: communityAuthNavigatorKey,
          builder: (_, child) =>
              CommunityAuthPrompt(service: auth, child: child!),
          home: const Scaffold(body: Text('시험 환경')),
        ),
      );
      await auth.startLogin();
      CommunityAuthLinkChannel.start(auth.handleCallbackLink);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            CommunityAuthLinkChannel.channel,
            (call) async => call.method == 'takePendingLink'
                ? '${CommunityAuthConfig.redirectUri}?code=synthetic-warm'
                : null,
          );
      await tester.runAsync(CommunityAuthLinkChannel.drain);
      await tester.pumpAndSettle();
      expect(find.byType(CommunityConfirmDialog), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(await auth.sessionUserId(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
  test('foreign issuer is rejected before user verification', () async {
    foreignToken =
        '${base64Url.encode(utf8.encode('{"alg":"synthetic"}'))}.${base64Url.encode(utf8.encode('{"iss":"https://production.invalid/auth/v1"}'))}.synthetic';
    final auth = build();
    expect(
      await offer(auth, 'synthetic-foreign'),
      isNot(CommunityLinkOutcome.confirmRequired),
    );
    expect(requests.where((r) => r.url.path.endsWith('/user')), isEmpty);
    expect(await auth.sessionUserId(), isNull);
  });
  test(
    'browser failure and provider cancellation clear pending without exchanging',
    () async {
      final failed = build(launch: false);
      expect(await failed.startLogin(), CommunityStartOutcome.launchFailed);
      expect(secure[CommunityAuthService.pendingLoginKey], isNull);
      final auth = build();
      await auth.startLogin();
      await auth.handleCallbackLink(
        '${CommunityAuthConfig.redirectUri}?error=access_denied',
      );
      expect(secure[CommunityAuthService.pendingLoginKey], isNull);
      expect(requests, isEmpty);
    },
  );
  test('official credentials remain unavailable in staging', () async {
    await expectLater(
      StandaloneAuthService.login('synthetic-user', 'synthetic-pass'),
      throwsA(isA<StagingSourceUnavailable>()),
    );
  });
}
