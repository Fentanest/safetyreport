import '../support/auth_protocol_adapter.dart';
// 모바일(Standalone) 커뮤니티 계정 경로 — 실제 로컬 통합 스택(합성 Supabase ci0926-int) 수직 테스트. 기본은 건너뛴다.
// 스택은 지도 레포 scripts/integration/compose_supabase.mjs compose --out <임시 폴더> 로 만들고 모든 supabase 명령에 --workdir 를 준다.
//
// 실행(map integration worktree 에서 스택·가짜 카카오·함수 서빙이 떠 있어야 한다):
//   COMMUNITY_STACK=1 COMMUNITY_PUBLISHABLE_KEY=<npx supabase status 의 PUBLISHABLE_KEY> \
//     flutter test --no-pub test/community/live_stack_test.dart
// 실제: GoTrue·PostgREST·Postgres·edge-runtime. 가짜: 카카오(로컬 mock). 호스팅 카카오·실기기 아님.
// 시험 바인딩은 초기화한다(4bc266f3 이후 setUp 의 인증 프로토콜 어댑터가 MethodChannel 목을 건다).
// 바인딩이 거는 HTTP 차단(HttpOverrides)만 걷어 이 로컬 스택에 실제 요청을 보낸다.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const api = String.fromEnvironment('COMMUNITY_API_URL', defaultValue: 'http://127.0.0.1:56321');
final env = Platform.environment;
final enabled = env['COMMUNITY_STACK'] == '1' && (env['COMMUNITY_PUBLISHABLE_KEY'] ?? '').isNotEmpty;
final mockKakaoHost = env['COMMUNITY_MOCK_KAKAO_HOST'] ?? '172.17.0.1';

String _b64(List<int> b) => base64Url.encode(b).replaceAll('=', '');

Future<Map<String, Object?>> kakaoSession(String key, String choice) async {
  final rng = Random.secure();
  final verifier = _b64(List<int>.generate(32, (_) => rng.nextInt(256)));
  final challenge = _b64(sha256.convert(utf8.encode(verifier)).bytes);
  final client = http.Client();
  Future<Uri> hop(Uri u) async {
    final req = http.Request('GET', u)..followRedirects = false;
    final res = await client.send(req);
    await res.stream.drain<void>();
    return Uri.parse(res.headers['location']!);
  }

  final kakao = await hop(Uri.parse('$api/auth/v1/authorize').replace(queryParameters: {
    'provider': 'kakao', 'redirect_to': 'http://127.0.0.1:56480/callback.html',
    'code_challenge': challenge, 'code_challenge_method': 's256',
  }));
  final decide = Uri(scheme: 'http', host: mockKakaoHost, port: kakao.port, path: '/oauth/decide',
      queryParameters: {'state': kakao.queryParameters['state']!, 'choice': choice});
  final callback = await hop(decide);
  final landed = await hop(callback);
  final res = await client.post(Uri.parse('$api/auth/v1/token?grant_type=pkce'),
      headers: {'apikey': key, 'content-type': 'application/json'},
      body: jsonEncode({'auth_code': landed.queryParameters['code'], 'code_verifier': verifier}));
  expect(res.statusCode, 200, reason: res.body);
  return jsonDecode(res.body) as Map<String, Object?>;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null; // 로컬 합성 스택(127.0.0.1·docker bridge)에만 실제 요청
  setUp(installAuthProtocolAdapter);
  tearDown(clearAuthProtocolAdapter);
  sqfliteFfiInit();
  // 앱 prefs(삭제 뒤 차단 표시 등)는 메모리 목 — 플러그인 없이 prefs 가 실패하면 업로더는 fail-closed 로 보류한다.
  SharedPreferences.setMockInitialValues({});

  // 'standalone capture → upload ACK → public → manifest → remote revoke blocks'는 v3 전환 뒤 옛 원장
  // (private.community_ingest_events)을 단언하던 낡은 시험이라 2026-11-15 폐지했다. 원문:
  // test/community/.reference/live_stack_test.dart.reference, 대응: docs/testing/retired-v3-campaign-test-map.md.

  // 2026-09-27: 동의문은 중앙 `policy` 로 받는다 — 실제 중앙이 본문과 해시를 맞게 내려주고, 그 해시로 동의하면 통과한다.
  test('consent text from the real center, consent with its hash, then the gate passes', () async {
    final key = env['COMMUNITY_PUBLISHABLE_KEY']!;
    final session = await kakaoSession(key, 'B');
    final token = session['access_token'] as String;
    final account = CommunityAccountClient(supabaseUrl: api, publishableKey: key);
    final policy = await account.policy(accessToken: token);
    expect(sha256.convert(utf8.encode(policy.consentText)).toString(), policy.consentTextSha256);
    var status = await account.status(accessToken: token);
    expect(status.requiredPolicyVersion, policy.version);
    expect(status.consentTextSha256, policy.consentTextSha256);
    await account.consent(accessToken: token, policyVersion: policy.version, consentTextSha256: policy.consentTextSha256,
        via: 'mobile_standalone');
    status = await account.status(accessToken: token);
    expect(evaluateGate(config: 'ok', session: 'valid', status: status.toGateInput(), ageSeconds: 0).state, 'ok');
    await expectLater(
      account.consent(accessToken: token, policyVersion: policy.version, consentTextSha256: 'a' * 64, via: 'mobile_standalone'),
      throwsA(isA<CommunityAccountError>().having((e) => e.code, 'code', 'policy_mismatch')),
    );
  }, skip: enabled ? false : 'COMMUNITY_STACK=1 과 COMMUNITY_PUBLISHABLE_KEY 가 필요하다(실제 로컬 스택)');

  // 2026-09-27: 신고 자료의 주인 = 카카오 회원번호. 실제 GoTrue 의 identities 에서 읽고(user_metadata 아님),
  // 이 기능 전에 저장된 세션(kakao_id 없음)은 /auth/v1/user 로 한 번 채운다. 동의·연결은 건드리지 않는다(스택을 같이 쓰는 다른 작업 보호).
  test('kakao member id comes from the real GoTrue identity and backfills an old session', () async {
    final key = env['COMMUNITY_PUBLISHABLE_KEY']!;
    final session = await kakaoSession(key, 'D');
    final token = session['access_token'] as String;
    final res = await http.get(Uri.parse('$api/auth/v1/user'), headers: {'apikey': key, 'authorization': 'Bearer $token'});
    expect(res.statusCode, 200);
    final user = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    expect(kakaoMemberId(user), '920004', reason: 'mock 카카오 D 의 회원번호');

    final secure = <String, String>{};
    FlutterSecureStorage.setMockInitialValues(secure);
    secure[CommunityAuthService.sessionKey] = jsonEncode({
      'v': 1,
      'access_token': token,
      'refresh_token': session['refresh_token'],
      'expires_at': session['expires_at'] ?? DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
      'user_id': (session['user'] as Map)['id'],
      'login_instance':'protocol-fixture-login',
      'display_name': 'live',
      'has_email': false,
      'connected_at': DateTime.now().toUtc().toIso8601String(),
      'state': 'active',
    });
    final svc = CommunityAuthService(
      config: CommunityAuthConfig.validate(url: api, key: key, allowLoopbackHttp: true),
      storage: const FlutterSecureStorage(),
    );
    expect(await svc.sessionKakaoId(), isNull);
    expect(await svc.currentKakaoId(), '920004');
    expect((jsonDecode(secure[CommunityAuthService.sessionKey]!) as Map)['kakao_id'], '920004');
  }, skip: enabled ? false : 'COMMUNITY_STACK=1 과 COMMUNITY_PUBLISHABLE_KEY 가 필요하다(실제 로컬 스택)');
}
