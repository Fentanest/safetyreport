import '../support/selfhost_client_fixture.dart';
// Client 서버 게이트·초기화 링크 — 가짜 HTTP, 네트워크 없음.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/services/community_server_link_service.dart';
import 'package:safetyreport/services/server_contract.dart';

void main() {
  setUp(resetSelfhostFixture);
  for (final resume in [false, true]) {
    test(
      'server login 409 survives ${resume ? 'resume' : 'start'} service call',
      () async {
        const message =
            'PC 서버의 커뮤니티 계정 로그인이 필요합니다. PC 설정의 커뮤니티 계정에서 카카오로 다시 로그인해 주세요.';
        final mock = selfhostMockClient((req) async {
          expect(
            req.headers[ServerContract.communityUserTokenHeader],
            'fixture-phone-token',
          );
          return http.Response(
            jsonEncode({
              'code': 'server_login_required',
              'detail': message,
              'message': message,
            }),
            409,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        });
        final call = resume
            ? CommunityServerLinkService.resumeCommunityRebuild
            : CommunityServerLinkService.startCommunityRebuild;
        final result = await call(
          baseUrl: 'https://srv.test',
          apiKey: 'k',
          userToken: 'fixture-phone-token',
          client: mock,
        );
        expect(result.isOk, isFalse);
        expect(result.httpStatus, 409);
        expect(result.code, 'server_login_required');
        expect(result.message, '연결 화면에서 계정 연결을 마쳐 주세요.');
      },
    );
  }
  test('server contract paths exist', () {
    expect(ServerContract.communityGatePath, '/api/v1/community/gate');
    expect(ServerContract.communityRebuildPath, '/api/v1/community/rebuild');
    expect(
      ServerContract.communityRebuildStartPath,
      '/api/v1/community/rebuild/start',
    );
    expect(
      ServerContract.communityRebuildResumePath,
      '/api/v1/community/rebuild/resume',
    );
    expect(ServerContract.communityUserTokenHeader, 'X-Community-User-Token');
  });

  test(
    '403 COMMUNITY_ONBOARDING_REQUIRED is a branch signal, not a crash',
    () async {
      final mock = selfhostMockClient(
        (_) async => http.Response(
          jsonEncode({
            'code': 'COMMUNITY_ONBOARDING_REQUIRED',
            'message': 'onboard first',
          }),
          403,
        ),
      );
      final res = await CommunityServerLinkService.fetchCommunityGate(
        baseUrl: 'https://srv.test',
        apiKey: 'k',
        client: mock,
      );
      expect(res.isOk, isFalse);
      expect(res.needsOnboarding, isTrue);
      expect(res.needsRebuild, isFalse);
    },
  );

  test(
    'old server rebuild permission denial uses plain connection guidance',
    () async {
      final mock = selfhostMockClient(
        (_) async => http.Response(
          jsonEncode({
            'code': 'permission_required',
            'detail': '관리 권한이 없는 키입니다.',
          }),
          403,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      final res = await CommunityServerLinkService.fetchCommunityRebuild(
        baseUrl: 'https://srv.test',
        apiKey: 'k',
        client: mock,
      );
      expect(res.needsPermission, isTrue);
      expect(res.isOk, isFalse);
      expect(res.message, contains('계정 연결 권한이 없어요. 연결 설정을 확인해 주세요.'));
      expect(res.message, isNot(contains('HTTP 403')));
    },
  );

  test('409 COMMUNITY_REBUILD_REQUIRED surfaces for rebuild start', () async {
    final mock = selfhostMockClient(
      (_) async => http.Response(
        jsonEncode({
          'code': 'COMMUNITY_REBUILD_REQUIRED',
          'message': 'rebuild first',
        }),
        409,
      ),
    );
    final res = await CommunityServerLinkService.startCommunityRebuild(
      baseUrl: 'https://srv.test',
      apiKey: 'k',
      userToken: 'tok',
      client: mock,
    );
    expect(res.isOk, isFalse);
    expect(res.needsRebuild, isTrue);
  });

  test('start posts user token header; gate fingerprints comparable', () async {
    late http.Request seen;
    final mock = selfhostMockClient((req) async {
      seen = req;
      return http.Response(
        jsonEncode({
          'data': {
            'account_fingerprint': 'srv-fp',
            'initialized': false,
            'state': 'required',
          },
        }),
        200,
      );
    });
    final res = await CommunityServerLinkService.startCommunityRebuild(
      baseUrl: 'https://srv.test',
      apiKey: 'k',
      userToken: 'phone-token',
      client: mock,
    );
    expect(res.isOk, isTrue);
    expect(seen.headers['X-Community-User-Token'], 'phone-token');
    expect(res.data?['account_fingerprint'], 'srv-fp');
  });
}
