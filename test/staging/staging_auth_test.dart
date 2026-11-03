import '../support/auth_protocol_adapter.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/staging/staging_auth_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final config = CommunityAuthConfig.validate(
    url: 'https://v3-staging.worklazy.net',
    key: 'sb_publishable_test',
  );
  setUp(() {
    // Direct protocol fixture; product entry installation is tested separately.
    if (isStagingBuild) installAuthProtocolAdapter();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });
  tearDown(() { if (isStagingBuild) clearAuthProtocolAdapter(); });
  if (!isStagingBuild) {
    test('production cannot instantiate the staging login provider', () {
      expect(() => StagingAuthService(config: config), throwsStateError);
      expect(appSecureStorageOptions.storageNamespace, isNull);
    });
  } else {
    test(
      'staging password exchange still requires verified user and explicit candidate confirmation',
      () async {
        var userRequests = 0;
        final auth = StagingAuthService(
          config: config,
          client: MockClient((r) async {
            if (r.url.path.endsWith('/token')) {
              expect(r.url.queryParameters['grant_type'], 'password');
              expect(jsonDecode(r.body)['password'], 'synthetic-input');
              return http.Response(
                jsonEncode({
                  'access_token': 'synthetic-access',
                  'refresh_token': 'synthetic-refresh',
                  'expires_in': 3600,
                }),
                200,
              );
            }
            if (r.url.path.endsWith('/user')) {
              userRequests++;
              return http.Response(
                jsonEncode({
                  'id': 'fixture-owner',
                  'user_metadata': {'nickname': '합성 시험자'},
                  'identities': [
                    {
                      'provider': 'kakao',
                      'identity_data': {'provider_id': '1234567'},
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
        expect(appSecureStorageOptions.storageNamespace, 'staging');
        expect(
          await auth.signInWithPassword(
            'fixture@example.invalid',
            'synthetic-input',
          ),
          true,
          reason:
              'userRequests=$userRequests notice=${auth.state.value.notice}',
        );
        expect(userRequests, 1);
        expect(auth.state.value.phase, CommunityAccountPhase.confirmRequired);
        expect(await auth.sessionUserId(), isNull);
        expect(await auth.confirmCandidate(), true);
        expect(await auth.sessionUserId(), 'fixture-owner');
      },
    );
    test(
      'a foreign issuer is never forwarded to staging user verification',
      () async {
        var userRequests = 0;
        final token =
            '${base64Url.encode(utf8.encode('{"alg":"synthetic"}'))}.${base64Url.encode(utf8.encode('{"iss":"https://production.invalid/auth/v1"}'))}.synthetic';
        final auth = StagingAuthService(
          config: config,
          client: MockClient((r) async {
            if (r.url.path.endsWith('/user')) userRequests++;
            return http.Response(
              jsonEncode({
                'access_token': token,
                'refresh_token': 'synthetic',
                'expires_in': 3600,
              }),
              200,
            );
          }),
        );
        expect(
          await auth.signInWithPassword('fixture@example.invalid', 'synthetic'),
          false,
        );
        expect(userRequests, 0);
        expect(await auth.sessionUserId(), isNull);
      },
    );
    test('official credentials cannot be used in the staging flavor', () async {
      await expectLater(
        StandaloneAuthService.login('synthetic-user', 'synthetic-pass'),
        throwsA(isA<StagingSourceUnavailable>()),
      );
    });
  }
}
