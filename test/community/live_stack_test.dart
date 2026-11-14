import 'sharing_fixture.dart';
import '../support/auth_protocol_adapter.dart';
// 모바일(Standalone) 커뮤니티 경로 — 실제 로컬 통합 스택(합성 Supabase ci0926-int) 수직 테스트. 기본은 건너뛴다.
//
// 실행(map integration worktree 에서 스택·가짜 카카오·함수 서빙이 떠 있어야 한다):
//   COMMUNITY_STACK=1 COMMUNITY_PUBLISHABLE_KEY=<npx supabase status 의 PUBLISHABLE_KEY> \
//     flutter test --no-pub test/community/live_stack_test.dart
// 실제: GoTrue·PostgREST·Postgres·edge-runtime. 가짜: 카카오(로컬 mock). 호스팅 카카오·실기기 아님.
// 위젯 바인딩을 초기화하지 않는다(flutter_test 의 HTTP 차단을 피하려고).
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/upload/community_ingest_client.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/models/app_mode.dart';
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

String sql(String q) => (Process.runSync('docker', ['exec', '-i', 'supabase_db_ci0926-int', 'psql', '-U', 'postgres', '-tAqc', q])
        .stdout as String)
    .trim();

class _Gate implements CommunityGateCheck {
  @override
  Future<bool> requireFresh() async => true; // 게이트 판정 자체는 gate 테스트·PC 수직 테스트가 본다. 서버는 매번 다시 확인한다.
  @override
  String? get blockedState => null;
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  _Tokens(this.token);
  final String token;
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      CommunityTokenResult(CommunityTokenStatus.ok, token);
}

void main() {
  setUp(installAuthProtocolAdapter);
  tearDown(clearAuthProtocolAdapter);
  sqfliteFfiInit();
  // 앱 prefs(삭제 뒤 차단 표시 등)는 메모리 목 — 플러그인 없이 prefs 가 실패하면 업로더는 fail-closed 로 보류한다.
  SharedPreferences.setMockInitialValues({});

  test('standalone capture → upload ACK → public → manifest → remote revoke blocks', () async {
    final key = env['COMMUNITY_PUBLISHABLE_KEY']!;
    sql("delete from private.rate_limits; delete from private.community_auth_rate_limits; "
        "update private.analytics_state set ready = true, published_at = coalesce(published_at, now()) where singleton;");
    final session = await kakaoSession(key, 'C');
    final token = session['access_token'] as String;
    final userId = (session['user'] as Map)['id'] as String;
    final account = CommunityAccountClient(supabaseUrl: api, publishableKey: key);
    // 동의문은 중앙 `policy` 로 받는다 — 받은 본문의 해시로 동의한다(계약 폴더에 동의문 사본 없음)
    final centralPolicy = await account.policy(accessToken: token);
    final hash = centralPolicy.consentTextSha256;
    var status = await account.status(accessToken: token);
    // 이전 실행이 남긴 동의(동의문이 바뀌면 outdated)를 먼저 철회해 새 계보로 시작한다 — outdated 에 다시 동의하면 계보가 이어져
    // 이전 실행의 공유 자료까지 계속 공개된다(계약: 정책이 바뀐 재동의는 계보를 잇는다).
    if (status.consentState == 'active' || status.consentState == 'outdated') {
      await account.revokeConsent(accessToken: token, grantId: status.consentGrantId!);
    }
    final grant = await account.consent(accessToken: token, policyVersion: centralPolicy.version, consentTextSha256: hash, via: 'mobile_standalone');
    final datasetKey = sha256.convert(utf8.encode('safetyreport-dataset|v1|mobile-live-${DateTime.now().microsecondsSinceEpoch}')).toString();
    final rng = Random.secure();
    final secret = _b64(List<int>.generate(32, (_) => rng.nextInt(256)));
    final conn = await account.registerConnection(accessToken: token, sourceMode: 'standalone', platform: 'android',
        deviceLabel: '통합 테스트 폰', datasetKey: datasetKey, connectionSecret: secret);
    status = await account.status(accessToken: token, connectionId: conn.connectionId);

    final tmp = await Directory.systemTemp.createTemp('mobile_live');
    final dbPath = '${tmp.path}/community.db';
    final store = await CommunityStore.open(path: dbPath, factory: databaseFactoryFfi);
    addTearDown(() async {
      await CommunityStore.closeForTest(dbPath);
      await tmp.delete(recursive: true);
    });
    await store.setContext({
      'contributor_fingerprint': status.fingerprint, 'connection_id': conn.connectionId, 'writer_epoch': conn.writerEpoch,
      'dataset_key': datasetKey, 'consent_grant_id': grant.grantId, 'policy_version': centralPolicy.version,
      'consent_text_sha256': hash, 'source_app': 'safetyreport-mobile', 'source_mode': 'standalone',
    });

    final ingest = CommunityIngestClient(supabaseUrl: api, publishableKey: key);
    // 새 연결: manifest 먼저(빈 dataset "0")
    expect((await CommunityWiring.refreshManifest(store, client: ingest, token: () async => token)).isOk, isTrue);
    expect(await store.meta('manifest_scope'), '$datasetKey:${conn.writerEpoch}');

    final vectors = jsonDecode(File('contracts/community-ingest/vectors/observations.json').readAsStringSync()) as Map;
    final input = Map<String, Object?>.from((vectors['cases'] as List).first['input'] as Map);
    final reportId = 'MLIVE${DateTime.now().microsecondsSinceEpoch}';
    final ns = projectNamespace(api);
    final captured = await capture(input,
    scope: await UploadScope.read(projectNamespace: ns, store: store), sourceReportId: reportId, trigger: 'realtime', store: store,);
    expect(captured.eventId, isNotNull);

    final uploader = CommunityUploader(sharing: AllowedSharing(), gate: _Gate(), tokens: _Tokens(token), appMode: () async => AppMode.standalone,
        supabaseUrl: api, publishableKey: key, clientVersion: 'it', openStore: () async => store);
    final run = await uploader.requestCommunityUpload('manual');
    expect(run.result, 'sent', reason: '${run.result} ${run.errorCode} ${run.counts}');
    final journal = await store.db.rawQuery('SELECT ack_status, projection_status FROM source_journal WHERE event_id=?', [captured.eventId]);
    expect(journal.single['ack_status'], 'accepted');
    expect(journal.single['projection_status'], 'published');
    expect(sql("select count(*) from jsonb_array_elements(public.internal_analytics_v2_facts(date '2024-01-01', date '2028-12-31', 'all', null, null, null, null)) e "
        "where e->>'contributor_id' = '$userId';"), '1');
    expect(sql("select left(source_report_key, 24) from private.community_ingest_events where source_report_id = '$reportId';"),
        sourceReportKeyPrefix(reportId), reason: '모바일 키 = 서버 계산 키 = PC 키');

    expect((await CommunityWiring.refreshManifest(store, client: ingest, token: () async => token)).isOk, isTrue);
    final keys = await store.db.rawQuery('SELECT key_prefix FROM server_completed');
    expect([for (final r in keys) r['key_prefix']], [sourceReportKeyPrefix(reportId)]);

    // 원격 철회 → 대기 이벤트는 거절되고 원장·공개는 늘지 않는다
    await account.revokeConsent(accessToken: token, grantId: grant.grantId);
    final ledger = sql('select count(*) from private.community_ingest_events;');
    final other = Map<String, Object?>.from(input);
    await capture(other,
    scope: await UploadScope.read(projectNamespace: ns, store: store), sourceReportId: '${reportId}B', trigger: 'realtime', store: store,);
    final blocked = await uploader.requestCommunityUpload('manual');
    expect(blocked.result, 'needs_consent', reason: '원격 철회는 403 consent_revoked');
    expect(sql('select count(*) from private.community_ingest_events;'), ledger);
    expect(sql("select count(*) from jsonb_array_elements(public.internal_analytics_v2_facts(date '2024-01-01', date '2028-12-31', 'all', null, null, null, null)) e "
        "where e->>'contributor_id' = '$userId';"), '0');
  }, skip: enabled ? false : 'COMMUNITY_STACK=1 과 COMMUNITY_PUBLISHABLE_KEY 가 필요하다(실제 로컬 스택)');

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
